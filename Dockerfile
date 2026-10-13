# syntax=docker/dockerfile:1
# Nova Web Framework — production image
#
# 说明：Mojo 编译产物运行时依赖 pixi/conda 运行时环境（libflare_*.so 共享库
# 与 Python 运行时互操作），当前 Mojo 尚无静态链接单二进制部署支持，因此
# 生产镜像必须携带完整运行时环境。
#
# 构建：
#   docker build -t nova:5.0.1 .
# 运行（含 --workers 多进程模式）：
#   docker run --rm -p 8080:8080 nova:5.0.1 --workers 4

FROM ghcr.io/prefix-dev/pixi:latest

LABEL org.opencontainers.image.title="Nova Web Framework" \
      org.opencontainers.image.version="5.0.1" \
      org.opencontainers.image.description="High-performance Mojo web framework" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app

# 1) 依赖层：先复制锁定文件以利用 Docker 层缓存，避免源码变更触发重装环境
COPY pixi.toml pixi.lock ./
RUN pixi install

# 2) 源码
COPY src ./src

# 3) 编译应用入口
RUN pixi run mojo build -I src src/main.mojo -o /app/nova

# 4) 运行时环境
ENV LD_LIBRARY_PATH=/app/.pixi/envs/default/lib
# 默认 host 是 127.0.0.1（见 src/main.mojo `_resolve_host`）：容器内监听回环
# 会让宿主无法通过 -p 访问，而 healthcheck 也在容器内打回环，于是镜像"健康"
# 却不可达。多 worker 模式同理——worker 各自绑定，必须监听 0.0.0.0。
ENV NOVA_HOST=0.0.0.0
# mojo-bcrypt 已迁出为独立仓库：需要原生 KDF 时先 COPY 外部仓库
# （docker build --build-context mojo-bcrypt=../mojo-bcrypt .，然后
#  COPY --from=mojo-bcrypt . /app/mojo-bcrypt），否则 hash 自动回退
# 到纯 Python bcrypt（pixi.toml dependencies 已含 bcrypt）。
# ENV PYTHONPATH=/app/mojo-bcrypt

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=3).status==200 else 1)"

# ENTRYPOINT，不是 CMD：CMD 会被 `docker run <image> --workers 4` 整体替换，
# 参数根本传不到 /app/nova（文档里正是这么写的）。ENTRYPOINT 才是追加参数。
# 默认单进程；生产用 `--workers N` 开启多 worker。
ENTRYPOINT ["/app/nova"]
