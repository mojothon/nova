.PHONY: build

help:
	@echo "Available commands:"
	@echo "  make test      - Run tests"
	@echo "  make package   - Precompile Mojo files"
	@echo "  make upload    - Upload package to Prefix"
	@echo "  make publish   - Publish package to Prefix"
	@echo "  make build     - Build the project"
	@echo "  make doc       - Serve documentation"
	@echo "  make shell     - Open a shell"
	@echo "  make clean     - Clean output"

test:
	pixi run test 

package:
	pixi run mojo precompile src/nova/ -o nova.mojoc

upload:
	export PREFIX_API_KEY=${PREFIX_API_KEY} & bash scripts/publish.sh

publish:
	export PREFIX_API_KEY=${PREFIX_API_KEY} & bash scripts/publish.sh

build:
	# 走 pixi 任务,不要在这里直接调 rattler-build:recipe 的 build script 用宿主
	# `mojo` 做 precompile(`which mojo` + 由二进制路径推导 MODULAR_HOME),裸 shell
	# 里 pixi env 未激活 ⇒ mojo 不在 PATH、MODULAR_HOME 推导错 ⇒ 脚本以 127 退出。
	# 通道集以 pixi.toml 的 build 任务为准(与 lock 一致;这里原先多带的 max-nightly
	# 会引入 dev 版 mojo/max,recipe 里那两个 `!=*.dev*` 就是为它写的)。
	pixi run build

doc:
	mkdocs serve

shell:
	pixi shell

clean:
	rm -rf output/
