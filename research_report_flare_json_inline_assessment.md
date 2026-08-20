# 评估报告：将 flare/json 内联进 nova 包的可行性与方案对比

日期：2026-08-20
评估对象：用户提议——把 nova 依赖的顶层 `flare`、`json` 内容直接移入 nova 包，免除打包这两个顶层包。

## 一、现状机制：为什么"老是需要打包 flare/json"

`src/recipe.yaml` 的打包脚本当前是：

```yaml
- pixi run mojo precompile nova
- cp nova.mojoc ${PREFIX}/lib/mojo/nova.mojoc
- cp -r flare ${PREFIX}/lib/mojo/flare     # 225 个文件, 3.9MB
- cp -r json ${PREFIX}/lib/mojo/json      # 21 个文件, 492KB
```

根因是 Mojo 预编译包的引用机制：`nova.mojoc` **不内嵌源码依赖**，只记录对 `flare`/`json` 顶层包的引用；用户代码 `import nova` 加载 `nova.mojoc` 后，Mojo 会在 `lib/mojo/`（与 `std.mojoc` 同目录）现场解析并编译 flare/json 源码。因此：

- 打包时必须把 flare/json 源码随包分发（否则用户环境解析不到）；
- 独立用户环境编译含 `app.run()` 的程序时会现场全量编译 flare 网络层源码，而 flare 源码在 Mojo 1.0.0 下有 4 类编译错误（`tls/stream.mojo` 的 may-raise 违规、`http/_reactor/write_path.mojo` 的 member method closures、`udp/batch.mojo` 的初始化不匹配、`quic/server.mojo` 的 raises 违规），于是失败。这是 0.5.0 打包缺陷的真正来源。

## 二、内联方案（用户提议）评估

### 2.1 改动量

| 项目 | 数量 | 说明 |
|---|---|---|
| flare 源码文件 | 225 | 3.9MB，需整体移动到 `nova.vendor.flare/`（或等价路径） |
| json 源码文件 | 21 | 492KB，整体移动 |
| flare 内部绝对 import | 333 处 | `from flare.xxx import ...` 必须改路径（另有 763 处已是相对 import，无需改） |
| json 内部绝对 import | 2 处 | 需改 |
| nova/ 引用 flare | 71 处 | 改 `nova.vendor.flare` 路径 |
| nova/ 引用 json | 23 处 | 改路径 |
| app/ + main/ws_server/smoke | 21 处 | 改路径 |
| tests/ 引用 flare | 28 个文件 | 改路径 |
| tests/ 引用 json | 18 个文件 | 改路径 |

总计：移动 246 个文件，修改约 450 处 import 路径，涉及 tests 46 个文件。

### 2.2 能否解决根因（关键分析）

**内联本身不改变编译行为**。flare 是惰性编译依赖，内联后变成 nova 子包，用户使用时依然要现场编译 flare 源码——同样的 4 类错误依然存在。

但是，内联会改变**打包时机**的编译范围。实测证据：`mojo precompile flare`（单独跑）直接失败，说明 `precompile` 对包是**全量编译**（编译包内所有模块，包括未被 import 的）。因此内联后 `mojo precompile nova` 会全量编译 nova 包内所有模块，包括 nova.vendor.flare → **打包直接失败**。

推论：内联方案只有在**先修好 flare 的 4 类编译错误**的前提下才可行；修好后内联能实现"用户加载 nova.mojoc 直接命中、不再现场编译 flare"的根治效果。

### 2.3 内联的代价

1. 改动面大：450 处 import 路径 + 246 文件移动，回归风险集中在"机械替换出错"与"漏改引用"；
2. flare 是活跃第三方库（Modular 维护）：内联后失去独立包边界，上游升级/修复难以同步，git 历史被破坏（文件全重命名，后续 diff 混乱）；
3. 打包时间显著增加：每次 `mojo precompile nova` 都要全量重编 flare 3.9MB 源码（约 10-30 分钟量级）；
4. nova.mojoc 体积膨胀（flare 编译产物），用户下载体积增大。

## 三、替代方案对比

### 方案 A：修 flare 错误 + 预编译 flare.mojoc/json.mojoc 随包分发（推荐）

不改 nova 源码结构，保持 flare/json 独立顶层包：

```yaml
- pixi run mojo precompile nova
- pixi run mojo precompile flare     # 需先修 4 类错误, 产出 flare.mojoc
- pixi run mojo precompile json
- cp nova.mojoc ${PREFIX}/lib/mojo/nova.mojoc
- cp flare.mojoc ${PREFIX}/lib/mojo/flare.mojoc
- cp json.mojoc ${PREFIX}/lib/mojo/json.mojoc
```

用户加载 nova.mojoc → 解析 flare → 命中 flare.mojoc，直接加载，不再现场编译源码。根治效果与内联相同。

代价：
- 必须修 flare 4 类错误（改 vendored 第三方源码，已定位具体文件；修后需迭代 `precompile flare` 直到干净，修复量可能不止 4 处）；
- 打包时同样要全量 precompile flare（时间成本与内联相同）；
- flare 仍作为独立包分发（一个 .mojoc 文件，而非 225 个源码文件——满足"不再打包一堆源码"的诉求）。

优点：
- 不动 nova 的 115 处 import、不动 tests 46 个文件，改动面最小；
- flare 保持独立包边界，可升级、可同步上游；
- recipe 从 `cp -r`（246 文件）变为 `cp`（3 个 .mojoc 文件）。

### 方案 B：json 内联 + flare 走方案 A（折中）

json 非常适合内联：21 个文件、内部绝对 import 仅 2 处、nova 引用 23 处、无编译错误（60/60 测试充分证明）、且 json 是稳定基础库（std 分拆产物）。flare 体量大且有错误，走方案 A 的预编译分发。

效果：json 完全消失（内联进 nova 包），flare 以 flare.mojoc 分发。打包只需 cp nova.mojoc + flare.mojoc。

### 方案 C：纯内联（用户原始提议）

需先修 flare 错误 + 移动 246 文件 + 改 450 处 import。收益与 A/B 相同，代价最大，不推荐。

## 四、风险与前置检查

1. flare 错误修复量不确定：当前 4 类错误为已知，但 `precompile flare` 此前报 "failed to parse"，修完已知错误后可能暴露下一批，需迭代验证；
2. 备选捷径：可先查 flare 上游最新版是否已兼容 Mojo 1.0.0——若已修复，直接整体替换 vendored flare 源码比手改更稳妥（执行时优先检查）；
3. .mojoc 与 Mojo 版本绑定：升级 Mojo 后需随 nova 一起重编 flare.mojoc/json.mojoc（nova 本身也要重编，可接受）；
4. 任何方案都不改变"nova 项目内开发"路径（-I src 仍可用），测试门禁（60/60）作为回归验证基准。

## 五、结论与建议

- 用户提议的"纯内联"可行但代价最高（450 处 import + 246 文件移动 + 失去 flare 可升级性），且**必须先修 flare 编译错误**，否则打包直接失败、比现状更糟；
- 推荐**方案 B**：json 内联（成本低、根治 json 打包）+ flare 预编译分发（修错误 + flare.mojoc，根治 flare 现场编译失败）。这样用户独立项目可正常 `app.run()`，打包从 cp 246 个源码文件变为 cp 2 个 .mojoc 文件；
- 执行前提：用户确认同意修改 vendored flare 源码（第三方代码改动有回归风险，需按测试门禁验证）。
