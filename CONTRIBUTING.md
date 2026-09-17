# 贡献指南 (Contributing Guide)

感谢你对 **Nova** 的兴趣。本指南描述如何参与开发：环境搭建、构建测试、编码规范、提交与发布流程。参与本项目即表示你同意遵守 [行为准则](CODE_OF_CONDUCT.md)；安全漏洞请按 [SECURITY.md](SECURITY.md) 报告，不要公开披露。

## 目录

- [开发环境](#开发环境)
- [构建](#构建)
- [测试](#测试)
- [编码规范](#编码规范)
- [提交规范 (Conventional Commits)](#提交规范-conventional-commits)
- [分支与 Pull Request](#分支与-pull-request)
- [发布流程](#发布流程)
- [安全与行为准则](#安全与行为准则)

## 开发环境

- Mojo 1.0.0+（包管理使用 pixi，见 `pixi.toml`）
- Python 3.10–3.14（Python 互操作运行时）
- 依赖：`max >= 26.5.0,<27`、`watchdog`、`bcrypt`、`jinja2`

首次使用：

```bash
pixi install        # 安装依赖
pixi run mojo build -I src src/main.mojo -o nova   # 构建主二进制
```

## 构建

```bash
pixi run mojo build -I src src/main.mojo -o nova
```

## 测试

全量测试（`tests/run_tests.sh`，95 个 section，含单元 / 集成 / 性能回归）：

```bash
pixi run test
```

单个模块测试：

```bash
pixi run mojo run -I src tests/test_<module>.mojo     # 裸 JIT
pixi run test-<module>                                # 走 runner,编译产物带缓存
bash tests/run_tests.sh --only test_<module>.mojo     # 同上,显式指定文件
```

常用入口已注册为 pixi task（`pixi run test-router`、`pixi run test-orm`、`pixi run test-mcp` 等，见 `pixi.toml` 的 `[tasks]`）。

`pixi run test` 会先并行预编译全部用例、再按序执行，产物落在 `.cache/nova-tests/`：第二轮不再付编译钱，改了哪个测试就只重建哪个（改 `src/` 则全部重建）。排查单个失败用例时用 `pixi run test --only <file>.mojo` 而不是全量，详见 [docs/testing.md](docs/testing.md) 的「运行测试」。

CI 门禁（`.github/workflows/ci.yml`）：

- lint + 编译 0 error（src 与 tests 零弃用 / docstring 警告门禁）。
- 全量单元与集成测试。
- 性能回归：smoke `bench.py` min 8k QPS + wrk 4-worker keep-alive min 60k QPS。

新增行为必须先写失败测试（test-driven）：在 `tests/` 增加测试，再实现。依赖外部服务（PostgreSQL/asyncpg、OpenAI/Anthropic mock、PG 实例等）的测试应优雅跳过并退出 0，保证无外部环境时 CI 保持绿色（参考 `tests/test_async_orm.mojo` 的 SKIP 模式）。

生成 JSON 文档 / 手拼 JSON 字符串的模块（OpenAPI、JWT、MCP 帧、LLM payload、错误响应体等）必须用真实 JSON 解析断言结构与取值（`from json import loads` 后校验键、值、嵌套层级），不能只做子串匹配——子串断言无法发现未闭合对象、错层嵌套、缺少转义或 claim 注入（参考 `tests/test_openapi.mojo`、`tests/test_jwt.mojo` 的解析式断言）。

**关于报文（bytes on the wire）的断言必须落在套接字层**，不能落在 `TransportClient` 层。`TransportClient` 只按响应自己声明的长度读车身：`206` 声明 5 却发了 10，它照样读到 5 并判定正确（多余字节此后更没有什么机制能发现——而它们会造成 keep-alive 流水线错位）；`Content-Length: 0` 的响应（`416`、`204`，以及它对 HEAD 的读法）更是让 `len(body) == 0` 变成**构造出来就空**的永远绿的断言——服务端多发几个字节它一样通过。凡是「某响应带了什么 / 没带什么 / 声明长度与实际是否一致」这类判断，要自己上手 `TcpStream` 数字节：**头块 + 声明的 N 个字节，一个不多一个不少**，外加一次短超时复读确认没有后续报文段。参考 `tests/test_static_range_wire.mojo` 的 `_check_reply_is_exactly_its_declared_bytes`（裸 socket 读要把超时折成「对端沉默」再交给断言，否则失败只是一个什么都不说的 `Timeout` 回溯，而不是「实际收到了哪几个字节」）。

补这类防回归断言**必须做变异验证**：先行政坏实现（让它真的多发字节 / 真的丢读），确认新断言变红、且旧断言在同一变异下绿着——否则无从证明新断言不是另一条永远绿的摆设。

变异验证同样适用于「数据类 fixture」：内容必须真的随位置变化，且这一点要被断言钉住。实测教训——测「按偏移读」时用的 4096 字节文件是 `0123456789` 循环，而取样偏移 1000 恰好是周期 10 的倍数，**把 seek 改坏（从头读）后断言依然全绿**，因为读错位置读到的字节与期望字节一模一样。修法是让内容无短周期（`tests/test_static.mojo:: _write_pattern_file` 用乘散列入 90 个可打印字符），并在用例里加一条「偏移 0 的窗口 ≠ 偏移 1000 的窗口」的前置断言——fixture 本身不具区分度时，后面的每一条断言都是空断言。

## 编码规范

- **零警告门禁**：新增 / 修改的 `.mojo` 文件必须保持 lint 0（编译器弃用警告与 docstring 警告都算）。提交前用 `mojo build` / IDE lint 确认。
- **docstring**：首字母大写；`Args` / `Returns` 参数名与签名完全一致；索引参数用 `index` 而非 `i`。
- **包结构**：每个包必须有 `__init__.mojo`（0 字节也是必需包标记，删除即编译失败）；公开 API 一律经 subpackage `__init__.mojo` re-export。
- **版本单一来源**：根目录 `VERSION` 文件；`pixi.toml` 的 `version` 字段与之同步；变更记录遵循 Keep a Changelog（`CHANGELOG.md`）。
- **零 SDK 哲学**：新增能力优先用 Mojo 原生实现或 Python 标准库；确需第三方 Python 包时，在文档中注明安装方式（如 asyncpg），不加入 pixi 默认依赖。
- **模块边界**：遵循单向分层（core → http/routing → 业务模块），避免循环依赖。

## 提交规范 (Conventional Commits)

```
<type>(<scope>): <subject>
```

- `type`：`feat` / `fix` / `docs` / `perf` / `refactor` / `test` / `build` / `ci` / `chore`
- `scope`：模块名，如 `core` / `http` / `routing` / `orm` / `security` / `observability` / `mcp` / `llm` / `agent` / `worker` / `cli`
- 原子提交：一个逻辑变更一个 commit；body 说明动机与影响。
- 示例：`feat(orm): add AsyncEngine asyncpg-backed async ORM`

## 分支与 Pull Request

- 分支命名：`feat/<topic>`、`fix/<topic>`、`docs/<topic>`。
- 提交 PR 前：本地相关测试通过、lint 0；如涉及用户可见行为变更，同步更新 CHANGELOG.md 与文档。
- PR 模板见 `.github/PULL_REQUEST_TEMPLATE.md`；CI 全绿后合并。

## 发布流程

1. 更新 CHANGELOG.md（将 `[Unreleased]` 内容整理为版本号段，遵循 Keep a Changelog）。
2. bump 根目录 `VERSION` 文件，并同步 `pixi.toml` 的 `version` 字段。
3. 打 tag（格式 `v<semver>`，如 `v0.5.0`）。
4. 构建产物并验证：`pixi run mojo build -I src src/main.mojo -o nova`。

版本语义遵循 README「版本与兼容性承诺」（SemVer 2.0.0；0.x 阶段 `0.x.y → 0.x.z` 内不引入破坏性变更）。

## 安全与行为准则

- 安全漏洞报告见 [SECURITY.md](SECURITY.md)——请勿在公开 issue 中披露。
- 参与社区需遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
