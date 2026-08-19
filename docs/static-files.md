# 静态文件服务

Nova 的 `StaticFiles` struct 提供生产级静态文件服务能力，支持 MIME 检测、路径安全、缓存控制和索引文件。

## 快速开始

```mojo
from nova.http.static import StaticFiles

var app = Nova()

# 将 public/ 目录挂载到 /static 路径下
app.mount_static("/static", StaticFiles("public/"))

# 带缓存策略
app.mount_static("/assets", StaticFiles("assets/", cache_control="max-age=86400"))
```

请求 `GET /static/style.css` → 返回 `public/style.css`。

## 构造函数参数

| 参数 | 类型 | 默认值 | 说明 |
|------|------|--------|------|
| `dir` | String | 必填 | 本地文件目录路径 |
| `index` | String | "" | 目录索引文件（如 "index.html"） |
| `cache_control` | String | "" | Cache-Control 响应头值 |

## MIME 类型自动检测

基于文件扩展名自动设置 `Content-Type`，支持 30+ 类型：

| 扩展名 | Content-Type |
|--------|-------------|
| `.html` | text/html |
| `.css` | text/css |
| `.js` | application/javascript |
| `.json` | application/json |
| `.png` | image/png |
| `.jpg`, `.jpeg` | image/jpeg |
| `.svg` | image/svg+xml |
| `.woff2` | font/woff2 |
| `.wasm` | application/wasm |

## 路径安全

自动拒绝包含 `..` 的路径遍历攻击，返回 403：

```
GET /static/../../../etc/passwd → 403 Forbidden
```

## 目录索引

设置 `index` 参数后，访问目录时自动返回索引文件：

```mojo
app.mount_static("/", StaticFiles("public/", index="index.html"))
# GET / → public/index.html
# GET /about → public/about/ + index.html（如果 about/ 是目录）
```

## 多目录挂载

```mojo
app.mount_static("/static", StaticFiles("dist/"))
app.mount_static("/media", StaticFiles("uploads/", cache_control="max-age=3600"))
```

## 路由优先级

静态文件检查在路由匹配之前执行。如果静态文件存在且路径匹配，直接返回文件，不会进入路由器：

```mojo
app.mount_static("/api", StaticFiles("data/"))     # 不会与路由冲突
app.get("/api/users", list_users)                  # 仅当静态文件不存在时才走路由
```

文件不存在时会回退到路由处理。
