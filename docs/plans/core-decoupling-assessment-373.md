# core↔http 反向依赖解耦评估(373 轮,2026-12-03)

审计第 4 项设计先行——本轮只勘察与评估,不动代码。

## 环的全貌

core↔http 是**双向环**,core 侧 4 文件(middleware/request/
exception/lifecycle),http 侧 9 处;**环主要由 app_handler 一个
文件撑起**(app_handler.mojo:18-25 压住 core.request/middleware/
exception/lifecycle/backpressure 五个模块)。

关键事实:Request/Response/FormData/CookieJar 在 nova 里只是
flare 的转发 shim(各 246-328 字节,`nova/http` 是 flare 唯一
窗口);shim 自身零 core 依赖。

## 挪包循环风险核查(全部零环)

- `core/exception.mojo` → http 包:problem.mojo 依赖的
  `core.json_escape` 是纯叶子 → 无环
- `core/middleware.mojo` → http 包:其依赖 StaticFiles 与
  MiddlewareConfig(configs.mojo 零 nova import)均为叶子 → 无环
- `core/request.mojo` → http 包:依赖 core.scope(纯叶子) → 无环
- `http/app_handler.mojo` → nova/assembly:router/raw/core/http
  被引子模块无一回引 app_handler → 无环;仅注意它直接
  `from flare.http import`(app_handler.mojo:10)绕过窗口,迁移时归一

## 调用面(决定迁移成本)

| 模块 | 调用方 | 成本 |
|---|---|---|
| core/exception | 3 文件(app_handler/__init__/app.mojo) | 极低 |
| core/middleware | 中等(routing/versioning、middlewares/*、app_handler) | 中 |
| core/request(NovaRequest) | **41 文件**,全框架请求上下文 | 高 |
| app_handler | 3 文件(http3/app.mojo/graceful) | 低 |

## 分刀计划(按收益/风险排序)

1. **app_handler → nova/assembly**(零环、低调用面、斩断环
   主轴;顺手归一 flare 直连)——收益最大的一刀
2. **core/exception → nova/http**(3 调用方,机械移动)
3. **core/middleware → nova/http**(连带评估 StaticFiles 与
   MiddlewareConfig 是否同迁)
4. **core/request 保留原位**:NovaRequest 是事实框架上下文,
   41 文件调用面不值得动;http 类型嵌在公开签名里(构造器 +
   form/multipart/cookies 三个方法)——长期方案是 core 层自有
   FormData/CookieJar 值类型,但改动面大,标记为"接受现状"

## 结论

不做"core 彻底纯净"的大手术;只做 1+2 两刀(机械移动,
白名键同步:app_handler/exception 的 mutant 键路径改变,
integrity 兜底),3 随 2 评估,4 接受现状并记录理由。
执行窗口:每刀一个提交,gates fast+full 兜底。
