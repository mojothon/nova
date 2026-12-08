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
	# 走 pixi 任务:它用 env 把 PREFIX_API_KEY 注入 publish.sh。
	# 旧写法 `export PREFIX_API_KEY=... & bash ...` 里的 `&` 把 export 丢进
	# 后台子 shell,key 传不到 publish.sh,必然报 "PREFIX_API_KEY is not set"。
	pixi run publish

publish:
	pixi run publish

build:
	# 走 pixi 任务,不要在这里直接调 rattler-build:recipe 的 build script 用宿主
	# `mojo` 做 precompile(`which mojo` + 由二进制路径推导 MODULAR_HOME),裸 shell
	# 里 pixi env 未激活 ⇒ mojo 不在 PATH、MODULAR_HOME 推导错 ⇒ 脚本以 127 退出。
	# 通道集以 pixi.toml 的 build 任务为准(与 lock 一致;这里原先多带的 max-nightly
	# 会引入 dev 版 mojo/max,recipe 里那两个 `!=*.dev*` 就是为它写的)。
	pixi run build

doc:
	# mkdocs 在 pixi 环境里,裸 shell 无此命令。
	pixi run mkdocs serve

shell:
	pixi shell

clean:
	# output/ 是 rattler-build 产物;其余是 precompile / build / 运行时留在仓库根的残留
	# (均被 .gitignore 忽略,但不会自动消失)。
	rm -rf output/ nova nova_server *.mojoc oauth.db
