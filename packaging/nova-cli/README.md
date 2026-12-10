# nova-starter-cli

把官方 Nova starter 模板复制到一个新目录。包内自带模板副本，不需要 clone nova 仓库。

## 使用

```bash
pip install nova-starter-cli
nova-starter new myapp
cd myapp
pixi install
pixi run dev
curl http://127.0.0.1:8000/health
```

`nova-starter new NAME [--path DIR]` 在 `DIR/NAME` 创建工程，并把 `pixi.toml` 的 workspace 名改成 `NAME`。

## 为什么是 PyPI 包

Mojo 框架本体通过 conda 频道 `mojo-force` 分发；这个包只解决「复制一份能跑的工程」这一步，纯 Python、无额外依赖。Agent SDK 另见 `pip install nova-agent`。
