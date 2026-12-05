#!/usr/bin/env bash
# ============================================================
# GCP Cloud Run + LiteLLM -> Vertex AI
# 全程 ADC（运行时服务账号），不生成、不下载任何 JSON 私钥
#
# 用法（在 GCP Cloud Shell 里）：
#   1) 上传本目录（Cloud Shell 右上角「上传文件」或 git clone）
#   2) cd 到本目录，设置 PROJECT_ID
#   3) bash deploy.sh
#
# 可选覆盖（前面加环境变量即可）：
#   PROJECT_ID=xxx REGION=us-central1 bash deploy.sh
#   ALLOW_PUBLIC=false bash deploy.sh        # 只给内部调用
#   BUILD_MODE=docker|cloudbuild bash deploy.sh   # 默认 auto：有可用的 docker 就用 docker
# ============================================================
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
REGION="${REGION:-asia-northeast1}"        # Cloud Run 区域
VERTEX_LOCATION="${VERTEX_LOCATION:-global}" # Vertex 区域：global / us-central1 / asia-northeast1
AR_REPO="${AR_REPO:-litellm}"
SERVICE="${SERVICE:-litellm}"
SA_NAME="${SA_NAME:-litellm-vertex}"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/${SERVICE}:latest"
CONFIG_SECRET="${CONFIG_SECRET:-litellm-config}"
KEY_SECRET="${KEY_SECRET:-litellm-master-key}"
ALLOW_PUBLIC="${ALLOW_PUBLIC:-true}"

log()  { printf '\n\033[1;36m==== %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ok  %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m  !!  %s\033[0m\n' "$*"; }

# ---------- 0. 前置检查 ----------
log "0/7 检查环境"
if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
  echo "❌ 没拿到项目 ID。请先执行： export PROJECT_ID=你的项目ID ；再重跑本脚本" >&2
  exit 1
fi
command -v gcloud >/dev/null || { echo "❌ 找不到 gcloud，请在 Cloud Shell 中运行" >&2; exit 1; }
[[ -f config.yaml ]] || { echo "❌ 当前目录缺 config.yaml，请先 cd 到模板目录" >&2; exit 1; }
ok "项目 ${PROJECT_ID} / 区域 ${REGION}"

gcloud config set project "${PROJECT_ID}" --quiet
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')"
ok "项目号 ${PROJECT_NUMBER}"

# ---------- 1. 启用 API ----------
log "1/7 启用必要 API（首次约 1-2 分钟）"
gcloud services enable \
  run.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  aiplatform.googleapis.com \
  secretmanager.googleapis.com \
  --project="${PROJECT_ID}" --quiet
ok "API 已启用"

# ---------- 2. 最小权限服务账号 ----------
log "2/7 创建运行时服务账号（只有 Vertex AI User）"
if gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  ok "已存在：${SA_EMAIL}"
else
  gcloud iam service-accounts create "${SA_NAME}" \
    --display-name="LiteLLM runtime (Vertex AI only)" \
    --project="${PROJECT_ID}" --quiet
  for i in $(seq 1 20); do
    gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1 && break
    sleep 3
  done
  ok "已创建：${SA_EMAIL}"
fi

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/aiplatform.user" \
  --condition=None --quiet >/dev/null
ok "已授予 roles/aiplatform.user（就这一个，多余权限一概不给）"

# ---------- 3. Secret Manager ----------
log "3/7 写入 Secret（master key + 配置）"
if gcloud secrets describe "${KEY_SECRET}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  ok "master key 已存在，沿用旧值"
else
  NEW_KEY="sk-$(openssl rand -hex 24)"
  printf '%s' "${NEW_KEY}" | gcloud secrets create "${KEY_SECRET}" \
    --data-file=- --replication-policy=automatic --project="${PROJECT_ID}" --quiet
  warn "已生成新 master key，只在这里显示一次："
  printf '\n    %s\n\n' "${NEW_KEY}"
fi

if gcloud secrets describe "${CONFIG_SECRET}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud secrets versions add "${CONFIG_SECRET}" --data-file=config.yaml --project="${PROJECT_ID}" --quiet
  ok "config.yaml 已作为新版本上传"
else
  gcloud secrets create "${CONFIG_SECRET}" --data-file=config.yaml \
    --replication-policy=automatic --project="${PROJECT_ID}" --quiet
  ok "config.yaml 已创建"
fi

# 服务账号需要能读这两个 secret
for s in "${KEY_SECRET}" "${CONFIG_SECRET}"; do
  gcloud secrets add-iam-policy-binding "${s}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/secretmanager.secretAccessor" \
    --project="${PROJECT_ID}" --quiet >/dev/null
done
ok "已授予 secretAccessor"

# ---------- 4. Artifact Registry ----------
log "4/7 准备镜像仓库"
if gcloud artifacts repositories describe "${AR_REPO}" --location="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  ok "仓库已存在：${AR_REPO}"
else
  gcloud artifacts repositories create "${AR_REPO}" \
    --repository-format=docker --location="${REGION}" \
    --description="litellm proxy images" --project="${PROJECT_ID}" --quiet
  ok "仓库已创建：${AR_REPO}"
fi

# ---------- 5. 构建镜像 ----------
# 两条通道：docker（本地构建直推，路径最短）与 cloudbuild（服务端构建，不依赖本机出网）。
# auto 先试 docker，失败自动回退 cloudbuild。
build_docker() {
  gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet >/dev/null 2>&1
  docker build -t "${IMAGE}" . || return 1
  docker push "${IMAGE}" || return 1
}

build_cloudbuild() {
  # 新项目里默认的 <项目号>-compute@developer.gserviceaccount.com 多数是 disabled，
  # 不指定账号直接 submit 会在上传后报 INVALID_ARGUMENT: ... is disabled。
  # 因此给构建单独一个账号，只授构建必需的两个角色。
  BUILDER_NAME="${BUILDER_NAME:-litellm-builder}"
  BUILDER_EMAIL="${BUILDER_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
  # builds submit 只认完整资源名，裸邮箱会报 Failed to parse resource name
  BUILDER_RESOURCE="projects/${PROJECT_ID}/serviceAccounts/${BUILDER_EMAIL}"
  if gcloud iam service-accounts describe "${BUILDER_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    ok "构建账号已存在：${BUILDER_EMAIL}"
  else
    gcloud iam service-accounts create "${BUILDER_NAME}" \
      --display-name="LiteLLM image builder" --project="${PROJECT_ID}" --quiet
    for i in $(seq 1 20); do
      gcloud iam service-accounts describe "${BUILDER_EMAIL}" --project="${PROJECT_ID}" >/dev/null 2>&1 && break
      sleep 3
    done
    ok "已创建构建账号：${BUILDER_EMAIL}"
  fi
  for r in roles/cloudbuild.builds.builder roles/artifactregistry.writer; do
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${BUILDER_EMAIL}" --role="${r}" \
      --condition=None --quiet >/dev/null
  done
  # 源包暂存桶的读写（桶由首次构建自动创建，此处失败不阻断）
  gcloud storage buckets add-iam-policy-binding "gs://${PROJECT_ID}_cloudbuild" \
    --member="serviceAccount:${BUILDER_EMAIL}" \
    --role="roles/storage.objectAdmin" --quiet >/dev/null 2>&1 \
    || warn "源暂存桶尚未存在，首次构建时由 Cloud Build 创建"
  # 调用方需要对构建账号有 actAs 权限
  ME="$(gcloud config get-value account 2>/dev/null || true)"
  if [[ -n "${ME}" ]]; then
    gcloud iam service-accounts add-iam-policy-binding "${BUILDER_EMAIL}" \
      --member="user:${ME}" --role="roles/iam.serviceAccountUser" \
      --project="${PROJECT_ID}" --quiet >/dev/null 2>&1 || true
  fi
  sleep 10   # 等 IAM 生效
  gcloud builds submit --tag "${IMAGE}" --project="${PROJECT_ID}" \
    --service-account="${BUILDER_RESOURCE}" --quiet .
}

BUILD_MODE="${BUILD_MODE:-auto}"
if [[ "${BUILD_MODE}" == "auto" ]]; then
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    BUILD_MODE="docker"
  else
    BUILD_MODE="cloudbuild"
  fi
fi
log "5/7 构建镜像（方式：${BUILD_MODE}）"

if [[ "${BUILD_MODE}" == "docker" ]]; then
  if ! build_docker; then
    warn "docker 构建或推送失败（常见原因：本机到 ${REGION}-docker.pkg.dev 的出网被拒）"
    warn "自动回退到 Cloud Build 服务端构建"
    BUILD_MODE="cloudbuild"
  fi
fi
if [[ "${BUILD_MODE}" == "cloudbuild" ]]; then
  build_cloudbuild
fi
ok "镜像就绪：${IMAGE}  （构建方式：${BUILD_MODE}）"

# ---------- 6. 部署 Cloud Run ----------
log "6/7 部署 Cloud Run"
# 失败时不直接退出，先把容器日志拉出来，否则只能看到 Cloud Run 的通用提示
set +e
DEPLOY_OUT="$(gcloud run deploy "${SERVICE}" \
  --image="${IMAGE}" \
  --region="${REGION}" \
  --project="${PROJECT_ID}" \
  --service-account="${SA_EMAIL}" \
  --port=4000 \
  --cpu=1 --memory=2Gi \
  --concurrency=40 \
  --min-instances=0 --max-instances=3 \
  --timeout=3600 \
  --cpu-boost \
  --ingress=all \
  --set-env-vars="VERTEXAI_PROJECT=${PROJECT_ID},VERTEXAI_LOCATION=${VERTEX_LOCATION},LITELLM_LOG=INFO,GOOGLE_CLOUD_PROJECT=${PROJECT_ID}" \
  --set-secrets="LITELLM_MASTER_KEY=${KEY_SECRET}:latest,/app/config.yaml=${CONFIG_SECRET}:latest" \
  --allow-unauthenticated \
  --quiet 2>&1)"
DEPLOY_RC=$?
set -e

if [[ ${DEPLOY_RC} -ne 0 ]]; then
  printf '%s\n' "${DEPLOY_OUT}" | tail -15 | sed 's/^/  /'
  warn "部署失败，下面是容器最近 40 条日志（真因通常在里面）："
  gcloud logging read \
    "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${SERVICE}\"" \
    --project="${PROJECT_ID}" --limit=40 --order=desc --format='value(textPayload)' 2>/dev/null \
    | sed 's/^/  | /'
  gcloud run services logs read "${SERVICE}" --region="${REGION}" \
    --project="${PROJECT_ID}" --limit=20 2>/dev/null | sed 's/^/  | /'
  cat <<'HINT'

  常见真因与对策：
    FileNotFoundError: /app/config.yaml   -> Secret 没挂上，检查 --set-secrets 与 secret 版本
    ImportError / Traceback               -> 镜像里的依赖问题，看日志首行
    MemoryError / 137                     -> 内存不够，--memory 提到 4Gi
    Permission denied (aiplatform)        -> 运行时账号缺 roles/aiplatform.user
HINT
  exit 1
fi
printf '%s\n' "${DEPLOY_OUT}" | tail -3 | sed 's/^/  /'
ok "部署完成"

# ---------- 7. 公网访问 + 自检 ----------
log "7/7 开放调用入口"
if [[ "${ALLOW_PUBLIC}" == "true" ]]; then
  gcloud run services add-iam-policy-binding "${SERVICE}" \
    --region="${REGION}" --project="${PROJECT_ID}" \
    --member="allUsers" --role="roles/run.invoker" --quiet >/dev/null
  ok "已允许未认证访问（配合 Bearer Token 使用）"
else
  warn "保持了私有访问，Cherry Studio 将无法直连"
fi

URL="$(gcloud run services describe "${SERVICE}" --region="${REGION}" --project="${PROJECT_ID}" --format='value(status.url)')"
KEY="$(gcloud secrets versions access latest --secret="${KEY_SECRET}" --project="${PROJECT_ID}")"

cat <<EOF

============================================================
 部署完成
------------------------------------------------------------
 Base URL   : ${URL}/v1
 API Key    : ${KEY}
 模型列表   : 见 config.yaml 里的 model_name
 运行时身份 : ${SA_EMAIL}   (ADC，无 JSON 私钥)
============================================================

 自检：
   bash smoke-test.sh "${URL}" "${KEY}"

EOF
