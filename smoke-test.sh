#!/usr/bin/env bash
# 部署后自检：健康检查 -> 模型列表 -> 真实推理
# 用法： bash smoke-test.sh https://xxx.run.app sk-xxxx
set -uo pipefail

BASE="${1:-}"
KEY="${2:-}"
if [[ -z "${BASE}" || -z "${KEY}" ]]; then
  BASE="$(gcloud run services describe litellm --region="${REGION:-asia-northeast1}" --format='value(status.url)' 2>/dev/null)"
  KEY="$(gcloud secrets versions access latest --secret=litellm-master-key 2>/dev/null)"
fi
[[ -z "${BASE}" ]] && { echo "拿不到服务地址，请显式传入：bash smoke-test.sh <url> <key>"; exit 1; }
BASE="${BASE%/}"

echo "== 1. 存活探针 =="
curl -s -o /dev/null -w "  /health/liveliness -> HTTP %{http_code}\n" "${BASE}/health/liveliness"

echo "== 2. 鉴权是否生效（故意用错 key，应为 401） =="
curl -s -o /dev/null -w "  错误 key -> HTTP %{http_code}\n" \
  -H "Authorization: Bearer sk-wrong-key" "${BASE}/v1/models"

echo "== 3. 模型列表 =="
curl -s -H "Authorization: Bearer ${KEY}" "${BASE}/v1/models" \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print("  " + ", ".join(m["id"] for m in d.get("data",[])))' 2>/dev/null \
  || echo "  （解析失败，原始返回略）"

echo "== 4. 真实推理（gemini-2.5-flash） =="
curl -s -X POST "${BASE}/v1/chat/completions" \
  -H "Authorization: Bearer ${KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"gemini-2.5-flash","messages":[{"role":"user","content":"只回复四个字：链路已通"}],"max_tokens":64}' \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print("  ->", d["choices"][0]["message"]["content"] if "choices" in d else d)' 2>/dev/null \
  || echo "  （失败，请看上方 error 字段）"

echo
echo "完成了。若第 4 步报 403/404，对照 README 的排错表。"
