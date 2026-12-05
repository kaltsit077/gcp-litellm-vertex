# ============================================================
# 单阶段镜像：叠在官方 LiteLLM 镜像上
# 不含任何凭据。ADC 由 Cloud Run 的运行时服务账号注入。
#
# 为什么不用官方入口：ghcr.io/berriai/litellm:main-stable
#（v1.112.2，2026-12-04 构建）的 image config 里
# ENTRYPOINT = ["/app/docker-entrypoint.sh"]。该文件在镜像层里确实存在
# （层 17，0755，首行 #!/bin/sh，LF），但 Cloud Run 启动时仍报
#   terminated: Application failed to start:
#   failed to load /app/docker-entrypoint.sh: no such file or directory
# 即运行时在"加载入口脚本/解析解释器"这一步失败，而不是文件真的丢了。
# 因此这里不复用它的 ENTRYPOINT，改为用 venv 里的 Python 二进制直接
# 启动（不经 shebang、不经 shell），并自带入口探测与失败时的现场打印。
# ============================================================
FROM ghcr.io/berriai/litellm:main-stable

ENV PYTHONUNBUFFERED=1 \
    LITELLM_LOG=INFO \
    PORT=4000

# 配置文件不烧进镜像，运行时从 Secret Manager 挂载到 /app/config.yaml
EXPOSE 4000

# 启动器：Python 内联探测，优先用 venv 里的 litellm 命令，其次走模块入口；
# 都不可用时打印 /app 与 /app/.venv/bin 的实际内容再退出，不让故障停在部署超时里。
ENTRYPOINT ["/app/.venv/bin/python", "-c", "import os,sys\na=sys.argv[1:]\nfor c in ['/app/.venv/bin/litellm','/usr/local/bin/litellm','/usr/bin/litellm']:\n if os.access(c,os.X_OK):\n  os.execv(c,[c]+a)\nfor p in ['/app/.venv/bin/python','/usr/local/bin/python3','/usr/bin/python3']:\n if os.access(p,os.X_OK):\n  os.execv(p,[p,'-m','litellm.proxy.proxy_cli']+a)\nsys.stderr.write('[litellm-launch] no usable entrypoint'+chr(10))\nfor d in ['/app','/app/.venv/bin']:\n try:\n  sys.stderr.write(d+' -> '+repr(sorted(os.listdir(d))[:40])+chr(10))\n except OSError as e:\n  sys.stderr.write(d+' -> '+repr(e)+chr(10))\nsys.exit(1)"]

CMD ["--config", "/app/config.yaml", "--host", "0.0.0.0", "--port", "4000", "--num_workers", "1"]
