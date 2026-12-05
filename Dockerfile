# ============================================================
# 单阶段镜像：叠在官方 LiteLLM 镜像上
# 不含任何凭据。ADC 由 Cloud Run 的运行时服务账号注入。
#
# 为什么自带启动器：ghcr.io/berriai/litellm:main-stable
#（2026-12-04 构建，LITELLM_RELEASE_TAG=v1.112.2）的 image config 里
# ENTRYPOINT 是 /app/docker-entrypoint.sh，但逐层扫描该镜像的各个层
# 都找不到这个文件，容器启动直接报
#   terminated: Application failed to start:
#   failed to load /app/docker-entrypoint.sh: no such file or directory
# 所以这里不继承它的入口，改为按可执行性探测真实入口。
# ============================================================
FROM ghcr.io/berriai/litellm:main-stable

USER root

# 1) 生成启动器并断言至少存在一个可用入口（断言失败 → 构建阶段就报错，不必等到部署超时）
RUN mkdir -p /usr/local/bin && \
    printf '%s\n' \
      '#!/bin/sh' \
      '# litellm 启动器：不依赖基础镜像内的 docker-entrypoint.sh' \
      'for p in /app/.venv/bin/litellm /usr/local/bin/litellm /usr/bin/litellm; do' \
      '  if [ -x "$p" ]; then exec "$p" "$@"; fi' \
      'done' \
      'for p in /app/.venv/bin/python /usr/local/bin/python3 /usr/bin/python3 /usr/bin/python; do' \
      '  if [ -x "$p" ]; then exec "$p" -m litellm.proxy.proxy_cli "$@"; fi' \
      'done' \
      'echo "[litellm-launch] no usable litellm entrypoint found" >&2' \
      'ls -la /app >&2 || true' \
      'ls -la /app/.venv/bin 2>/dev/null | head -30 >&2 || true' \
      'exit 1' \
      > /usr/local/bin/litellm-launch && \
    chmod 0755 /usr/local/bin/litellm-launch && \
    if [ -x /app/.venv/bin/litellm ] || [ -x /app/.venv/bin/python ] \
       || [ -x /usr/local/bin/python3 ] || [ -x /usr/bin/python3 ]; then \
      echo "ok: launcher ready"; \
    else \
      echo "!! base image has neither venv python nor litellm binary"; \
      ls -la /app; exit 1; \
    fi

# 2) 记录基础镜像里那个缺失入口的实际情况（不阻断构建）
RUN ls -l /app/docker-entrypoint.sh 2>/dev/null \
    || echo "note: /app/docker-entrypoint.sh absent -> /usr/local/bin/litellm-launch used"

ENV PYTHONUNBUFFERED=1 \
    LITELLM_LOG=INFO \
    PORT=4000

# 配置文件不烧进镜像，运行时从 Secret Manager 挂载到 /app/config.yaml
EXPOSE 4000

USER 65532:65532

ENTRYPOINT ["/usr/local/bin/litellm-launch"]
CMD ["--config", "/app/config.yaml", "--host", "0.0.0.0", "--port", "4000", "--num_workers", "1"]
