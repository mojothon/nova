# ── Nova reproducible-benchmark image ──────────────────────────────────────
# Purpose: let any third party reproduce Nova's published QPS figures without
# a local Mojo toolchain. The image installs pixi, pulls the *published* Mojo
# and Nova packages (never the kernel source tree), pre-builds the benchmark
# harness app, and serves it on 8080.
#
#   docker build -t nova-bench .
#   docker run --rm -d --name nova-bench --network host nova-bench
#   # wait for http://127.0.0.1:8080/health -> 200, then:
#   wrk -t8 -c400 -d10s http://127.0.0.1:8080/
#
# Notes:
# - Requires outbound network at build time (conda.modular.com,
#   prefix.dev, conda-forge) and at first run (solver) unless layers cached.
# - The image deliberately ships the binary built from the published packages
#   (pixi.toml in this directory) — reproducible, auditable supply chain.

FROM debian:bookworm-slim

ENV PIXI_HOME=/pixi \
    PATH=/pixi/bin:/usr/local/bin:/usr/bin:/bin \
    NOVA_WORKERS=4

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL https://pixi.sh/install.sh | bash

COPY pixi.toml /app/pixi.toml
COPY bench_app.mojo /app/bench_app.mojo
WORKDIR /app

# Materialize the environment once (heavy: mojo + nova + max runtime), then
# compile the harness binary so container start is instant and repeatable.
RUN /pixi/bin/pixi install \
 && LIBDIR=$(/pixi/bin/pixi run python -c 'import sysconfig; print(sysconfig.get_config_var("LIBDIR"))') \
 && /pixi/bin/pixi run mojo build -o /app/bench_app /app/bench_app.mojo \
        -Xlinker -L"$LIBDIR" -Xlinker -lpython3.14 \
 && rm -rf /app/bench_app.mojo

EXPOSE 8080

# pixi run activates the env (sets LD_LIBRARY_PATH etc.), then execs the
# pre-built binary. NOVA_WORKERS can be overridden with `-e NOVA_WORKERS=1`.
CMD ["/pixi/bin/pixi", "run", "bench"]
