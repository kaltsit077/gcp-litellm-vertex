# GCP Cloud Run + LiteLLM → Vertex AI（ADC 免私钥模板）

用 Cloud Run 跑一个 LiteLLM 代理，把 Vertex AI 包装成标准 OpenAI 接口，Cherry Studio / Claude Code / 任何 OpenAI 兼容客户端直接填 Base URL + Bearer Token 就能用。

**核心卖点：全程没有 JSON 私钥。** Cloud Run 的运行时身份就是那个服务账号，`google.auth.default()` 走 metadata server 拿到短期 token，所以不存在"私钥文件泄露"这个风控触发条件。

```
Cherry Studio ──Bearer Token──▶ Cloud Run (LiteLLM)
                                     │  ADC（metadata，无密钥文件）
                                     └─▶ Vertex AI / Gemini
```

---

## 目录

- [0. 目录结构](#0-目录结构)
- [1. 一键部署（推荐）](#1-一键部署推荐)
- [2. 手动逐步执行](#2-手动逐步执行)
- [3. 接 Cherry Studio](#3-接-cherry-studio)
- [4. 安全与成本（必读）](#4-安全与成本必读)
- [5. 排错表](#5-排错表)
- [6. 常见变更](#6-常见变更)

---

## 0. 目录结构

| 文件 | 作用 |
|---|---|
| `Dockerfile` | 基于官方 `ghcr.io/berriai/litellm:main-stable`，入口换成 venv Python 直接启动（绕开官方镜像那个加载失败的脚本入口），不含凭据 |
| `config.yaml` | 模型清单 + 鉴权 + 重试/降级策略；项目号区域走环境变量 |
| `deploy.sh` | 全流程脚本：API → 服务账号 → Secret → 镜像 → Cloud Run → 开公网 |
| `smoke-test.sh` | 部署后四步自检（探针 / 鉴权 / 模型列表 / 真推理） |

前置：一个开了结算的 GCP 项目。所有命令都在 **Cloud Shell** 里跑，本机不需要装 gcloud、Docker 或代理。

---

## 1. 一键部署（推荐）

```bash
# Cloud Shell 里
git clone https://github.com/kaltsit077/gcp-litellm-vertex.git
cd gcp-litellm-vertex

export PROJECT_ID="你的项目ID"
bash deploy.sh
```

脚本会自己打印 **Base URL** 和 **master key**（只有首次生成时显示一次，之后可用
`gcloud secrets versions access latest --secret=litellm-master-key` 取回）。

可选覆盖：

```bash
PROJECT_ID=xxx REGION=us-central1 bash deploy.sh      # 换区域
ALLOW_PUBLIC=false bash deploy.sh                     # 只给内部调用，不暴露公网
VERTEX_LOCATION=us-central1 bash deploy.sh            # 换 Vertex 端点区域
BUILD_MODE=cloudbuild bash deploy.sh                  # 强制走 Cloud Build（默认有 docker 就用 docker）
```

### 构建通道说明

第 5 步有两种走法，默认 `BUILD_MODE=auto`：

- **docker**：Cloud Shell 自带 Docker，本地 `docker build` + `docker push` 直推 Artifact Registry。不碰 Cloud Build，也就不受默认服务账号状态影响，路径最短。
- **cloudbuild**：`gcloud builds submit`。必须指定 `--service-account`，否则它会拿项目默认的 `<项目号>-compute@developer.gserviceaccount.com`——新项目里这个账号默认是 **disabled**，构建会在上传源码后失败，报 `INVALID_ARGUMENT: ... is disabled`。脚本会自动建 `litellm-builder` 专用账号并只授 `roles/cloudbuild.builds.builder` 与 `roles/artifactregistry.writer`。

`auto` 下 docker 通道失败会自动回退到 cloudbuild，不会中断流程。docker 通道失败最常见的原因是本机到 `<区域>-docker.pkg.dev` 的出网被拒，表现为 `connection refused`。

部署完整约 5–8 分钟（Cloud Build 占大头）。

---

## 2. 手动逐步执行

不想用脚本就照这个顺序敲，和脚本做的事完全一致。

### 2.1 项目与 API

```bash
export PROJECT_ID="替换成你的项目ID"
export REGION="asia-northeast1"          # Cloud Run 区域
export VERTEX_LOCATION="global"          # Vertex 端点：global 或具体区域

gcloud config set project $PROJECT_ID

gcloud services enable \
  run.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com aiplatform.googleapis.com \
  secretmanager.googleapis.com
```

> `VERTEX_LOCATION=global` 能用到最新模型（Gemini 2.5 系列在 global 端点最全）；如果报 `404 model not found`，改成 `us-central1` 再试。

### 2.2 最小权限服务账号（关键：不生成 JSON key）

```bash
export SA_NAME="litellm-vertex"
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud iam service-accounts create $SA_NAME \
  --display-name="LiteLLM runtime (Vertex AI only)"

gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/aiplatform.user"
```

**只给 `roles/aiplatform.user`。** 不要给 Owner/Editor，也不要顺手"创建密钥"——模板全程不需要那一步。

### 2.3 两个 Secret

```bash
# 1) 入口密钥，自己生一个高强度随机串
openssl rand -hex 24          # 复制输出，前面加 sk-
export MASTER_KEY="sk-把上面那串贴进来"
printf '%s' "$MASTER_KEY" | gcloud secrets create litellm-master-key --data-file=-

# 2) 代理配置
gcloud secrets create litellm-config --data-file=config.yaml

# 允许运行时服务账号读取
for s in litellm-master-key litellm-config; do
  gcloud secrets add-iam-policy-binding $s \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/secretmanager.secretAccessor"
done
```

### 2.4 构建镜像

本仓库的 `Dockerfile` 不改构建流程，只把容器入口换成「用 venv 里的 Python 直接启动 + 入口探测」。原因见下方「官方镜像的入口问题」。

```bash
gcloud artifacts repositories create litellm \
  --repository-format=docker --location=$REGION

export IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/litellm/litellm:latest"

# 走法 A：Cloud Shell 有 Docker，最短路径
gcloud auth configure-docker ${REGION}-docker.pkg.dev
docker build -t $IMAGE . && docker push $IMAGE

# 走法 B：Cloud Build，必须自带构建账号，不能留空
gcloud iam service-accounts create litellm-builder \
  --display-name="LiteLLM image builder"
export BUILDER="litellm-builder@${PROJECT_ID}.iam.gserviceaccount.com"
for r in roles/cloudbuild.builds.builder roles/artifactregistry.writer; do
  gcloud projects add-iam-policy-binding $PROJECT_ID \
    --member="serviceAccount:${BUILDER}" --role=$r
done
sleep 10
# 注意：--service-account 要完整资源名，裸邮箱会报 Failed to parse resource name
gcloud builds submit --tag $IMAGE \
  --service-account="projects/${PROJECT_ID}/serviceAccounts/${BUILDER}" .
```

走法 A 不依赖任何构建服务账号。走法 B 的 `--service-account` 不能省：省略时 Cloud Build 会使用项目默认的 `<项目号>-compute@developer.gserviceaccount.com`，而该账号在新建项目里默认 disabled。

#### 官方镜像的入口问题（为什么换掉 ENTRYPOINT）

`ghcr.io/berriai/litellm:main-stable`（`LITELLM_RELEASE_TAG=v1.112.2`，2026-12-04 构建）的 image config：

```
Entrypoint: ["/app/docker-entrypoint.sh"]
Cmd: None
WorkingDir: /app
```

这个文件**是存在的**：它在镜像的第 17 层里，`0755`，5447 字节，首行 `#!/bin/sh`，LF 换行。`/bin/sh` 的解析链也完整：第 9 层 `bin -> usr/bin`，第 10 层 `usr/bin/sh -> /bin/busybox`，第 4 层 `usr/bin/busybox` 是 694KB 的真实可执行文件。

但容器启动时仍被运行时拒绝：

```
terminated: Application failed to start:
failed to load /app/docker-entrypoint.sh: no such file or directory
```

也就是说，失败发生在运行时「加载入口脚本 / 解析 shebang 解释器」这一步，而不是文件真的缺失——这两类原因给出的报错文本完全相同，只有逐层比对镜像内容才能区分。Cloud Run 随后只会给一句通用的 `failed to start and listen on the port ... PORT=4000`，与端口无关。

本仓库的做法是不再让运行时去执行脚本，而是直接 exec 二进制：

- `ENTRYPOINT` = `/app/.venv/bin/python -c '<探测代码>'`，`CMD` 仍是 litellm 的参数。Python 是 ELF，不经 shebang、不经 shell
- 探测代码优先 `exec` `/app/.venv/bin/litellm`（venv 里的命令行入口），其次回退 `/app/.venv/bin/python -m litellm.proxy.proxy_cli`
- 都不可用时把 `/app` 与 `/app/.venv/bin` 的实际内容打到 stderr 再退出，下一次失败的日志里直接带现场，不用再猜

### 2.5 部署

```bash
gcloud run deploy litellm \
  --image=$IMAGE \
  --region=$REGION \
  --service-account=$SA_EMAIL \
  --port=4000 \
  --cpu=1 --memory=1Gi \
  --concurrency=40 \
  --min-instances=0 --max-instances=3 \
  --timeout=3600 \
  --cpu-boost \
  --ingress=all \
  --set-env-vars="VERTEXAI_PROJECT=${PROJECT_ID},VERTEXAI_LOCATION=${VERTEX_LOCATION},LITELLM_LOG=INFO" \
  --set-secrets="LITELLM_MASTER_KEY=litellm-master-key:latest,/app/config.yaml=litellm-config:latest" \
  --allow-unauthenticated
```

几个 flag 为什么这么写：

- `--service-account`：这一步就是"绑定身份"。容器里的 ADC 直接拿到它的短期凭据。
- `--set-secrets /app/config.yaml=...`：配置文件从 Secret 挂载，改配置只需发新版本 + 重新部署，不用重建镜像。
- `--timeout=3600`：长回答/长思考不被 300 秒默认值切断。
- `--min-instances=0`：不烧钱，代价是冷启动 10–20 秒（`--cpu-boost` 能缓解）。
- `--concurrency=40`：LiteLLM 是异步的，单实例可扛住几十路并发。别设成 1，否则每实例只服务一个请求。

### 2.6 开公网

```bash
gcloud run services add-iam-policy-binding litellm \
  --region=$REGION \
  --member="allUsers" --role="roles/run.invoker"
```

### 2.7 自检

```bash
export URL="$(gcloud run services describe litellm --region=$REGION --format='value(status.url)')"
bash smoke-test.sh "$URL" "$MASTER_KEY"
```

---

## 3. 接 Cherry Studio

设置 → 模型服务 → 添加 → 类型选 **OpenAI**：

| 字段 | 填什么 |
|---|---|
| API 地址 | `https://litellm-xxxxx-an.a.run.app/v1` ← **必须带 `/v1`** |
| API 密钥 | 你的 `sk-...` master key |
| 模型 | 点「获取模型列表」，会拉到 `config.yaml` 里的全部 `model_name` |

手动添加模型时，模型 ID 必须和 `config.yaml` 的 `model_name` **完全一致**（例如 `gemini-2.5-flash`），那是别名，不是 Google 的原始模型名。

Claude Code / Cursor / 其他客户端同理：`OPENAI_BASE_URL=<URL>/v1`，`OPENAI_API_KEY=sk-...`。

---

## 4. 安全与成本（必读）

**这套架构的边界很清楚：公网可达，安全性 100% 押在那一个 master key 上。**

- master key 用 48 位十六进制（`openssl rand -hex 24`），别用 `sk-1234`。
- 任何拿到 URL + key 的人都能刷你的 Vertex 结算额度。key 别进 Git、别贴群聊、别写进客户端配置截图。
- 真出事了：`gcloud secrets versions add litellm-master-key --data-file=-` 发新版本 → 重新部署，旧 key 立刻失效。
- 想更严一点，三个可选加固：
  1. `--ingress=internal-and-cloud-load-balancing` + 前面挂负载均衡做 IP 白名单；
  2. Cloud Armor 给 `*.run.app` 加限速规则（防 key 被爆破）；
  3. 启用 LiteLLM 虚拟 key（需要接数据库，见第 6 节）——给不同客户端发不同 key，能单独吊销和限额度。

**成本**：Cloud Run 本身几乎免费（零负载时缩到 0）；真正的钱花在 Vertex AI 的 token 上，按量计费。`--max-instances=3` 是防雪崩的保险丝。

---

## 5. 排错表

| 现象 | 原因 | 处理 |
|---|---|---|
| `403 PERMISSION_DENIED` / `Permission 'aiplatform.endpoints.predict' denied` | 服务账号没绑上或角色没生效 | `gcloud run services describe litellm --region=$REGION --format='value(spec.template.spec.serviceAccountName)'` 确认是 `litellm-vertex@...`；IAM 绑定有 1–2 分钟延迟 |
| `404 Publisher Model ... was not found` | 模型在该 region 不可用 | 把 `VERTEX_LOCATION` 改 `global` 或 `us-central1`，重新部署 |
| `401 Invalid API key` | key 不匹配 | 取回 secret 值核对；确认客户端带的是 `Bearer sk-...` |
| 容器启动就退出，日志 `FileNotFoundError: /app/config.yaml` | Secret 没挂上 | 检查 `--set-secrets` 里路径写的是 `/app/config.yaml`（不是相对路径），且 secret 有版本 |
| 200 但内容为空 / 中途断开 | 超时 | 确认 `--timeout=3600`；客户端自身超时也调大 |
| 请求 10–20 秒才返回首个字 | 冷启动 | 设 `--min-instances=1`（≈每月几美元），或客户端接受冷启动 |
| `429 Resource exhausted` | Vertex 配额 | 换模型或申请提额；`config.yaml` 里的 fallbacks 已做自动降级 |
| 部署报 `allow-unauthenticated` 被组织策略拒 | 组织策略限制 | 找管理员放开 `constraints/iam.allowedPolicyMemberDomains`，或改用 `ALLOW_PUBLIC=false` + 内网调用 |
| 构建报 `INVALID_ARGUMENT: Provided service account (...-compute@developer.gserviceaccount.com) is disabled` | 项目默认 Compute 服务账号处于禁用态，Cloud Build 默认拿它构建 | 用 `BUILD_MODE=docker`，或给 `gcloud builds submit` 加 `--service-account=<专用构建账号>`。临时放行默认账号：`gcloud iam service-accounts enable <项目号>-compute@developer.gserviceaccount.com` |
| `docker push` 报 `Head "https://<区域>-docker.pkg.dev/v2/...": dial tcp ...:443: connect: connection refused` | 本机（或 Cloud Shell 会话）到 Artifact Registry 区域端点的出网被拒，TCP 层就失败，不是权限问题 | 改走服务端构建绕开出网限制：`BUILD_MODE=cloudbuild bash deploy.sh`。`auto` 模式会自动回退，无需干预 |
| 部署报 `The user-provided container failed to start and listen on the port ... PORT=4000`，容器日志含 `failed to load /app/docker-entrypoint.sh: no such file or directory` | 官方镜像 `main-stable`（2026-12-04 构建）把 ENTRYPOINT 指向 `/app/docker-entrypoint.sh`，文件本身在镜像里（0755、`#!/bin/sh`、LF），但运行时加载该脚本失败——两类原因（文件缺失 / 解释器解析失败）报错文本一样 | 本仓库 `Dockerfile` 已把入口换成 `/app/.venv/bin/python -c '<探测>'`，不经 shebang，重新构建即可；应急验证可用 `gcloud run deploy ... --command=/app/.venv/bin/litellm` |

看日志：

```bash
gcloud run services logs tail litellm --region=$REGION
```

---

## 6. 常见变更

**加模型**：改 `config.yaml` → 发新 secret 版本 → 重新部署（`docker build` 不用重跑）

```bash
gcloud secrets versions add litellm-config --data-file=config.yaml
gcloud run services update litellm --region=$REGION \
  --update-secrets=/app/config.yaml=litellm-config:latest
```

**接数据库（虚拟 key、额度统计、Web UI）**：在 `config.yaml` 打开 `database_url`，
用 Cloud SQL（`--add-cloudsql-instances`）或 Supabase，然后 `store_model_in_db: true`。
这一步是可选的，不接数据库时 master key 单钥匙模式完全够用。

**换区域**：`REGION` 和 `VERTEX_LOCATION` 一起改，重新跑 `deploy.sh`。

**销毁**：

```bash
gcloud run services delete litellm --region=$REGION
gcloud artifacts repositories delete litellm --location=$REGION
gcloud secrets delete litellm-config; gcloud secrets delete litellm-master-key
gcloud iam service-accounts delete $SA_EMAIL
```
