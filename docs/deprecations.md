# 弃用账本

Nova 对公共 API 的弃用采取"先标记、后删除"的策略：一处被标记为 deprecated 的接口，必须同时在本账本、源码标记与 CHANGELOG 的 `Deprecated` 区登记，三个地方缺一处，本地门禁 `gate-deprecation` 就会失败。

本账本由 `scripts/deprecation_ledger_gate.sh` 机器校验。

<!-- deprecation-ledger:start -->
| 符号 | 标注日期 | 删除版本 | 理由 | 源码标记 |
| --- | --- | --- | --- | --- |
<!-- deprecation-ledger:end -->

当前无在册弃用项。新增条目时在上表 `start` / `end` 标记之间追加一行，并在源码对应符号的 docstring 写 `@deprecated <符号>: <理由>`、在 CHANGELOG 的 `[Unreleased]` 下 `### Deprecated` 区补一条。
