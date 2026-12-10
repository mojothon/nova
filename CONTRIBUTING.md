# 贡献指南 (Contributing Guide)

感谢你对 **Nova** 的兴趣。本指南描述如何参与开发：环境搭建、构建测试、编码规范、提交与发布流程。参与本项目即表示你同意遵守 [行为准则](CODE_OF_CONDUCT.md)；安全漏洞请按 [SECURITY.md](SECURITY.md) 报告，不要公开披露。

## 目录

- [第一次贡献](#第一次贡献)
- [开发环境](#开发环境)
- [构建](#构建)
- [测试](#测试)
- [编码规范](#编码规范)
- [提交规范 (Conventional Commits)](#提交规范-conventional-commits)
- [文档](#文档)
- [分支与 Pull Request](#分支与-pull-request)
- [发布流程](#发布流程)
- [安全与行为准则](#安全与行为准则)

## 第一次贡献

想从 0 到第一个 PR，按这条 30 分钟路径走：

1. 在 issue 列表筛 `good first issue`，挑一个未被认领的任务，在 issue 下留言“我来”。
2. Fork 后克隆：`git clone <你的 fork> && cd nova && pixi install`。
3. 跑一次 `bash scripts/gates.sh`，确认 fast 档全绿（本地环境就绪）。
4. 建分支：`docs/<topic>`、`fix/<topic>` 或 `test/<topic>`。
5. 改完再跑 `bash scripts/gates.sh`；若涉及用户可见行为，另跑 `bash scripts/gates.sh --full`。
6. 按 [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md) 写 PR，关联 issue，等 CI 全绿。

提 issue 请用 [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/) 下的模板（bug / feature / docs）；安全漏洞不要公开建 issue，见 [SECURITY.md](SECURITY.md)。

## 开发环境

- Mojo 1.0.0+（包管理使用 pixi，见 `pixi.toml`）
- Python 3.14（由 pixi 锁定；发布构建链 `-lpython3.14`）
- 依赖：`max >= 26.5.0,<27`、`watchdog`、`bcrypt`、`jinja2`

首次使用：

```bash
pixi install        # 安装依赖
# 构建主二进制（src/main.mojo 引用 PyGIL/sqlite 符号，必须链接双库）
pixi run mojo build -I src src/main.mojo -o nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
```

## 构建

```bash
pixi run mojo build -I src src/main.mojo -o nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
```

## 测试

全量测试（`tests/run_tests.sh`，覆盖单元 / 集成 / 性能回归；以当次 CI 结果为准）：

```bash
pixi run test
```

单个模块测试：

```bash
bash tests/run_tests.sh --only test_<module>.mojo     # 推荐：AOT runner,编译产物带缓存
pixi run test-<module>                                # 同上,已注册的常用入口
pixi run mojo run -I src tests/test_<module>.mojo     # 仅调试：裸 JIT,慢且可能偶发失败
```

⚠️ **别绕开 `pixi run` 直接调 `bash tests/run_tests.sh`** —— pixi 会注入 `MODULAR_HOME`（`$PWD/.pixi/envs/default/share/max`），mojo 靠它定位 `std`。没有它，编译器对**任何**文件都报 `unable to locate module 'std'`（连带 `print` 也成了 unknown declaration），于是每个需要真编译的段落都红 —— **而这个红与被测代码没有任何关系**。它阴险的地方在于：命中编译缓存的段落仍然照绿（`nova_fresh` 会跳过它们），所以「全量看着是绿的、单独拎一段出来却红了」通常就是这个原因，而不是代码回归（2026-09-28 误判过一次：同一个 mojo 二进制、同一份 `std.mojoc` 做过 md5 对照才看出差别只在这一支环境变量）。非要绕开 pixi 就把 `MODULAR_HOME` 一并带上。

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

- **零警告门禁**：新增 / 修改的 `.mojo` 文件必须保持 lint 0。`scripts/zero_warning_gate.sh`（CI `Compile gate`）把**任何** `warning:` 都算失败，不再只认 `deprecat`。提交前用 `mojo build` / IDE lint 确认。
- **docstring**：首字母大写；`Args` / `Returns` 参数名与签名完全一致、**顺序也一致**（编译器会逐条点名「定义的索引是 5、文档写在 4」）；comptime 参数写 `Parameters:` 而不是 `Args:`；索引参数用 `index` 而非 `i`。
- **docstring 摘要的两条硬规则**（编译器直接判，写错就是红灯）：① 摘要首字符必须是**大写字母或非字母字符**——以标识符开头时给标识符加反引号（`` `run_blocking` returns … ``），因为编译器看的是第一个**字母**；② 摘要结尾必须是 `.` `!` `?` 或反引号，**中文句号 `。` 不算**——中文摘要请以 ASCII 句号收尾。
- 示例段的最后一行（例如 `# -> /users/42`）也要以 `.` 收尾，否则报 `section body should end with …`。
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

## 文档

文档不是实现的注解，它是对读者的**另一份承诺**，而且会过期。约定：

- **写进文档的命令，先在干净环境跑通一次**。这条针对最容易重复发生的一类事故：拿一条新命令去替换被认为坏掉的那条，结果新命令自己也不可执行 —— README 曾写 `mojo run -e "..."`（mojo 1.0.0 没有 `-e` / `-c`，`mojo run` 只接受文件，此外只有 repl），`docs/getting-started.md` 曾写 `-I ${PREFIX}/lib/mojo`（pixi 环境里没有 `$PREFIX`，只有 `$CONDA_PREFIX`，照抄会解析成不存在的 `/lib/mojo`）。**替代命令本身就是新的待验证项**，不因为它写在勘误里就免检。
- **改文档时引用的性能数字，必须是同一支探针在同一口径下的对照**；不同探针的表格并列在同一页时，必须写明不可互比 —— 同为「1 worker TLS 100 并发」，一处 3,011、另一处 8,767，差在探针 / harness app / 采集日负载。**不解释等于自己制造假数据**。
- **带数字的声明要标版本；同一份文件里同一个数字只写一处；能消掉的数字就消掉**。「129 passed」不带版本，下次涨到 140 时读者看不出它是过期了还是「一直如此」。同一份 README 里曾同时写着 `109 passed`（带一个旧日期）和 `129 passed`（带版本），还写着「112 个测试文件」而实际是 142 —— 三处打架很久没人察觉。更根本的是：**会随版本增长的数字，优先改成「以命令的实际输出为准」而不是写死**（「确认 `pixi run test` 收尾打印 ALL TESTS PASSED 且 failed 为 0」）—— 更新数字只是把下次过期往后推，去掉那个数字才是修好（`docs/support.md` 的发布门禁里写死的 92、`docs/migration-guide.md` 自检清单里写死的 84，都是这么处理的）。
- **roadmap 结算一条，就回头 grep 一次 README 的对应条目**：单向同步虽写在维护约定里，执行仍会漏 —— V2-18 的 `ssl_concurrent_python` 就因此在 README 里零命中半年，读者拿到的是「TLS 并发没救了」这个过期结论。
- **改完的段落要当场复读一遍**，长中文尤其要：补一处容易连带弄坏相邻内容 —— 补新车道时把「31k / 117k 只覆盖明文」的警告弄丢；以及让旧句「并发 accept 没做」与新写的「现在可以了」在同一段里打架。这两种毛病的共同点是：句子单独看都通顺，只有放在上下文里才现形。
- **检查链接的视角是「读者够不够得到」，不是「文件在不在」**。文档里有 13 条指向仓库根文档的链接（`../README.md`、`../CHANGELOG.md`、`../SECURITY.md`、`../DEPENDENCIES.md`）：目标文件**确实存在**，所以任何按「目标在不在」写的链接扫描都判它们合格 —— 但 mkdocs 站点只认 `docs/` 里的东西，生成之后全是死链（2026-09-28 首次跑 `mkdocs build --strict` 才发现，而在那之前全仓没人跑过严格模式）。同理，跨文档的相对链接还要问一句「在这个形态下还成立吗」（文档站 / GitHub 页 / 编辑器预览是三种不同的可达性）。修这类问题的选法也别偷懒：改指向仓库的绝对 URL，而不是复制一份进 `docs/` —— 后者等于立刻种下「同一份东西存两处」的过期种子。

## 分支与 Pull Request

- 分支命名：`feat/<topic>`、`fix/<topic>`、`docs/<topic>`。
- 提交 PR 前：本地相关测试通过、lint 0；如涉及用户可见行为变更，同步更新 CHANGELOG.md 与文档。**纯文档与工具类变更也建议记一条**（4.1.3 条目里就有「README 第 8 条由「得不到明确答复」翻为「等待到期即答复」」那一条）—— 否则读者永远不会知道 README 改过什么；而上面那句的「如涉及用户可见行为变更」写窄了，照字面纯文档可以不记，与实际惯例不一致。2026-09-28 就栽在这句上：那天连推 8 个 commit（含 runner 失败诊断的改进、README 的命令/计数/链接修正、CONTRIBUTING 新增「文档」一节），一次 CHANGELOG 都没碰 —— 全部是「不涉及行为变更」的那一类。
- PR 模板见 `.github/PULL_REQUEST_TEMPLATE.md`；CI 全绿后合并。

## 发布流程

1. 更新 CHANGELOG.md（将 `[Unreleased]` 内容整理为版本号段，遵循 Keep a Changelog）。
2. bump 根目录 `VERSION` 文件，并同步 `pixi.toml` 的 `version` 字段。
3. 打 tag（格式 `v<semver>`，如 `v0.5.0`）。
4. 构建产物并验证：`pixi run mojo build -I src src/main.mojo -o nova -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3`。
5. conda 包由 tag 触发 [Release workflow](.github/workflows/release.yml) 自动发布到 `mojo-force`（需 `PREFIX_API_KEY`）。
6. PyPI CLI 单独发布：更新 `packaging/nova-cli/pyproject.toml` 版本后，配置 `PYPI_API_TOKEN` 并在 Actions 手动触发 [Publish nova-starter-cli to PyPI](.github/workflows/publish-pypi.yml)；不要依赖 tag 自动发布，避免 token 未配置时卡住 conda release。

版本语义遵循 README「版本与兼容性承诺」（SemVer 2.0.0；0.x 阶段 `0.x.y → 0.x.z` 内不引入破坏性变更）。

## 安全与行为准则

- 安全漏洞报告见 [SECURITY.md](SECURITY.md)——请勿在公开 issue 中披露。
- 参与社区需遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
