# ============================================================
# 单阶段镜像：直接叠在官方 LiteLLM 镜像上，只换启动参数
# 不含任何凭据。ADC 由 Cloud Run 的运行时服务账号注入。
# ============================================================
FROM ghcr.io/berriai/litellm:main-stable

ENV PYTHONUNBUFFERED=1 \
    LITELLM_LOG=INFO \
    PORT=4000

# 配置文件不烧进镜像，运行时从 Secret Manager 挂载到 /app/config.yaml
EXPOSE 4000

# 官方镜像 ENTRYPOINT 已是 litellm，这里只给参数
CMD ["--config", "/app/config.yaml", "--host", "0.0.0.0", "--port", "4000", "--num_workers", "1"]
