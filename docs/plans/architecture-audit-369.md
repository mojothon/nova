# 架构审计(369 轮,2026-12-03)

勘察口径:src/nova 227 个源文件 / 179 个测试文件 / tools/mutate.py 8860 行。
本文只记录证据与可执行计划,不动代码。

## 发现 1:core→上层反向依赖(3 文件,局部可修)

| 位置 | 边 | 说明 |
|---|---|---|
| `src/nova/core/middleware.mojo:3-9` | core→http→middlewares | 两层穿透 |
| `src/nova/core/request.mojo:10-12` | core→http | Request 绑定 http 层类型(FormData/CookieJar) |
| `src/nova/core/exception.mojo:20-21,151` | core→http(problem/responses/text) | 异常层反向依赖响应构造 |
| `src/nova/http/app_handler.mojo:16-17`(373 轮已迁 assembly;此处为当时状态) | http→routing | app_handler 实为"应用装配层",放错包 |

其余方向抽查干净(无 core→orm/agent/llm、http→orm)。
**计划**:app_handler 移到 routing(或新顶层 `assembly`);core 三文件
的 http 类型依赖可否用协议/泛型解耦需逐个评估,收益中等、风险
在 import 环重构,建议排在维护窗口。

## 发现 2:千行级多职责热点(3 文件)

- `src/nova/graphql/types.mojo`(1921 行):schema 注册表 + SDL 渲染(1800-1878) + 快照序列化(1882-1921)三合一
- `src/nova/http/tls_server.mojo`(1180 行):TLS socket + 手写 HTTP/1.1 解析(1103-1142) + HTTP/2 帧驱动(1056) + keep-alive(1163)
- `src/nova/orm/migration.mojo`(868 行):DDL 生成 + 迁移执行 + 命名工具

**计划**:types.mojo 拆 sdl.mojo(渲染)+ snapshot.mojo(序列化);
tls_server 拆 http1_parse(纯函数,已有 52 条白名面可整体迁移);
migration 拆 ddl 生成器。均属"移动不改语义",变异测试白名键
含路径,需同步改键(用 integrity 校验兜底)。

## 发现 3:mutate.py 92.7% 是数据字面量

| 区块 | 行数 | 占比 |
|---|---|---|
| BENIGN_SURVIVORS 白名 | 1989 | 22.4% |
| MUTANTS 注册表 | 6232 | 70.3% |
| 真实逻辑(生成器/runner/CLI) | ~640 | 6.8% |

**计划**:拆 `tools/mutation/whitelist.py`、`registry.py`(MUTANTS
可再外移 TOML 以获得格式校验)、`auto.py`、`runner.py`、`cli.py`;
mutate.py 变薄入口。拆分属纯机械移动,integrity/fast gates 兜底。

## 发现 4:run_tests.sh 样板膨胀(≥1498 行,53 段)

标准段模板 10-12 行,仅 3 个变量(测试文件/描述/日志名),
可收敛为 `run_case <file> <desc>` 一行,预计删 60% 体积;
段 47/53 的服务生命周期块(起服/健康探测/清理)可提共享函数。

## 发现 5:死代码极少

抽查 20+ 模块全部有测试引用。仅 `routing/versioning.mojo:286`
自述"helper 未导出无调用者"(休眠代码);blowfish_tables/
agent/vendor/agent/metrics 建议人工复核间接引用。

## 优先级建议

1. mutate.py 拆分(零风险机械移动,日常维护收益最大)
2. run_tests.sh run_case 收敛(中等收益)
3. graphql/types + tls_server 拆分(需同步改白名键,窗口操作)
4. core 反向依赖解耦(设计评估先行,风险最高)
5. versioning 休眠 helper:删除或导出,二选一
