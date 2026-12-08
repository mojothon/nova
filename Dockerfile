# syntax=docker/dockerfile:1
# Nova Web Framework — production image
#
# 说明：Mojo 编译产物运行时依赖 pixi/conda 运行时环境（libflare_*.so 共享库
# 与 Python 运行时互操作），当前 Mojo 尚无静态链接单二进制部署支持，因此
# 生产镜像必须携带完整运行时环境。多阶段的意义在于把「编译工具链的工作区」
# 与「运行时环境」分开：runtime 阶段只带 .pixi 环境与二进制，且以非 root 运行。
#
# Base image pinned by digest (2026-12-08 解析自 ghcr.io/prefix-dev/pixi:latest)
# —— 不用 :latest tag，避免上游重推导致同一份 Dockerfile 构建出不同镜像。
ARG PIXI_IMAGE=ghcr.io/prefix-dev/pixi@sha256:0c2f32f62239a7692f4b99bbea40f9dd8a642917b6cd1f277f18ae9fef10bb6e

# ── Stage 1: build ────────────────────────────────────────────────────
FROM ${PIXI_IMAGE} AS build
WORKDIR /app

# 依赖层：先复制锁定文件以利用 Docker 层缓存，源码变更不触发重装环境
COPY pixi.toml pixi.lock ./
RUN pixi install

COPY src ./src

# -Xlinker 三件套不可省：src/main.mojo 经 nova.http 拉入 HTTP/3 的 GIL
# 互操作与 SQLite 符号，裸 mojo build 会 undefined reference to PyGILState_Ensure。
# 原 Dockerfile 少了这三个参数、CI 又从不 docker build，所以一直没暴露。
RUN pixi run mojo build -I src src/main.mojo -o /app/nova \
      -Xlinker -L"$PWD/.pixi/envs/default/lib" \
      -Xlinker -lpython3.14 -Xlinker -lsqlite3

# ── Stage 2: runtime ──────────────────────────────────────────────────
FROM ${PIXI_IMAGE} AS runtime

# OCI labels —— version-sync 门禁从这里读版本号，必须与 VERSION 一致。
LABEL org.opencontainers.image.title="Nova Web Framework" \
      org.opencontainers.image.version="5.0.2" \
      org.opencontainers.image.description="High-performance Mojo web framework" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app

# 只带运行时需要的东西：完整 pixi 环境 + 编译产物 + 入口源码
# （入口源码供 nova serve --doctor 当文本读取，不编译、不执行）。
# --chown 让非 root 用户可读；WritablePaths 仅需 /tmp 与挂卷。
COPY --from=build --chown=www-data:www-data /app/.pixi /app/.pixi
COPY --from=build --chown=www-data:www-data /app/nova  /app/nova
COPY --from=build --chown=www-data:www-data /app/src   /app/src

ENV LD_LIBRARY_PATH=/app/.pixi/envs/default/lib
# 默认 host 是 127.0.0.1（见 src/main.mojo `_resolve_host`）：容器内监听回环
# 会让宿主无法通过 -p 访问，而 healthcheck 也在容器内打回环，于是镜像"健康"
# 却不可达。多 worker 模式同理——worker 各自绑定，必须监听 0.0.0.0。
ENV NOVA_HOST=0.0.0.0

# mojo-bcrypt 已迁出为独立仓库：需要原生 KDF 时先 COPY 外部仓库
# （docker build --build-context mojo-bcrypt=../mojo-bcrypt .，然后
#  COPY --from=mojo-bcrypt --chown=www-data:www-data . /app/mojo-bcrypt），
# 否则 hash 自动回退到纯 Python bcrypt（pixi.toml dependencies 已含 bcrypt）。
# ENV PYTHONPATH=/app/mojo-bcrypt

# 非 root：与 deploy/nova.service 的 User=www-data 保持一致。
USER www-data

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=3).status==200 else 1)"

# ENTRYPOINT，不是 CMD：CMD 会被 `docker run <image> --workers 4` 整体替换，
# 参数根本传不到 /app/nova（文档里正是这么写的）。ENTRYPOINT 才是追加参数。
ENTRYPOINT ["/app/nova"]
