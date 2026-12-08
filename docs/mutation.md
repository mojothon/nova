# Nova 变异测试终局状态图(331 轮,2026-12-01 定稿)

**战役规模**:331 轮推进,提交跨度 273→3f87713。

| 维度 | 终局状态 |
|---|---|
| curated/auto 基线 | **255 键 3541 发**,零裸 SURV |
| str 常量变异 | **1736 发**(178 面清零) |
| 两面合计 | **4118 杀灭 + 948 良性存活 + 56 崩溃类** |
| str 常量变异 | **178 面清零**(43 批) |
| all-ops 条件翻转 | **32/32 个 #auto 键全扫收官** |
| 绑定面 | **254 模块全绑定**(255 键),未绑定仅 __init__ 与空文件 |
| 白名 | **778 条全健康**(416 auto-str + 362 auto/curated),--audit-whitelist 审计 + mutation-weekly CI 自动把关 |
| 挂账 | **零遗留**(negotiation 4 候选/ws heartbeat/agent store 均已清) |
| CI | fast 门 7 道(每提交,含 orm-smoke + 辅助 mojo 编译冒烟)|
|      | full 门 10 道;周一夜:白名审计(residue 检测)+ 全量测试|
|      | 161 段 + curated 全量重跑;进程级 SIGTERM/SIGINT restore |

**四层防线**:①curated 语义变异(每个钉住一处曾写错的语义);
②auto 条件翻转(32 键 all-ops);③auto-str 字符串变异
(178 面错误文本钉 + FFI/不可达白名);④白名审计(漂移/
陈旧/重复检测,退出码挂 CI)。

**方法论沉淀**(详见正文维护者提示):错误文本钉必须含完整
前缀;绑定面≠测试面(三次应验);CRASHED=越界/空句柄族
killed-equivalent;白名条目按 flip 后形态逐字符匹配且写后
立即 grep 验证;吞异常的 try 必须收窄;写工具与跑探测分开
命令;真正的良性只有"变异输出逐字节相同"。

---

## 各键终局台账(all-ops 段,最老在底)

| `graphql/parser#auto` | 105 | 105 | 零新见证:95 杀(105 发唯一全执行杀灭键)+ 9 白名 + 1 崩溃等价(124 误标白名实证修正) | test_graphql |
| `orm/pg/text#auto` | 85 | 85 | 零新见证:59 杀 + 26 白名(含崩溃等价登记) —— 抽查实证 146=INVALID-COMPILE/483=SIGILL,澄清白名语义 | test_pg_pure |
| `graphql/http#auto` | 6 | 6 | 零白名全杀(唯一零白名键) | test_graphql_http |
| `orm/pg/config#auto` | 6 | 6 | 零白名全杀 | test_pg_pure |
| `security/md5#auto` | 10 | 10 | 8 杀 + 2 白名维持(139/176 崩溃等价,249 轮实证,注释相符 ✓) | test_md5 |
| `orm/pg/sqlstate#auto` | 11 | 11 | 9 杀 + 2 白名维持(76 空切片收敛 / 113 分支死码,注释相符 ✓) | test_pg_pure |
| `security/sha256#auto` | 1 | 1 | 白名维持(padding 崩溃等价,注释相符 ✓) | test_sha256 |
| `security/sha512#auto` | 1 | 1 | 白名维持(padding 崩溃等价,注释相符 ✓) | test_sha512 |
| `py_capi#auto` | 1 | 1 | 白名维持(空 dict 收敛同值,注释相符 ✓) | test_mcp |
| `ws/app#auto` | 1 | 1 | 白名维持(docstring 示例代码,注释相符 ✓) | test_ws |
| `a2a/http#auto` | 3 | 3 | 零白名全杀 | test_a2a_http |
| `a2a/client#auto` | 6 | 6 | 5 杀 + 1 白名维持(n==0 resize 幂等,注释相符 ✓) | test_a2a_client |
| `ws_server#auto` | 11 | 11 | 整键白名维持(demo 入口无测试面,252 轮定性,相符 ✓) | test_ws |
| `i18n/middleware#auto` | 12 | 12 | 11 杀 + 1 白名维持(locales 越界崩溃等价,注释相符 ✓) | test_i18n |
| `http/httpdate#auto`(all-ops) | 52 | 52 | 引擎升级首战:17 新 cmp = 10 杀 + 7 白名(字母表边界同源/year==1 域外) | test_httpdate |
| `orm/pg/text#auto`(all-ops) | 114 | 114 | 29 新 cmp:80 杀 + 4 CRASHED(i>=n 越界族入账)+ 2 INVALID-COMPILE(!= 转换缺失)+ 1 白名(days==MAX 域外) | test_pg_pure |
| `i18n/core#auto`(all-ops) | 42 | 42 | 12 新 cmp:27 杀 + 14 白名(域受限 q 整数位/乘零幂等/NUL 哨兵) + 1 CRASHED | test_i18n |
| `graphql/parser#auto`(all-ops) | 118 | 118 | 29 新 cmp:108 杀 + 9 白名 + 1 CRASHED(124 入账);89 #cmp2 由 max_tokens=0 见证转杀 | test_graphql |
| `http/static#auto`(all-ops) | 66 | 66 | 12 新 cmp:59 杀 + 7 白名;174/182 由 .hidden/x.A 见证转杀 | test_static |
| `testing/transport#auto`(all-ops) | 54 | 54 | 12 新 cmp:39 杀 + 15 白名;430/693/959 由 PUT-PATCH CL:0/等长 needle/and 链混合符号见证转杀 | test_transport_client |
| `tasks/redis_client#auto`(all-ops) | 76 | 76 | 12 新 cmp:56 杀 + 20 白名(143 fd 域外/448 空串收敛/862-866 死代码同源) | test_redis_broker |
| `routing/router#auto`(all-ops) | 36 | 36 | 5 新 cmp:22 杀 + 7 CRASHED(238/377/625/679/699-703 越界族入账) + 6 白名;123 空段实证收敛/612-684 防御守卫 | test_router |
| `agent/state_cell#auto`(all-ops) | 41 | 41 | 6 新 cmp:37 杀 + 4 白名;205 数字 9/647 decide 极性由见证转杀 | test_agent_state_cell |
| `openapi/gen#auto`(all-ops) | 83 | 83 | 7 新 cmp:68 杀 + 11 白名 + 1 CRASHED(818 入账);257/700 翻转循环由 _ref_targets/_extract_path_params 内容见证转杀 | test_openapi_auto |
| `http/negotiation#auto`(all-ops) | 78 | 78 | 10 新 cmp:60 杀 + 13 白名 + 5 SURVIVED(1 收敛白名,4 可杀候选待见证) | test_negotiation |
| `graphql/types#auto`(all-ops) | 61 | 61 | 5 新 cmp:55 杀 + 6 白名(全清) | test_graphql |
| `orm/pg/_ffi#auto`(all-ops) | 35 | 35 | 3 新 cmp:6 杀 + 27 白名 + 1 CRASHED 入账;1111 libpq 契约互斥白名 | test_pg_pure |
| `orm/pg/connection#auto`(all-ops) | 39 | 39 | 2 新 cmp:5 杀 + 32 白名;580/582 except 吞差观察收敛(实证) | test_pg_pure |
| `orm/pg/config#auto`(all-ops) | 7 | 7 | 1 新 cmp:全杀 | test_pg_pure |
| `orm/pg/result#auto`(all-ops) | 19 | 19 | 6 新 cmp:5 杀 + 1 CRASHED + 13 白名;5 守卫 FFI 依赖不可达(live 域) | test_pg_pure |
| `orm/pg/sqlstate#auto`(all-ops) | 12 | 12 | 1 新 cmp:307 死用例激活(case_display_sql 未被 main 调用)转杀 | test_pg_pure |
| `cli/doctor#auto`(all-ops) | 35 | 35 | 7 新 cmp:26 杀 + 1 CRASHED + 8 白名;751 workers=1 见证转杀/532 环境域受限 | test_serve_doctor |
| `orm/sqlite_ffi#auto`(all-ops) | 36 | 36 | 3 新 cmp:34 杀 + 2 白名 | test_sqlite_ffi |
| `core/datetime#auto`(all-ops) | 29 | 29 | 5 新 cmp:24 杀 + 2 CRASHED + 3 白名 | test_core_datetime |
| `orm/migration#auto`(all-ops) | 27 | 27 | 3 新 cmp:24 杀 + 3 白名;527 同源重合 | test_migration_scripts |
| `a2a/types#auto`(all-ops) | 17 | 17 | 1 新 cmp:全杀 | test_a2a |
| `a2a/client#auto`(all-ops) | 7 | 7 | 1 新 cmp:6 杀 + 1 白名 | test_a2a_client |
| `i18n/middleware#auto`(all-ops) | 13 | 13 | 1 新 cmp:12 杀 + 1 白名 | test_i18n |
# Curated 变异基线

`tools/mutate.py` 的 curated 变异清单是持续投资:每一个变异都
钉住一处"曾被认为显然、实则被写错过"的语义。本文档是清单的
权威基线,CI 的 `mutation-weekly` job(周一夜 UTC 04:23)每周
全量重跑并与本文对照 —— 裸 SURVIVED(不在下表"良性存活"列)
即回归。

## 方法

- 变异只收**语义感知**的 curated 条目:每条都是一个具体的
  "如果这样写错,哪个断言会红"的问题,拒绝机械的条件翻转
  (`--auto` 实测两轮:算术内核与指针切片密集模块的翻转崩溃率
  85%+,崩溃不等于杀灭)。
- runner 判 kill 的信号是测试失败:断言 `FAIL` 或未捕获的
  `raise`(Mojo 测试的两种失败表达);裸 segfault 记 CRASHED,
  不计入杀灭。
- **先补盲区再加变异**:变异的意义由它杀死的断言定义。清单里
  大部分变异是先发现覆盖缺口(写 case),再提交对应的变异
  验证 case 真的钉住了语义。
- 裸 SURVIVED 不一定是坏事 —— 但必须**逐个分析定性**:要么
  补断言杀灭,要么确认为良性并入下表白名单并写明理由。白名单
  不允许静默生长。

## 旧债清偿完毕:negotiation 三键(218 轮)
negotiation#cond/#reval/#etag 三键定性完毕(35 变异集 × 3 绑
定 = 105 发,联合 20 杀 + 14 等价 + 1 崩溃,app_handler 联合口
径)。#etag 绑定(test_content_negotiation)是主杀灭面 —— 其 q
值/协商/条件见证最全;#cond/#reval 绑定缺这些面,q 组存活经联
合杀灭。**新钉 12 组见证**:①选择器三兄弟的 tie 语义 —— >= 翻
转让同 q 的后到者偷胜(服务器序是文档化 tiebreak):media_
quality 同秩降 q、language 通配/具名 tie、encoding q=0 拒收
(通配/具名);②条件请求 epoch 恰界 —— last_modified == 0 与
since == 0 是真日期(翻 <= 后纪元资源永远 modified),空 If-
None-Match 必须让位日期轴;③range 显式 end 不得被向上钳到
EOF;④_lower 的 Z(90)恰界 —— available 侧小写化翻 < 后 zstd
匹配不上 ZSTD;⑤_hex64 十六位定长契约;⑥空引号 etag 丢弃
(unquote >= 2 与 append > 0 成对)。**等价 14**:垃圾分片不可
匹配(86/92/168)、构造鸽笼(173 available 恒含 '/')、恒等钳
制(130 值 == Q_MAX 时 >= 返回同值/565 start == 0/575 end ==
 size-1)、恒等截断(121 len == 3 cut 即自身)、恒等重赋(223
 best 已是 "")、垃圾 want(425 裸引号)、下游同败(545)、子句
兜底(578)、NUL 族(602)。** witnessing 课:①wildcard 分支恒赋
 available[0] —— tie 重赋同值,要杀 277 必须让具名 match 先占
 best 且 available[0] != 该 match(首写 ×2 被探针纠正);②翻
转方向按算子优先级定 —— 575 直觉翻 <= 会杀,实际翻 >= 是恒等
(217 课再现)。**

**旧债清偿完毕**(215 轮登记的 8 键:state_cell#global/
tracestate/localnow/registry#global/json_escape#scan/
negotiation#cond/#reval/#etag 全部定性)。后续新债:base 键
 http/negotiation 的 auto 面 = 同 35 变异集同绑定(test_
content_negotiation),判决与 #etag 键完全一致,不重跑,行内
注明。

## 旧债最大键 json_escape#scan 清偿(217 轮)
16/23 杀 + 6 等价 + 1 崩溃 —— UTF-8 校验面全钉:宽度派发三引
导档上缘(DF/EF/F4 最高合法)、overlong 拒收侧恰界(E0 9F/F0 8F
拒、E0 A0/F0 90 收)、越界首列(F4 90 拒)、孤续字节 0x80、孤
0x80 引导、ASCII 边(空格逐字/DEL 直通)。**见证教训两条**:①
非法序列按**逐字节退化**(每字节各变一个 U+FFFD,文档明言
"resume at the next byte")—— 期望值写成单 FFFD 首跑就红;②
**全净输入走 String 快路径不进字节循环** —— 孤空格测不到 _
escape_ascii,须加特殊字节触发(byte 循环才被激活)。等价 6:
SIMD 宽步 <= 翻 < 后字节落入尾循环同结果(**路径等价 —— 尾循
环的存在意义**)、尾循环翻 <= 在 i == n 处**任意返回值都是 n 即
干净**(调用方契约 first == n → 快路径,与读到的垃圾无关 —— 返
回值构造等价)、140/162 空 run 追加 s[i:i] 幂等。

## 旧债三小面清偿(216 轮)
tracestate/localnow/registry#global 三债键定性完毕:**17 杀 + 11
等价 + 6 崩溃类**。杀灭主力:datetime _pad2 恰界(10 是首个不补
零的值 —— 翻 <= 后十月/十分变 010)、tracestate native_close 恰
len(i == len 翻 > 放行越界写 —— 崩溃类)、registry parse_decimal
指数/负号已杀。**新等价机制三条**:①**自补偿循环对** —— exp>
0 翻 >= 的多余乘法被紧随的 exp<0 循环恰好除掉,两循环串联实现
×10^exp,翻转臂自抵消(86);②**构造鸽笼** —— counts 按 len(
bounds)+1 构造恒 ≥ 1,空 counts 不可构造(398,与 routing/raw
sp 同型);③**回退神谕同解** —— idx 守卫翻转落入 _find_unchecked
扫描,答案相同(719)。**翻转规则课:复合条件翻首个命中算子** ——
'i < 0 or i >= len' 的毒点不在 < 0 而在 >= len 翻 > 后的 i ==
len —— 见证要按算子优先级(<=, >=, <, >)定位真实翻转点,不能凭
直觉猜。

## 台账一致性回归 + 旧债发现(215 轮)
全键 --list 对账(键 173 一致;重放基数 669 vs 台账 829 —— 差额
是多轮重跑的执行计数,重放基数为单轮口径)。**发现旧债:8 个早
期 #tag 键(state_cell#global/tracestate/localnow/registry#
global/json_escape#scan/negotiation#cond/#reval/#etag)curated 
面有台账行,auto 面从未跑过** —— 合计 ~60 存活未定性。本轮定
性最小的 state_cell#global:4 杀(cap 1 恰界、pass2 恰界、cfg_
int 解析边界、pass1 偏好 —— **逐条触发的 shrink 使 excess 恒
为 1,surplus-terminal 见证首写错形状(terminal 恰最旧,pass2 
兜底同序),改为 terminal 新于 pending 才分岔**)+ 4 等价(空串
短路 OOB 容忍全路归默认、NUL 终止符、恒等重建 ×2)。**债务登
记(216+ 轮待清)**:tracestate(2/6 + 1 崩溃)、localnow(11/14
 + 2 崩溃)、registry#global(3/11 + 2 崩溃)、json_escape#scan
(7/23 + 1 崩溃)、negotiation#cond/#reval/#etag(大面)。**对账
方法:--list 归一化短名 ∩ 台账行,差集即未记账面;curated 与
auto 是两个面,行内注明。**

## tasks/history 入册 + 真 Redis harness(214 轮)
test_redis_history 需真 Redis(NOVA_REDIS_PORT 6399)且离线**不
跳过而是连接失败** —— 与 test_db_smoke 的 SKIP 不同型:连接失败
在 harness 外直接崩。harness 路径:pixi 环境自带 redis-server,
daemonize 起 6399 后套件全过。auto 2/5:杀 432(skipped < offset 翻 <=:恰界 offset 多跳一
条)与 435(len(out) >= limit 翻 >:恰界 limit 多取一条)—— 
**分页两恰界**(offset/limit 是用户可控参数,既有见证测过分页
形状但没测过恰界)。等价 3:296 重试循环翻转仅多一次 10ms sleep
(时间边界 no-op)、335 attempts max-merge 相等时同值、343 dur
== 0 重算同值(**零时长重算幂等**)。

## app.mojo 三绑定入册(213 轮)
六条件行分属四行为面,set_max_body_size/路由 tag/startup/
shutdown/graceful。拆 #lifecycle/#openapi/#bodylimit 三键。联合
1 杀(597:恰零限额 —— set_max_body_size(0) 必须是'全部拒收'
而非'解除限制',test_body_limit 既有恰零见证跨文件杀灭 —— 
**键绑对文件后既有见证即杀灭面,无需新写**)。等价 5:787 空 Indi
tag 赋值幂等(下游发射器 567 行重查空 —— **下游重守卫使上游赋
值等价**)、869/1046 空列表循环空转(211 型第三次出现)、998/
1017 run() 阻塞于 serve 循环离线不可达(208 型环境依赖)。本
轮零新见证 —— 纯定性轮:五个存活全部等价或环境性,唯一真缺口
已被既有见证覆盖。**绑定全对的模块入册成本趋零** —— 清扫进入
收益递减区。

## 小面清扫四模块 + 重构可测化(212 轮)
core/middleware(2:Pipeline 索引双界 —— 两翻转全 OOB 崩溃类,
恰界语义已杀)、routing/raw(3:_raw_key 与 methods_for 的前导
'?' 零见证 —— witness 首写反了:注册侧也剥 query,'?x' 路由注册
后键是 'GET ' 空路径,methods_for('?x') 应当可达 —— **注册/查
询两侧同剥,空串两侧对称**;145 sp 鸽笼:键恒 'METHOD path',方
法非空使 sp >= 3)、gateway(1:数字守卫一轮杀)、middlewares/
logger(4:发射阶梯零测试且原生 stderr 不可捕获 —— **重构可测
化**:提炼 _hdr_line_wanted/_out_line_wanted 纯判定函数,见证直
调三恰界 DEBUG/400/INFO;**helper 要用 if 形式 —— return 行不
在 auto 翻转面内**,return 版首跑 0/0 后改 if 形式 3 杀;98 五百
带等价:翻 > 后恰 500 落 400 带同文本 —— **带等价**(两带同文
本,界由下一带兜底)。)

## app_handler 四绑定入册 + auto/#tag 工具 bug(211 轮)
app_handler 13 条件行入册,单绑定 test_testclient 首跑 0 杀
(1 崩溃证明执行) —— 观测面按车道分裂。**拆四键**:main(路由/
派发)、#bodylimit(test_body_limit:恰限 200 + raw 车道 413)、
#legacy(test_problem_details:legacy 400 恰界)、#purelane
(test_python_free_lane:serveable_on_thread)。联合 8 杀:
218(恰限 = limit 通过)、505(_serve_raw 独立限额守卫 —— raw
车道绕过中间件链,该守卫是唯一一道,零见证)、593(< 400 翻
<=:恰 400 必须渲染 legacy 体)、595/597/602(空 body/无 CT/
无 Allow 三守卫短路被翻转则 404 拿不到体)、50(_path_only 前
导 '?')、393(serveable_on_thread 全库零调用,唯一见证是自建
raw-only app 断言 True)。等价 4:211/236(空列表循环空转)、
296(allow_header([]) == "" 同默认)、465(空 pure 集
declares_pure 恒 False 同 fallthrough)。崩溃 1:525 after_
hooks 尾递归 OOB。**工具 bug:--auto + #tag 把带 tag 键当文件
路径打开 —— auto_mutants 须吃去 tag 的 src_path**(203 轮
#wherejoins 只走过非 auto 路径)。**202 轮'键绑定决定观测面'
的结构版:同一文件四车道观测面完全不相交 —— 单绑定入册等于
只测一个车道。**

## 派发式 runner 全库审计(210 轮)
209 轮陷阱的全库排查:44 个派发式 runner 中**仅 datastar 修好,
另有两处同型假 PASS** —— test_agent(test_agent_observability
列表有、elif 链无分支)与 test_llm_provider(test_stream_chunk_
malformed 同型)。两条均从未真正执行过;补派发分支后首跑全过
(22/22、23/23)—— 无潜伏失败,但覆盖缺口闭合。另有 7 文件的
未列函数(test_agent_toolkit/test_devtools/test_sse_journal/
test_ws_heartbeat/test_wsroom 等)经核全部经 main 直调执行,
非死代码;唯一真死的是 test_task_scheduler 的 cron 分钟边界测
试(最长阻塞 60s,故意不接线)—— 已注 docstring 说明。**审计
方法:tests.append 列表 ∩ 派发分支 ∩ def 定义三者对账,差集即
静默假 PASS 或死函数;grep 调用计数 = 1 仅为定义 = 死。**

## datastar 入册 + 假 PASS runner 陷阱(209 轮)
datastar 入册(test_datastar 324 行行为测试,绑定扎实)。6 条
auto 首轮 2 杀 4 存活:真缺口 —— ①空部件省略守卫(byte_length
> 0 翻 >=:空 namespace/viewTransitionSelector 发出空值行,子串
断言看不见空值的行);②换行分隔符(i > 0 翻 >=:载荷首行获前导
\n,contains 式断言恒盲);③字段序(namespace < useViewTransition
 < viewTransitionSelector < elements)。见证:ev.data.startswith
(首字段)+ frame.find == -1(空部件)+ 四字段次序三段断言,6/6
全杀灭。**本轮最大发现是 runner 陷阱:test_datastar 的派发链是
无 else 的 if 串,新测试名无派发分支时静默落到 passed += 1 ——
假 PASS。见证接线后 226/230 从存活变杀灭,但中途一度 15/15 全
过而变异仍在 —— 手动套用变异 + 调试打印才定位。 lessons:①
派发式 runner 接线要两处(列表 + 派发分支),漏一处即静默跳过;
②变异工具报 SURVIVED 而见证看似应杀时,先怀疑见证没被执行 ——
假 PASS 比缺口更隐蔽;③contains 式断言对空值行与首行前导分隔
符恒盲,首行用 startswith 锚。

## MySQL DSN 解析零见证面钉死(208 轮:orm/mysql 入册)
_parse_mysql_url 是纯函数但唯一覆盖(test_db_smoke)需要真服务
器且无服务器时 SKIP —— **SKIP 的测试不是见证**:离线时整个面
盲。新建 test_mysql_dsn(全形状/缺省省略/空部件四型/拒绝两条)
并入册。auto 6/7 一轮杀灭 —— **空部件边界全部在位置 0**:空
userinfo(@host)、空用户(:pass@)、空主机(:3308/db 与 u@/db),
翻转在 0 处或误抛或把两部件粘连。等价 1 白名单:186 last_row_id
守卫需真服务器 —— **离线不可达白名单要写明依赖**(与 205 轮时
钟竞态同类:环境依赖不可构造)。SKIP 优先于覆盖的教训:外部服
务驱动的冒烟测试可以把纯解析逻辑一并带走,使其在 CI 离线环境
恒盲 —— 纯逻辑要有自己的离线单元见证。

## --auto 定性第九轮(207 轮:orm/rowvalue 入册)
rowvalue 15 条件行入册(专测 test_rowvalue 已存在但键未注册 ——
入册滞后)。15 条 auto:真缺口三处 —— **数字档位**(既有见证
全用 1-3,48('0')/57('9')边界未触:"10"/"19"/"0"/"9"/
"1.09"/"1e10" 六见证转杀 277/319/345)+ **恰界**(row[len]
与 column_name(len) 必须抛 —— >= 翻 > 后恰界 OOB 崩溃,2 崩溃
类)。等价 9 入白名单:**NUL 终止符等价** —— 越界一字节读到
 \0,后续检查与原循环出口同拒(空串符号探测/while 上界/点号探
测/指数边界全部同型)。**等价定性第六种武器:NUL 终止符(内存
布局不变式)** —— unsafe_ptr + byte_length 手写解析器的越界一
字节由 NUL 终止符兜底,与 195 轮 NUL 越界读(negative 不可达)
同根源不同形态。入册课:**专测文件存在 ≠ 键已注册** —— 与 202
轮键绑定课互为镜像(那边是键绑错文件,这边是键根本没建)。

## --auto 定性第八轮(206 轮:http/httpdate)
20 条 auto,首轮 9 杀 11 存活。真缺口两组 —— **补零阶梯边界**
(_four_digits 三档 10/100/1000,与 205 轮 _pad6 同构,补 9/
10/99/100/999/1000 后转杀)+ **两年纪 00**(70 割只测了 69/
70,00 应读 2000 却被数字守卫拒 —— '01-Jan-00' == 946684800
转杀,auto 13 杀)。等价 7 入白名单:①大小写归一六条 —— 翻转
在 <= 边界(z 122/Z 90),而月份/时区字母表(GMT/UTC: g,m,t,u,c)
不含这些字母 —— **字母表鸽笼**(205 轮鸽笼的变体:边界字母
不在目标字母表内);②line 252 —— 分词起点漂移只损坏 parts[0]
星期槽,**解析器从不读星期**(HTTP 日期的星期是装饰性冗余,
RFC 允许不校验)。**杀 58-62 与 324 的是第二轮 witness,而
178/180 的边界字母 witness('apr' 的 97、'jAN' 的 65)落在第一
操作数上 —— 翻转发生在第二操作数,守卫两臂的边界要分别核。**

## --auto 定性第七轮(205 轮:core/datetime)
17 条 auto 翻转,首轮 4 杀 13 存活 1 崩溃。定性:真缺口两组
—— **裸时间戳**(无后缀无小数,length 恰 19,pos==n、b==len、
无点号、无后缀四条路径全从未走过:219 长度守卫/239 点号探测/
257 后缀分支/203 数字右界,补 case_bare_timestamps 后复跑转杀
灭)+ **补零阶梯边界**(38-46 五档 < 翻 <= 在 10/100/1000/
10000/100000 与下一档交界处歧义,补 case_pad6_ladder_
boundaries 全边界后转杀灭,auto 12 杀)。等价 3 入白名单:
105/161(us==0 时钟竞态 ~1e-6/次不可构造)、253(三元两臂在
frac_len==3 处同值)。2 条 CRASHED(239/241 翻转后越界读崩
溃)—— 崩溃类语义上已杀(行为差异可见),工具单列不计数。
**等价定性第五种武器:时钟竞态不可构造(概率不可达)**。

## UPDATE 执行级值落地面钉死(204 轮)
UPDATE 渲染见证(占位符文本 + 参数序)在 150 轮已有,但数据
**真落地**从未确认:SET 列漂移(两 SET 项恒取首列)让 role 永不
更新、值漂移让每列绑同一个值、WHERE 参数前置让过滤器值落进首
个 SET 槽(不匹配任何行 → 0 affected)。test_update_exec_face:
affected == 2 + 逐行持久值断言(get(name).as_text())+ 旧值归
零 + 过滤 DELETE(删 1 行余 4 行)。#updexec 键 3 变异(值漂移/
列漂移/WHERE 前置)全杀灭。**渲染见证确认 SQL 形状,执行见证
确认数据落地 —— 同一语句两层契约,占位符文本对绑定错位恒盲
(198 轮课的 UPDATE 版)。**附带课:Mojo rvalue 上不可调
mutating 方法 —— Query[User]().filter_eq(...) 编译错,链式
Query 构建必须命名变量(TypedRow/Row 取列 API 三次试错:[]= 
Int 索引、get(name) 返回 DbValue 需 as_text、get_str 属
TypedRow 不属 Row)。

## WHERE 混合 AND/OR join 序钉死(203 轮)
既有见证停在两条件(filter+or)或全 OR 链 —— 三条件混合
(filter, or_filter, filter)从未走过,join 索引映射(条件 i 用
joins[i-1],即它**之前**记录的 join)从未被走过第二元素之外。
见证:精确文本(name = ? OR name = ? AND role = ?)+ 参数序按
条件序 + 执行(Alice or (Bob AND admin) → 1 行)。#wherejoins
键 3 变异(join_idx i-1→i 移位 / 恒取 joins[0] / 首条件获伪
join)全杀灭。**定性产物两条不注册的等价/死臂**:①if join_idx
< n_joins 守卫冗余(join_idx 上界 = n_joins-1,翻转恒等价);
②elif i > 0 的默认 AND 臂经公共 API 不可达(or_filter 作为首
条件也恒记录 OR —— 过滤器与 join 表永远等长差一)。守卫与死
臂要在台账记录而非注册变异。

## --auto 定性第六轮(202 轮:migration)
migration 6 auto 3 杀 3 存活定性:真缺口 2 —— **rollback_dir
目标版本边界**(752 target_idx < 0 翻 <=:目标 = 首个已应用版本
时误读为未应用 → 提前返回 0;757 i > target_idx 翻 <:回滚集反
转 —— v2 套件只走过 rollback_to,目录孪生函数盲)补 target =
首个版本的 rollback_dir 见证后复跑转杀灭;等价 1 —— 527 的冗
余条件(len > 0 and != ""),> 翻 >= 只删冗余半,!= "" 仍担
守卫 —— **冗余守卫的半边翻转恒等价**(与 194 空表归零臂同类
但机制不同:那条是数学不可达,这条是逻辑子sume)。附带补了
PRAGMA 类型优先契约见证(表已存在时 VARCHAR(30) 逐字重发,
非 comptime TEXT 默认)。

## _quote_idents 复数姊妹第四层(201 轮)
200 轮单数副本扫完,第四层自然浮现:engine._quote_idents、
async_engine._quote_idents、pool_session._quote_py_list 三份
**批量版零见证**(测试零引用)。补三见证(转义 + 调用序双断
言:['a"b','plain'] → ["a""b","plain"]) + 6 变异(每副本丢转
义 + 索引漂移恒取首项)全杀灭。**姊妹面是分层结构:单数钉完
才见复数 —— 扫描按调用链下钻,不是一次性普查。**

## 六份 _quote_ident 副本姊妹面(200 轮)
_quote_ident 在 orm 里有**六份副本**(query/engine/async_
engine/migration/pool_session/relationships)—— 转义逻辑同形,
但单元见证只钉 query/async_engine/migration 三份;engine 方法、
pool_session、relationships 三份零见证 —— 任一副本丢转义无人
看见。补三见证(各测试文件 import 各自模块的副本)+ 三丢转义
变异全杀灭。**复制粘贴六份的契约 = 六份都要钉,一份钉了不等
于六份都钉**;变异注册的 rep 缩进按 pat 前缀判别会翻车(4sp
前缀判别把 8sp 方法体错降到 struct 层 —— INVALID-COMPILE 排查
了三轮)。**工具报 INVALID-COMPILE 时手动套用变异编译是唯一
可靠的判别手段** —— 错误信息里的行号与缩进直接指认缩进 bug。

## --auto 定性第五轮(199 轮:mcp/types / orm/model)
types.mojo 4 条 auto 翻转:真缺口 2 处 —— line 339/471(空
required/arguments 列表仍渲染键)—— 补省略契约见证(空 schema
无 "required" 键、无参 prompt 无 "arguments" 键,dumps 子串断
言)后复跑转杀灭。等价 2 条入白名单:line 601(n==0 → 空 Span
→ 空串同结果)、**line 792 同长 tie-break 用鸽笼论证不可达**
(两个不同等长键不可能同为同一 URI 的前缀 —— later-vs-first 永
不决定任何东西;docstring 里的 tie-break 语义是旧实现遗迹)。
orm/model 零比较条件行 —— auto N/A,入册空键。**等价定性第四
种武器:鸽笼论证(结构不可达,非数据不可达)。**

## 投影列序 + HAVING 参数序钉死(198 轮)
select_col 多列见证只有行数(2 列),列序漂移 [i]→[0] 不可见 ——
补 startswith 文本断言(SELECT "name", "id" 呼叫序);HAVING 文
本断言从不绑定参数 —— 参数合并(WHERE 后追加)是绑定序契约,
翻 insert(0,...) 后 sqlite 把 'admin' 绑到 COUNT 比较,组静默
消失(1 行 vs 0 行)。#proj 键 4 变异(索引漂移/丢引号/绑定序
翻转/参数永不绑定)全杀灭。**占位符 SQL 的参数序是纯执行级
契约 —— 文本断言恒盲,必须走 driver 执行。**

## 分隔符模式全库扫描 + group_by 多列面钉死(197 轮)
196 轮双重叠加分隔符 bug 的推广:全库 grep append(", ") 邻接
join —— **模式全库唯一**(query.mojo 已修),_build_group_by 走
的是纯 join 正确形态。但其多列路径同样零见证(所有见证停在单
列 role)。test_group_by_face:文本精确断言 GROUP BY "role",
"id" + 执行断言((role,id) 对全异 → 5 组 vs 单列 3 组)。#group
by 键 3 变异(空表仍得 GROUP BY / 列索引漂移 / 丢关键字)全杀
灭。**姊妹渲染函数同构但不同形态 —— 一个有 bug 一个没有,分
隔符形态要逐函数核而非类推。**

## order_by 多列面钉死 —— 真生产 BUG 首例(196 轮)
单列见证 blind 多列:order_by(role).order_by_desc(id) 渲染出
**ORDER BY "role" ASC, , , "id" DESC —— 无效 SQL**。手写分隔
符(if i > 0 append ", ")与 sep.join(", ")双重叠加,多列排序
从未被任何测试或调用方走过 —— 见证写下的瞬间 bug 显形。修:
删手写分隔块,join 独担。query#orderby 键 5 变异(方向配对/
方向翻转/列索引漂移/分隔符丢失)全杀灭。**清单的价值证明:变
异测试写见证的过程本身就是找 bug 的过程 —— 契约执行到第二条
数据时才见分叉。**

## --auto 定性第四轮(195 轮:http/problem / a2a/http)
problem.mojo 24 条 auto 翻转 8 杀灭,16 存活逐一定性:**真缺
口 2 处**(line 334/353 的 at < 0 翻 <= 0 —— needle 恰在字节 0
的裸成员文档,补 strip_instance 与 problem_from_body 裸体见证
后复跑转杀灭,auto 通道 10 杀灭)+ **等价 14 条入白名单** ——
指针扫描边界类:Mojo String NUL 终结(实验实证 p[n]==0)使越
界单字节读命中不匹配谓词;detail="" 渲染同缺席(to_json 守
卫 byte_length);raw 恒带引号 ≥3 字节;合法 UTF-8 不以连续字
节开头;良构 JSON 恒经引号 break 退出。a2a/http 零比较条件行
—— auto N/A(与 pipeline 同类)。NUL 终结是本类等价的一手实
证依据,写 nul_check.mojo 实验而非凭记忆断言。

## LIMIT/OFFSET 端点含端点钉死(194 轮)
"0 = 子句缺席"是 limit/offset 的文档化契约 —— 三个 SQL 臂
(SELECT/UPDATE/DELETE)的渲染守卫 > 0 翻 >= 0 后:SELECT 侧
LIMIT 0 静默清空查询(执行级杀灭)、OFFSET 0 渲染进 SQL 文本
(OFFSET 0 执行级是 no-op —— 只能靠 _build 文本断言杀灭,再次
验证"SQL 文本断言是执行面的独有观测点");UPDATE/DELETE 侧
LIMIT 0 是语法错误(既有 bare 测试直接杀灭 —— 恒真守卫在带
语法的驱动上是免费杀灭面)。值渲染 ±1 由跳行执行测试杀灭
(ids 4,5)。query#limoff 键 6/6。

## 共享守卫的调用方边界钉死(193 轮)
_decode_signed 是 int2/int4/int8 三个调用方共享的严格解析器,
已注册变异只覆盖共享守卫(if acc > max_pos 翻 >=,int8 见证
杀灭)—— **各调用方的边界常量(32767/2147483647/9223372036
854775807)是无变异的数据**。见证面同样不对称:int8 有 max 解
码断言,int2/int4 只测了溢出拒绝,合法 max 无见证。补 int2/int4
 max 见证 + 三个调用方边界常量变异(每调用方 max_pos 减一),26/
26。**共享函数只钉守卫不钉调用方常量 —— 常量参数是变异面**。

## orm/pg/text 小编解码族补钉(192 轮)
pg/text 已入册 18/18,但扫描名单上的五个名字(encode_float32/
decode_float32/encode_int32/is_infinite/decode_text)仍零见证:
float64 specials 有 witness 而 Float32 姊妹函数没有,错误重包装
只查 raise 不查消息。case_small_codec_family 补:float32 四特
值 + 解析、int32 三边界、is_infinite 大小写契约(PostgreSQL 发
小写 infinity,float 拼写 Infinity 不是时间戳无穷 —— 大小写敏
感)、decode_text 多字节身份、错误消息带违规文本。5 变异追加
入现有键,23/23。**错误重包装的钉法:断言必须看消息内容,只
查 raise 杀不了丢文本的变异**。

## 零见证扫描误报定性 + timeout 脱敏钉死(191 轮)
全库模块级公共函数零测试引用扫描:80 个命中 —— 逐一核对后绝
大多数是**间接见证误报**(mcp 六个 store setter/getter 全在
dispatch 路径上被 test_mcp 触达;url_for 两函数有专测文件;已有的
入册覆盖)。**名字级零引用 ≠ 零见证** —— 188 轮"结构性缺口已榨
干"结论第三次成立。真缺口在 dispatch 的 verbose 分支细面:
timeout 优先序的安全属性(verbose=True 下 handler 抛的 "timed
out..." 异常仍只回确定消息,内部信息不漏)+ 插值契约(脱敏消息
带工具名)。mcp/dispatch 首次入册,4 变异全杀灭。

## filter_* 死委托族钉死(190 轮)
六个零调用 filter 委托(filter_neq/gte/lte/like + or_filter_
neq/lt):操作符串流入 _add_filter/_add_or_filter 无见证 ——
变异换符(!= → =、>= → >、LIKE → =)静默反转谓词。行数断言
全杀灭。**首轮 or_filter_lt 存活的教训:OR 组合的边界行被另
一分支覆盖时 lt/lte 不可观测** —— eq(name,Alice) OR lt(id,3)
的边界 id3 恰是 viewer,换成 eq(name,Alice) OR lt(id,3)(边界
行在另一分支外)后杀灭。对称面选 witness 要先验"边界差异点
是否在集合运算中存活"。

## --auto 定性第三轮(189 轮:validation/auth)
auth.mojo 为 flare.http.auth 转发,field.mojo 无条件行 —— 均
N/A。schema.mojo 6 条翻转 4 杀灭:line 218(quote-strip 的
>= 2 翻 > 2)定性**等价入白名单** —— 分支守卫非字符串 raw_
json,外部 json.value 库对 number/bool/array 的 raw_json 永无
环绕引号,2 字节带引号 raw("")因 is_string() 先行不可达 ——
防御分支的等价翻转;**外部库行为是等价定性的一手依据**。
line 340(_join_enum i>0 → >=0 前导逗号)为真缺口 —— 既有见
证只查子串 "must be one of",强化为精确拼接断言后入册,
schema 全键 9/9 杀灭。auto 通道三轮定性累计:白名单 11 条
(fsio 3 + context 3 + orm.query 3 + schema 1 + 1 良性存活),
真缺口 3 处全钉死。

## 见证-变异对称面扫描(188 轮)
机制化找"已钉变异 A 的对称面 B 有 witness 无注册"模式 ——
首轮落 trace/context 两族:①tracestate 字符类检查 5 个(z/9
连续字符、key/tenant/system 的 z 首字符 —— 185 轮边界电池的见
证背书)收编 #charset 键 5/5 杀灭;②build 侧 new_len>512 上限
(parse 侧 512 已钉,build 侧对称面)补进 #bounds 至 5/5。六杀
灭零新用例 —— 对称面注册是清单的零成本增量通道。健康度盘点同
轮完成:目录级零键目录为空,部分覆盖 Top3(http 13/29、orm
7/17、agent 11/19)中未绑定文件多为环境制约或 flare 转发;
headers.mojo 是 flare.http 转发,不在变异范围。

## --auto 扩样收尾(186 轮:orm/query / agent/pipeline)
orm/query 23 条边界翻转,16 杀灭,7 存活 —— 其中 4 个是空过滤
路径的恒真守卫(len > 0 翻成 >= 0):既有调用全带 filter_eq,
bare-SQL 臂从未执行,翻转渲染出尾部 WHERE 由 driver 报错。补
空过滤用例(count/exists/update/delete 全走裸 SQL 臂)后复跑
20/23。余 3 存活定性等价并入 BENIGN_SURVIVORS 白名单(尾部
join 槽永不索引 / 尾空格不可观测 / join_idx==n_joins 在
range(n_filters) 内不可达)。agent/pipeline 无条件行 —— auto
通道不适用于纯 Python-glue 模块(与 datetime 结论同向:算法核
与 glue 都该走 curated 通道,auto 只吃守卫丰富的业务模块)。
4 个空过滤守卫收编 #bare 键(4/4 杀灭)。--auto 扩样至此收档:
五键轮扫(fsio/responses/trace.context/orm.query/agent.
pipeline),定性存活 7 个等价入白名单,补断言缺口 3 处。

## --auto 抽查扩样(185 轮:trace/context)
trace/context 20 条边界翻转,三测试文件轮跑:test_trace_span 0/20、
test_sampler 0/20、test_tracestate 3/20 —— 同一模块绑定不同测试
文件的结果天差地别。**auto 翻转目标是优先序首个 op(<= 先于 >=
先于 < 先于 >),不是行内第一个比较** —— 分类存活必须先算准翻转
落点。补边界用例(z/9 字符类边界、256/127/14/512/32 全部含端点、
满员替换、new_len==512)后 test_tracestate 跑到 17/20 + 1 崩溃;
line 69 由 test_sampler 的 flags 09 用例杀灭;余 71 等价(奇偶不
变,TraceContext 只暴露 sampled Bool)+ 359 崩溃。入册 #bounds 键
(4 变异全杀灭)。

## --auto 回归抽查(184 轮)
随机抽两键跑条件边界翻转(> ↔ >=):fsio 3/6 杀灭,3 存活均为等价边界变异
(空文件 size>=0 与 EOF n<0 边界行为相同,良性);responses 2/3 杀灭,
1 存活暴露 json_response_list 前导逗号缺口 —— 子串断言看不见 [,"a"]
的非法 JSON,强化 startswith('[{"') 后入册 #array 键(1/1 杀灭)。
结论:--auto 存活 = 等价变异或断言弱度信号,两者都要人工定性。

## 三模块入册 + _system NUL 终止 bug(220 轮)
worker/mcp-session/cli-runner 三键入册(纯 auto 面,各 5 变异,收
益递减区实测尚有 5 杀可捡)。session 首跑 0/5 的全部原因是绑错
测试文件 —— 改绑 test_mcp_sse(直连 _broadcast_frame/
_mcp_sweep_sampling/session 过期)后,空队列心跳与 index-0 prune
两个见证 sse 套件本就备好,2/5 即杀。runner 补三见证:exit-0 仍是
退出(>= 翻 > 后 _first_exit_code 报 -1,把干净退出当活着)、
run_once 失败路径返回 1(rc >= 0 翻转把 worker 的 0 当进程码返
回)、exit-0 worker + 死端口走完整 build→spawn→probe 链。**额外
收获:揪出生产级 bug —— runner._system 假设 Mojo String 经
unsafe_ptr 天然 NUL 结尾,实际拼接后的缓冲区残留堆字节漏进
system() 当 shell 输入(ld 收到 -lpython3.14} 和整行垃圾,链接随
机失败);修复为 as_c_string_span()。** 白名单 10 条:argv 入口×2
(测试进程 argv 固定不可注入)、worker_count 恒等钳制(n==1→n=1)、
监控环不可达、_now() 不可注入时间恰界×3(等号窗口 racy)、await
时序×2(同布尔结果只多 10 秒)、rc<0 钳制被二重守卫吸收(rc==0
两个分支同返回 1)。教训:①绑定文件要选覆盖面最全的那个,不是
同名前缀的;②"裸 mojo build 找不到 std"是 pixi 激活 env 未注入
(MODULAR_HOME=…/share/max),测试里从 PATH 上的 mojo 反推即可;
③strace -f execve 是定位 system() 串损坏的唯一捷径。
## 覆盖面回填五键(222 轮)
源文件审计:227 个 .mojo 中 79 个无键,其中 ~35 个是 re-export 垫片;
真逻辑未覆盖但有专属测试的 5 键入册(auto 面 10 变异):
migration_scripts 2/4、a2a/client 3/3、graceful 1/1、testing/client
0/1、postgres 0/1。新见证:非数字/混合数字迁移文件名(next_migration
_number 的数字三元组守卫 —— auto flip 命中 b0<=57→<57,只有 b0=='9'
才发散,901_zzz.up.sql 见证钉住)、退化 scheme 的 _origin_url(://host
与 https:/// 仍剥离)、max_retries=0 的 policy() 回默认 backoff 0.5、
body_lines 尾随换行裁剪。auto=0 的四键(lifecycle/concurrent/sqlite/
mcp/resources)需 curated 面才可入册,留作后续。
## curated 三键全杀 + lifecycle 判非可变异(223 轮)
auto=0 四键逐一处置:concurrent(2 curated,全杀 —— with-cancel
重载忽视调用方令牌由 pre-cancelled 见证杀,池上限漂零由 cap>0
见证杀)、orm/sqlite(3 curated,全杀 —— _db_path_from_url 四形态
见证:绝对剥净/相对剥后仍归一化 ./、裸相对补 ./、:memory: 不动;
注意 sqlite:///relative.db 先剥前缀再补 ./,断言别只写剥后值)、
mcp/resources(6 curated,全杀 —— 逻辑全是内嵌 Python 字符串,
变异改字符串内守卫即可,现有 file/sqlite/http 正反见证直接杀;新
补下划线表名见证)。lifecycle.mojo 判非可变异:四个纯委托回调包
装结构,无任何可观测行为面,不入册。教训:①见证必须接入 main 的
分发 if 链(tests.append 只入名单不加分支 = unknown test);②
pattern 要按源码真实文本写(拼接表达式不匹配);③混合形态的转换
函数,断言要算全链路(剥前缀 + 相对归一化叠加)。
## agent/http 重新绑定 + sqlite_ffi 内省(224 轮)
agent/\* 六文件评估:auto 面 5 个,绑定测试三缺二 —— http 与
http_events 改绑 test_agent_hitl(审批/HITL/泄漏清理全覆盖)后,
同步 202 与空队列排水两个见证现成即杀。新见证:流暂停帧
(/agent/stream 的 pause 分支必须向订阅队列写 event:
approval.paused 而非 event:error —— 用 body_stream 有界排水
断言,keep-alive 永不终止所以不能裸排水)。sqlite_ffi 的缓存
上限是内存契约非行为契约(淘汰与否行为相同),加 cache_len()
内省访问器(_db_path_ref 先例)后 cap 见证即杀。__deinit__ 的
rc>2 引用计数门判良性:rc==2 窗口要求订阅 dict 除源自身外无任
何持有者,单元测试必有 cell 扇出列表或局部变量的额外引用。
教训:①绑定文件继续选覆盖最全的 —— hitl 一文件同时覆盖三键;
②流式响应的见证要排水 body_stream 且必须有界(队列空时源源发
keep-alive);③内存契约类变异(缓存淘汰/池上限)加内省访问器
是合法出路,不必硬等行为发散。
## app 入册 + trace/export curated(225 轮)
app.mojo 六变异点分类:597(max_body_size 0 契约)由既有
test_limit_zero_blocks_all 即杀;787 的空 tag 被 _emit_tags 下游
再滤、869/1046 是空洞长度守卫、998/1017 只在真实 serve 路径
可达 —— 五点 runner 直接判良性。trace/export 两 curated 即杀:
parentIdx 改名由既有 parentIdx 不可见见证杀;duration 守卫
翻转需加严既有断言(finished span 的 durationMs 必须为数字,
只查键存在杀不掉 —— null 值也算键出现)。orm/driver 判非可变
异(纯 trait);ws/app 需活 WS 服务器暂缓;span.mojo 无条件面。
教训:断言键存在 ≠ 断言值正确,守卫翻转常把值变 null,断言要
钉到值形态(数字 vs null)。
## toolkit + registration curated(226 轮)
agent/toolkit 七 curated:六杀一编译无效 —— ToolPermission 自定
义 __eq__ 未派生 __ne__,`p ==`→`p !=` 不编译,此类属编译级无效
而非行为变异。三新见证:grep 恰 200 条上限(>=→> 发散在
len==200)、bash 失败 [exit 3] 前缀(flip 把失败走成功臂且污染
成功输出)、web_fetch 成功路径 —— or→and 后两守卫变体拒绝一切
URI,拒绝见证无法区分,只能用真 200 响应杀:python -m
http.server 18471 以 cwd=工作区起静态服务再 fetch a.txt(注意
mock MCP server 对裸 GET 要 Session-Id 头,web_fetch 不带头,
不可用)。mcp/registration 五 curated 全杀:五处
`handler_name if != \"\" else name/uri` 三元键选择,新见证
用 name=\"t1\" vs handler_name=\"impl_1\" 相异对,
mcp_get_handler(\"impl_1\") 调用成功才对 —— 既有测试全用
name==handler_name,键翻转不可观测。
教训:①相异性是键选择类契约的命门,同名见证测不出键翻转;
②or→and 守卫翻转会拒绝一切 —— 唯一杀法是补真成功路径见证;
③自定义 __eq__ 的结构体,p == 翻转常不编译(无 __ne__),属编译
级无效。
## multi + http_state curated(227 轮)
agent/multi 五 curated:slot 缓存/空计划/零 worker/planner 分支
四杀 + 构造翻转崩溃即捕获 —— planner/aggregator 的 Optional 传
参翻转触发原生崩溃,按崩溃类记。http_state 三杀一良性:审批命中
反转由 hitl 全流程杀;in-flight 去重反转的新见证走了弯路 —— 我
先假设同消息二次暂停共享同一 approval_id,实际设计是
_pause_for_approval 对已存在 in-flight 直接 502(replay
diverged);见证要按真实契约写,且测试前必须 agent_state_reset
清前序测试遗留的 pending(否则首跑就 502)。no-db 守卫翻转由
hitl 无 db 流程杀(AgentPersistence("") 崩溃);conn 缓存守卫在
hitl 流不可达(db=="" 提前返回)判良性。
教训:设计守卫的见证先读契约文档字符串 —— _pause_for_approval
明确写了 \"answer 502 instead of minting a second approval\",
凭直觉写共享 id 见证必错;进程内共享 cell 的套件,每个新见证
开头要 reset。
## cli/dev + http_approval curated(228 轮)
cli/dev 四 curated 全杀:排除模式匹配反转与 skip 反转由同一个
快照内容见证杀(snapshots 私有字段可直接访问,断言排除文件不入
快照而被观察文件入);新文件见证(prev is None 臂)翻转后读
None[0] 被 except:pass 吞掉返回 False,恰被 _has_changes()
True 断言杀;同字节长度重写的 mtime-only 变化证明 or 是承重墙
(sleep 0.05 保证 mtime 推进)。http_approval 七 curated 全杀:
approve/reject/status 三 handler 的 404/409 守卫与重放去重守卫
由 test_agent_hitl 一文件全包(503/202/502/409/404 流程齐全,
绑定它而非 test_agent_approval);_task_json 三字段守卫翻转
静默丢 approval_id/content/error —— 新见证直接 persist_save_task
写入全字段行再 GET /agent/tasks/{id} 断言三字段在响应里。
http/http3 判暂缓:11 条件全是 FFI/线程内部(rc/GIL/pthread),
无可观测行为面;devtools/panel 无条件面。
教训:字段省略类序列化守卫(!= "" 才输出)的杀法是写全字段行
再断言每个字段都在 —— 翻转后静默丢字段无任何错误征兆。
## agent/agent 收官 + ws/app 判非(229 轮)
ws/app.mojo 判非可变异:仅有的两个条件(while True/CLOSE 分支)
在模块文档字符串的示例代码里,真实代码只有两个薄包装
(run_ws_server/multicore 直通 WsServer.serve),无可观测行为面。
agent/agent 最后两条件入册:deny_tool 去重早退(翻转后二次
deny 产生重复项,len 断言杀)与 allow_tool keep 过滤(翻转后
丢掉其他黑名单项并静默重新启用被拒工具,内容断言杀)。至此
227 个 .mojo 全部定性:197 键入册,30 个判非(垫片/纯 trait/
无条件面/文档字符串/FFI 内部)。full gates 长跑回归通过
(182s)—— 本轮还抓到并修掉一个我自己引入的未用变量警告
(for i in range(250) → for _),零警告门禁是真的会把新见证
拦下来的。
教训:入册新见证后要立刻跑一次 full gates,零警告门禁会盯上
测试代码里的未用变量。
## auto 翻转器扩面:==/!=(230 轮)
auto_mutants 此前只翻 < 系四算子,等值守卫全留给人工 curated。
扩入 == ↔ != 后试跑三键:sqlite_ffi 1→33(FFI rc 检查极多,
暂不入册)、http_pipeline 1→5(concurrent 无新增)。http_pipeline
实跑 4 存活全在 HTTP 层,一个见证杀四:空 body→400(flip 后
loads("") 起垃圾 run)、缺 input→400(flip 后空 input 起真 run
答 200)、内存命中 run_id 轮询 200(has_rec 翻转让全部内存 run
落到 404)、/runs 名单只含本管线(名字过滤翻转让别的管线的
run 混进来)。教训:入册新见证后跑零警告门禁没拦住的点 —— 这次
s[a:b] 切片与 loads 导入源(json.prelude 非 flare.json)都编译
器当场抓了,fast gates 不编译测试代码,首验必须 mojo build。
教训:等值守卫与序守卫同等承重,auto 翻转器不翻 == 是历史缺口;
FFI 密集键(rc 返回码检查)的等值翻转大多崩在 ctypes 层,入册
前先 --auto 试跑看 CRASHED 比例。
## sqlite_ffi 等值翻转全量入册(231 轮)
33 个 auto 等值翻转零崩溃、26 个被既有测试即杀 —— sqlite_ffi
从 1 键扩到 33。7 存活定性:errmsg/column_name 的 ptr==0/n==0
四守卫是防御性的(SQLite 对合法查询从不返回 NULL,strlen(0)
不可达);:memory: 守卫是死代码 —— startswith("sqlite:///")
分支先命中,精确匹配分支两个方向答案相同;__deinit__ 的 db==0
守卫翻转后 sqlite3_close_v2(0) 是文档化的无操作。剩 547 的
executemany 步循环:SELECT 进 executemany 才产生 _ROW 步,
DELETE 与空 SELECT 直接 _DONE —— 首版见证用 DELETE 杀不动,
换成 SELECT x FROM r WHERE x=?(真有行)后即杀。
教训:①SQLite 语句类型决定 step 返回序列,见证必须选对语句;
②防御性 NULL 守卫翻转到 strlen(0) 的 UB 路径,但触发条件在
真实查询里不存在 —— 白名单并写明理由;③死守卫(被前一分支
完全覆盖)是两个方向同答案的等价变异。
## app openapidocs 入册 + graceful 定性(232 轮)
app.mojo 增量 7 等值翻转分两簇:mount_openapi_docs 四守卫
(GET 过滤/spec 探测/docs 探测/descs 过滤)由 test_openapi_docs
绑 #tag 第二测试键全杀;SSL 守卫 965/992/993 在 run() serve 路径
不可达不入册。descs 过滤的杀法走了弯路:用户同时注册两个 doc
路由会早退(776 if has_spec and has_docs return),descs 循环根本
不跑 —— 翻转不可达;既有 test 1 的 assert_false(\"/docs\") 杀不
到,因为挂载路由在 walk 之后才加入,metas 里本就没有。真分支
是\"只注册其一\":部分注册走 descs 循环,过滤守卫承重 —— 新见证
只注册 /openapi.json,断言 stored spec 无泄漏。
graceful 五 auto 翻转:1 即杀(timeout_ms),4 个 pthread/signal
防御守卫测试流不可达,白名单化并注明理由;键不入册。
教训:①早退分支让下游守卫不可达,见证要构造\"走到\"该守卫的
输入(部分注册);②第二测试绑定用 #tag 键复用同一源文件;③
调试变异最好手动 apply + 临时 dbg 测试打印,比盲改快。
## 白名单复审 + persisted pending 见证(233 轮)
白名单 116 条全量审计:auto 风格 114 条逐条回查源行(行号 +
翻转后代码仍在原行)、curated 风格 2 条回查模式唯一性 —— 零漂移
零孤儿。multi 的 ==/!= 增量为零(auto 1 条,已被 curated 覆盖);
http_state 增量一条:persisted pending 按消息查回循环 —— 见证
直接调用 _approval_id_for_message(模块内函数,无需 HTTP 流程):
persist_upsert_approval 写 pending 行 + cfg_set db_path,内存
无命中时回查持久层,断言按消息找到 id 且无关消息答空。
教训:①curated 追加条目要插在该键 rules 列表闭括号之前,插到
]) 之后会造裸元组语法错(好在 ast.parse 拦住了,文件未写坏);
②模块内函数直接调用比走 HTTP 快得多,守卫在 db 配置流才可达
时用 AgentPersistence(path) 造持久层前置。
## openapi/gen 空值发射簇(234 轮)
gen.mojo 991 行 95 条件,auto 试点 76 条:37 即杀、38 存活、
1 崩溃 —— 最大的未扫面。本轮入册字段发射簇 10 条(#auto 第二
测试键,gen 主键绑 test_openapi.mojo 已有 10 curated)。
关键手法:省略空字段的守卫(`byte_length() > 0` / `len > 0`)
翻转是 > → >=,两个方向只在**空值侧**分叉 —— 见证必须两头
钉:满字段行断言逐字段在(byte-exact),再加空字段路线断言
空值噪声("enum":[]/"minLength":0/"default":\"\"/
"description":\"\"/"tags":[\"\"]/"summary":\"\")
缺席。首版见证只有满字段行,5 个 byte_length 守卫存活 —— 它们
的翻转对非空值与原版同输出,只有空路线才暴露。
教训:>= 0 翻转对非负长度恒真,只做空值侧才可观测;单见证十
守卫两方向各一断言,成本极低。
## openapi/gen tag/params 簇(235 轮)
gen#auto 10 → 20:path_tag 字节扫描器(前导斜杠/段扫描/标题化)
与 parameters/required 数组发射。四个弯路:
①path_tag 只在 auto_route_descs 里应用 —— 见证必须走 Router
派生,RouteDesc.new 的 tag 参数不经过扫描器;
②auto 生成器翻行内**第一个**匹配算子 —— 829/835 的实际翻转是
第二个比较的 <=(122/90 边界):见证要用边界字符路径 /zoo →
"Zoo"、/xZ → "Xz",改 first 比较的手动调试误杀方向;
③重写见证时丢了 mixed body —— required 数组的逗号连接器翻转
产生畸形 JSON,必须有含 required 字段的 spec 才暴露(JSON 解析
断言);④820 end<=start 守卫:end<start 不可能,end==start 落到
raw-empty 守卫同样返回 "" —— 等价变异白名单。
教训:同行多算子的 flip 语义要看生成器实现,不看直觉;调试
变异手动 apply 仍是最快路径(本轮三次)。
## openapi/gen ref 工具 + 提取器簇(236 轮)
gen#auto 20 → 32(24 杀 + 8 白名单)。新杀五条:
_short_name 前导点边界(.Item → Item,一个断言杀 r<=0 翻转与
_char_rindex 跳过 i=0 两个方向)、_append_unique_refs 去重与
顺序(翻转后重复入列/新 ref 不入)、_extract_path_params 空花
括号不产生无名参数、operationId 花括弧跳过分支(翻转后 alnum
全被吞,断言 get_users_id_posts 字节精确)。白名单七条等价:
_ref_targets 前缀恰在末尾/空名分支(原版也不产 ref)、escape
尾发射追加空串、seen_refs 守卫对空 schema 无操作、path_params
一过尾防护界、tag 赋值守卫覆盖默认空值。弯路:重写见证时丢
mixed body 使 required 逗号断言失效 —— 已在 235 轮记过,本轮
复核发现 operationsId 断言要放 Router 派生 spec 上。
教训:ref 工具函数直接调用最小化见证面(5 断言杀 5 守卫);
等价定性要写清不变量(原版在该边界同样不产 ref)。
## openapi/gen 类型工具簇(237 轮)
gen#auto 24 → 36(28 杀 + 10 白名单)。新杀四条:_json_type_of 的
List[] 空内层(翻转后发射 items:string)、float SIMD 在下标 0
映射 number(> 翻转边界,非 float SIMD 走 integer 分支对照)、
_sub_index 等长针匹配(翻转后等长返回 -1)、全 Optional struct
无 required 数组(_OptOnly 夹具,len(req) > 0 翻转必发射空数组)。
白名单两条:点号不可能出现在反射类型名首位(等价)、_char_index
start<0 归零防护界(调用方传 li+5 >= 5 不可达)。912 Optional
前缀翻转对非 Optional 类型切片越界 —— 崩溃类定性,不入册。
弯路:白名单 desc 含双引号(".\")时手写转义必错 —— 用 repr()
生成;mutate.py 行尾混杂,锚点行尾要按目标行实测。
教训:下标 0 是 >=/> 翻转的普遍分叉点 —— 反射类型名恰以哨兵串
开头(SIMD[DType.float)时才可观测;全 Optional struct 是
required 数组发射守卫的最小见证。
## openapi/gen 收官:安全/分组/引用簇(238 轮)
gen#auto 28 → 42(42 杀 + 10 白名单),gen.mojo 76 条 auto 全扫
收官:52 即杀(含未入册者)、10 白名单、14 存活全部被 #auto 键
见证覆盖。新杀 14:tags 去重/跳空、path 模板分组(去重 + found
边界)、security 空表=public/钉列表、server_url 覆盖、basic
scheme 无 bearerFormat、组件重名 raise、悬空 $ref raise(需注册
无关组件才暴露翻转)、组件/安全/参数/required 四处逗号连接器
(JSON 解析杀)、_char_index 首匹配。
三个大弯路:
①--auto 复扫默认绑主键测试(test_openapi.mojo),#auto 见证不
生效 —— 复扫要 --test 指定;
②入册脚本的上下文条目曾把 mut 写成 orig(替换条件用错行),六
条空操作假存活;mutate.py 行尾混杂,ctx 条目必须按目标行实测
行尾(LF/CRLF 混存)—— 用 splitlines(keepends=True) 原样切片;
③修文件时一次错误拼接把测试文件复制出 182 行重复段 —— git
checkout 回滚到提交版再干净叠加是唯一正解。
教训:见证断言的观测点必须与守卫同函数(py(json_str) 丢了导致
591 假存活);py_one 等计数 lambda 的返回值必须 assert_true 包
裹;json.loads 对重复键宽容 —— 分组守卫用 count==1 断言。
## http/negotiation 开面:q 值/排序/条件/Range 簇(239 轮)
negotiation#auto 68 候选 → 53 杀 + 15 白名单,基线首扫 16 杀
→ 37 存活 → 全灭。新增守卫簇:_parse_q 缩放(点分/空整数位/
1-2 位小数刻度)、media_quality 排序(等秩升 q、specificity 逆转、
类型通配)、select_encoding(identity/wildcard/显式拒绝)、
best_language_match(前缀匹配/q=0 拒绝/通配降级)、etag 列表
解析(空引号/空片段)、unmodified_since epoch 边界、parse_range
(后缀/开区间/单字节/越界 416)、_lower 端点。
关键教训:
①入册脚本一次成型:splitlines(keepends=True) 原样切片 + 行尾
保留 + 上下文自动增长,68 条零返工(238 轮六条空操作的教训已
固化成模式);
②flip 的算子选择看 rep 不能看行首:line 157 行首是 rank > best
_rank 但实际翻第二个算子(rank == → !=)——见证必须按 rep 定向;
③等秩分叉要升序 q(0.2→0.9):降序输入翻转后结果不变是假见证的
典型形态(157/165 两处);
④BENIGN_SURVIVORS 只重映射 SURVIVED——CRASHED 型良性(604 _trim
hi 侧越界读)要同步扩展 remap 条件,白名单加进 rules 列表只会
多出一条重复变异;
⑤语言通配降级见证:tag 先行设 best_q,后随等 q 通配才可观测
(277 单通配无分叉)。
## http/static 开面:MIME/路径/Range 读簇(240 轮)
static#auto 54 候选 → 51 杀 + 3 白名单,基线首扫 42 杀 → 11
存活 + 1 崩溃 → 全灭。MIME 表 29 条已被既有测试钉死(零补刀)
—— 好的表驱动测试天然免疫 flip;真正缺的见证在:path join 双侧
(斜杠裁剪是条件式的,带斜杠/不带斜杠各有独立分叉)、ext 折叠
端点 Z、_read_span_hashing 零计数保留窗、Last-Modified 戳记
(epoch 是真日期 / 不可表示日期缺席而非空串 —— contains() 区分
缺失与空值,HeaderMap.get() 区分不了)。
白名单 4 条:seek(0,0) 定位当前位置是 no-op(258);left<0 时
left-=n 更负但 while left!=0 语义不变(267);i<=hi 的 i==hi 一拍
越界读崩溃 —— 任何保留字节输入立即死,断言面无法表达,归
killed-equivalent(303);index='' 时 join(dir,'') 即目录本身,
目录读取失败同样落 404(460,实测翻转下全套测试通过)。
教训:①flare 库类型(HeaderMap.contains)是区分'缺失 vs 空值'
的关键 API —— get() 返回 String 时两者不可分;②'裁剪有条件'
的函数(join/ext/trim)见证必须双侧钉:裁剪路径 + 不裁剪路径,
翻转在任何一侧都会走错;③目录作为文件的读取失败落 404 是
static 的兜底语义 —— 460 类 flip 先跑全套再定性。
## orm/migration 开面:回滚/历史/播种簇(241 轮)
migration#auto 24 候选 → 22 杀 + 2 白名单,基线首扫 15 杀 →
7 存活 + 1 INVALID-COMPILE → 全灭。脚本面(next_number/
autogenerate/migrate_dir/rollback_dir)已被既有测试钉死;缺的
见证全在 V2 API 面上:rollback_to(目标找到/后续回退/目标自留
三头钉)、get_latest_version(None→版本两态)、seed 空列表、
extra column 的 down 用 DB 原类型重建(INTEGER 而非 TEXT ——
既有测试恰好用 TEXT,翻转后结果相同,是假钉)。
白名单 2 条:pragma 双重守卫(len>0 and != "" 恒等,527);
comptime for 展开里 fname == id_col 翻转产生编译错误 ——
INVALID-COMPILE 类 killed-equivalent(519)。
工具侧:BENIGN_SURVIVORS remap 从 (SURVIVED, CRASHED) 扩到
(SURVIVED, CRASHED, INVALID-COMPILE) —— 崩溃与不可编译统一
走白名单重映射。另修一处 239 轮插入造成的白名单行并行(功能
正常但格式劣化)。
教训:①假钉形态:既有断言钉的字面量恰好等于翻转后的字面量
(TEXT vs TEXT)—— down 类型见证必须选与翻转目标不同的类型;
②PythonObject 的 None 判定走 Python.evaluate('lambda v: v is
None') + Python.int 桥,Mojo 侧无 is/bool 语义;③mut 参数
(seed 的 data)传局部 var 直接传值即可,(^) 反而报'必须可变'。
## graphql/parser 开面:词法/递归下降解析簇(242 轮)
parser#auto 105 候选 → 95 杀 + 10 白名单,基线首扫 73 杀 →
24 存活 + 2 崩溃 → 全灭。见证波覆盖:预算三态(validate 正性/
恰好达界接受/token 预算)、未终止字符串落 delimiter 检查、全部
7 种反斜杠转义逐字符钉死、负数 token 整体性、变量定义跳过的
两侧、列表/对象 VALUE 级相等(长度断言看不见逗号消费失败)、
游离指令恢复、无进展守卫必须推进、对象吞 } 偷选择。
白名单 10 条:i==n 多跑一拍类(104/175/190 —— 哨兵 -1 落入
跳过分支)、空列表拼接 no-op(384/431)、防御分支不可达(223,
实证)、\/ 转义 else 同字符(156)、@ 循环 append 泄漏挂死
(342, killed-equivalent)、未终止字符串段错误(140,
killed-equivalent)、越界哨兵提前一拍抛(12)、收口检查段错误
(124, killed-equivalent)。
工具重大修复:342 flip 的 while != "@" 循环每轮 append 一个
dict —— 无界内存增长触发系统 OOM killer,victim 随机选中
runner(三次扫描死于 69/105,r2 幸存纯属竞态)。给变异体二进制
加 RLIMIT_AS 4GiB(preexec_fn + resource.setrlimit)后,泄漏型
变异自己死于 MemoryError → KILLED,342 首次被杀,runner 全程
存活。另:runner 加 --from N 断点续扫;killpg 进程组击杀
(start_new_session)已在此前修复挂死变异。
教训:①'哨兵多跑一拍'类 flip(-1 落入跳过分支)是天然等价体
—— OOB 读返 -1 后所有分支不命中;②长度断言防不住消费失败 ——
列表/对象见证必须值级逐项断言;③挂死变异的两层防护 =
进程组击杀(防超时残留)+ 内存上限(防 OOM 殃及 runner),缺一
不可;④OOM 杀手的 victim 选择是竞态 —— 同一变异两次跑结果
可能不同,不要把单次幸存当修复。
## orm/pg/connection 开面:libpq FFI 守卫簇(243 轮)
connection#auto 37 候选 → 5 杀 + 32 白名单。pure 测试面只能
 import _bind/_quote_ident/_trim 三个纯函数,37 条守卫大多在
Connection/Statement/Transaction 方法体内。破局点:**坏连接
依然分配**——PQconnectdb 到拒绝端口返回非 0 的 BAD conn,空
cell 持 0,两者之间:connect 失败 08001(828)、_open_conn 关闭
守卫(439)、NULL-result 错误回退(296)、空 PQcmdTuples→0
(261,libpq 对 NULL res 返回空串,安全)全部纯测可达,4 条
转杀。裁剪循环 153/160 多读一拍越界崩溃(killed-equivalent)。
其余 30 条 whitelist 为 live 面:test_pg_live.mojo 覆盖(无服
务器时优雅跳过),pure 面构造不出非 0 conn 或 PG_DIAG 字段。
教训:①FFI 守卫面的纯测破局 = '坏连接依然分配'—— refused
conninfo 的 PGconn 指针非 0,配合 PQmakeEmptyPGresult/PQcmd-
Tuples(NULL) 可把错误构造路径拉进 pure 面;②libpq 对 NULL
参数的防御(PQcmdTuples/PQresultErrorField)让 NULL-result 见
证免于段错误;③live-only 守卫白名单要写明覆盖者(test_pg_live),
否则白名单变成无人认领的债。
## orm/pg/_ffi 开面:零句柄契约簇(244 轮)
_ffi#auto 32 候选 → 5 杀 + 27 白名单。见证把 libpq 包装层的
'0 is ignored' 契约逐条钉死:8 个 conn 方法 + 12 个 result 方法
的 0 句柄安全返回(PQstatus(0)=BAD、PQresultStatus(0)=FATAL、
PQfnumber(0)=-1、PQgetisnull(0)=True……)、空 COPY 载荷排队
no-op(_param_arrays 错位 nulls/oids 必抛、65535 线上限恰好
接受)。5 杀:_cstr 空串短路(184)、错误消息回退路径(624,与
connection 的 296 联动)、空 COPY 载荷(1028)、nulls 错位校验
(1303,翻转在空 oids 的 65535 见证上提前抛)、65535 边界
(1311,>= 多拒一档)。177/1295 段错误重映射(killed-equivalent)。
白名单最大一簇(22 条):libpq 自身对 NULL 句柄有防御 —— 实测
翻转后 fn(0) 不崩且返回与守卫一致的安全值,守卫与翻转收敛同
值,观察等价;3 条泄漏类(freemem 跳过)进程内不可观察。
教训:①包装层的 0 守卫与 libpq 的 NULL 防御双重兜底时,翻转
是等价体 —— 见证钉契约仍有价值(防 libpq 版本变化后防御消失);
②Mojo var 形参需要 ^ 转移,借用形参加 ^ 会触发零警告门禁 ——
按列号区分两类参数;③白名单插入脚本注释续行漏 # 会被 ast.parse
拦下(写入前解析救了文件)。
## graphql/types 开面:执行预算/订阅通道/SDL 簇(245 轮)
types#auto 56 候选 → 50 杀 + 6 白名单,基线首扫 34 杀 → 22 存
活 → 全灭。见证波:执行预算三边界(恰好达界接受/超界抛/
plan_call 次达帽)、_validate_input 边界五重(scalar root 恰在
node/depth 帽、4 键恰满剩余容量、4 列表项同界、字节帽恰好
落点)、_budget_free(0) no-op、订阅通道规则(命名多操作文档、
query 文档路由、单字段 ok)、内联片段双侧(不匹配整体丢弃/
匹配保留且过滤)、嵌套 child_type 驱动子类型 resolver、SDL
发射器(描述栅栏/非空标记/枚举块)。
白名单 6 条:byte_length/len >= 0 恒真等价 ×3(1523/1526/
1830,短路语义下条件与 orig 全输入同值)、空 sub 走 _filter_
value 早退拷贝(1670)、unsafe_free(NULL) 是 no-op(408,实证)、
pop 空栈段错误(444,killed-equivalent)。
两条顽固存活的破局:①1464 flip 把匹配型内联片段丢弃后,子
选择清空触发叶子透传 —— 原对象键原样出现在响应里,见证必须
断言'无多余字段'而非'有请求字段'(resolver 数据带 email 键,
断言其不在结果中);②1826 flip 给无描述类型发空栅栏 —— 见证
需要注册一个无描述类型,且栅栏 needle 恰为 6 引号(首版差一
个引号致假阴性)。
教训:①'过滤器翻转'的观察面在多余字段而非缺失字段 —— 被清
空的子选择走叶子透传,值反而更多;②字符串 needle 数错一个字
符,见证就静默失效 —— 首扫后残余存活要手动应用 flip 跑见证,
看 FAIL 消息是不是预期那条。
## orm/pg 纯函数三键开面:result/sqlstate/config(246 轮)
result 13 + sqlstate 11 + config 6 = 30 候选 → 19 杀 + 11 白名
单 + 1 崩溃重映射(259 one-past-end 越界直读,非法指令)。config
6/6 零见证全杀(既有测试已密);sqlstate 见证钉字节 0 的 token、
恰两字节的 class、恰超一个码点的 display 截断;result 见证钉
Row 的 one-past-end 列索引(259,flip 越界直读即崩)。
白名单 11:sqlstate 2 条等价(a==z 空切片收敛;end==0 不可达
分支);result 8 条 Result 级守卫 —— 纯面构造不出真实 PGresult
(_ffi 未包装 PQmakeEmptyPGresult),test_pg_live 覆盖。
教训:①'构造不可达'与'守卫不可达'要分开定性 —— Result 级边
界守卫逻辑上可测,但纯面没有 PGresult 工厂;包装 PQmakeEmpty-
PGresult 是为测试改被测源,会让下轮多出新候选,权衡后选 live
白名单;②_MOJO 字面量差一形即静默失效 —— ellipsis 标记是
U+2026 单字符,ASCII 三点 find 永假,崩溃栈直接指出是哪条
check 而非哪一行,证据链要读完。
## wire codec 大面与 http 粘合:text/http(247 轮)
text 85 候选 → 59 杀 + 26 白名单;http 6 候选 → 3 杀 + 3 白名
单。text 见证:hex 顶位 9/F 含端、八进制 \\377 恰 255、year 1
非 BC、数字串恰在串尾的 11 条边界(日期/时间/时间戳/时区 ——
flip 全部越界读崩溃);http 见证:sys 模块契约(未挂载状态报
错、默认调优 dict、订阅运行时单次构建缓存)。
白名单 26+3:while < → <= 越界读崩溃 20 条(内存安全网)、bool
解码 flip 行不编译 2 条(INVALID-COMPILE)、消息收敛 2 条(196
flip 与范围检查抛同一 out-of-range;isinf 分支内 v == 0 不可
达)、单点不可达 3 条(days == Int32.MIN 等)、handler 粘合 3 条
(kind 路由需 Request mock 设施,kind 契约由 types#auto 覆盖)。
教训:①isinf 分支内写 v == 0 见证 —— 断言面在分支外,写见证
前先证明单点可达,否则崩在原始代码上(这次原始测试直接崩核
暴露);②Python.evaluate 只编译表达式,import + 语句序列要用
lambda(s.__dict__.pop(k, None))形式;③handler 粘合面的 kind
契约已被 types#auto 覆盖,白名单引用上游见证而非留债。
## sqlite_ffi 开面与 rowvalue 重复入册撤销(248 轮)
sqlite_ffi 33 候选 → 31 杀 + 2 白名单。148/151(错误消息
保真:flip 把一切 SQLite 错误坍缩成占位符/空串)、248/251(列
名保真:flip 让列名坍缩空串)由见证转杀;180 是死码 —— starts-
with('sqlite:///')第一分支已把 :memory: URL 截走,第二分支不
可达;99 是 __deinit__ 析构面(close(NULL) no-op,析构顺序不
可观察)。
rowvalue 重复入册撤销:36 候选其实在 207 轮已全量定性(NUL
终止符等价 + 崩溃类),#auto 键与 207 轮 manual 键同源双计 ——
撤销本轮 #auto 键,见证波保留(test_boundary_edges 钉 one-
past-end 与解析器串尾边界,与 207 轮网重叠但加厚)。
教训:①入册前先 grep 工具里有没有同源键 —— mutate.py 的键既
可以挂在 manual 名下(207 轮 rowvalue)也可以挂在 #auto 名下,
auto_mutants 的候选池对同一文件恒同,双键就是双计;②'死码'
与'分支内单点不可达'不同:180 是前缀分支吞掉整个输入空间,
证明只需读分支顺序,不需要构造输入。
## security 哈希三件套与 i18n 开面(249 轮)
五键 55 候选 → 42 杀 + 6 良性白名 + 7 崩溃重映射,全灭。sha256/
sha512 各 1 条(padding 循环 flip 越界段错误),md5 8 杀 + 2 崩
溃 —— 算术展开型文件的候选极少,分支集中在 padding/轮函数。
i18n/core 见证:段首 ';q='(67)、小数含 '0'(87)、';' 开头段产
生空 tag(126)、首位精确命中与子 tag 命中(183/189)、全空格
trim 实证段错误(40);白名 6 条 NUL 终止收敛 + 空名/空串单点。
i18n/middleware 原绑 test_i18n_fallback.mojo 只测 core.resolve_
locale,12 条全存活 —— 改绑 test_i18n.mojo(含 mount 校验与请
求流)后 11 杀 + 1 崩溃全灭。95/103 经 sys 挂载契约、192/202
经 mount_i18n(Nova() 纯构造)钉死。
教训:①绑定选测试要按语义面,不按 auto_mutants 暴力最优 ——
middleware 的正确绑定是含 mount/请求流的 test_i18n.mojo;
②mount_i18n(mut app: Nova) 的 app 参数纯构造即可,校验逻辑
不需要真服务器;③fmt 后 borrowed ^ 转移警告会卡 full gates
(非弃用警告零容忍),入册见证要过 fmt 无警。
## a2a 家族开面与扫描残留事故(250 轮)
五键 28 候选 → types 15/15、http 3/3 零见证全杀(既有 a2a 测
试网已密);client 5 杀 + 1 白名(n==0 flip 放行后 resize(0)+
memcpy(0) 等价);ws/app 唯一候选在模块 docstring 的 echo 示例
里 —— 无观察面,白名;http3 三个候选无离线测试面(test_h3 需
外部 h3_server 起在 8443,BASELINE-FAIL)→ 撤键留待 harness。
**扫描残留事故**:pkill 打断 mutate.py 于 client line 50 突变
应用期,源码残留 `!=` 版 _object_has(第一个不匹配键即返回
True,单键对象恒 False),连环基线失败被误读为"真 bug"排查
近一小时 —— git diff HEAD 定位后 checkout 还原。mutate.py 的
try/finally 还原只保护正常退出;**任何强杀后必须 git status
查残留**。候选定性时若行为诡异,先 diff 工作区再怀疑代码。
## /tmp/inspect.py 污染事故与 MCP 回归修复(251 轮)
探面:devtools/panel、http/offload、trace/span、trace/pyops、
core/lifecycle、llm/provider/wire 全部零候选(无 if/while 面)。
**事故**:235 轮遗留的调试脚本 /tmp/inspect.py 撞了 stdlib 模块
名 —— Mojo 运行时初始化 CPython 时 spawn ``python3 -c`` 子进程
定位 stdlib,``python3 -c`` 把 CWD 前置 sys.path,而二进制位于
/tmp 时嵌入解释器的模块解析落在 /tmp/inspect.py 上:import
inspect 即执行调试脚本(打印 235 轮的 4 条候选报告 —— "报告
行之谜"),且模块无 signature 属性 → concurrent.futures 的
submit 链路(3.14 内部走 inspect)在 MCP _invoke_handler 处抛
AttributeError,异常臂遮蔽超时臂,test_mcp_tool_timeout 红。
连环误导:先当成真 bug 排查 handler/线程池,再当成环境敏感;
最终 strace -e write,execve 抓到 shim sitecustomize 的加载
链,打印 inspect.__file__ 定位到 /tmp/inspect.py。删除后
test_mcp 32/32 回绿(33/33 含新见证)。
py_capi 回补:直接契约见证钉死(含键 True/缺键 False/非 dict
False/无 stale error),line 47 flip '<= 0' 只影响空 dict ——
空 dict 的 contains 也必 False,PyErr_Clear 无错误时 no-op,
收敛同值,白名。
教训:①调试脚本绝不能以 stdlib 名字放进 CWD 或 /tmp ——
python3 -c 的 sys.path[0] 是 CWD,嵌入解释器还有更多路径来源;
②诡异行为先查 __file__/sys.path 再怀疑代码 —— 一次 print 定
位;③strace -e write 直接给 write 来源,比猜测快得多;④环境
变量(PYTHONPATH shim)会牵连子进程 —— 对照实验隔离变量。
## 收官探面:全库 uncovered 清零(252 轮)
全量盘点 src 下未开面文件(修正正则漏数字后):有测试配对的
小文件(http body/cookie/request/response/url/offload/encod-
ing/form、trace/span、llm/wire、version)全部零候选 —— 它们
是转发/别名/单语句文件,无 if/while 翻转面;main.mojo 的
workers_arg 候选是服务器启动参数,离线不可扫。
ws_server.mojo(11 候选)是唯一的真发现:独立 demo 入口,
echo/chat/counter 路由分支 —— grep 全仓无任何代码引用它的
handler(引用全是 nova.ws 库的 run_ws_server),test_ws 测的
是库函数。demo 行为没有离线测试面,整键白名留待 e2e。
至此 **src 下所有含分支的库代码都已有键覆盖**;剩余 uncovered
均为零分支文件或启动面。campaign 从'开面'转入'深挖'阶段:
handler harness 建设(消 http 粘合白名单)与既有键的复扫
refresh 是主要方向。
## handler harness 之债清偿:graphql/http 粘合白名转杀(253 轮)
graphql/http#auto 的三条粘合白名(158 空体 400 / 190 kind==ok
/ 206 kind==error)登记于 247 轮,理由是'无 handler harness'。
253 轮建设 harness 时发现:**TestClient 设施早已存在** ——
test_graphql_http.mojo 用 Nova() + register_routes + Test-
Client.post 走完整 handler 流:empty_body_400 杀 158,subs-
cription_sse 杀 190,subscription_validation 杀 206;sys 模块
契约(28/63/82)也由 unmounted_state 测试覆盖。
根因不是缺设施,是 247 轮把 #auto 键绑到了 test_graphql.mojo
(单元面,无 HTTP 流) —— **改绑测试文件即转杀,零新见证**。
白名区三条撤销,6/6 全杀。grep 全仓 harness 类白名已清零。
教训:白名定性时先 grep 是否已有别的测试文件覆盖同一路径 ——
'缺设施'可能是'绑错文件'。TestClient/Nova() 纯构造就是
handler harness 的全部要件。
## refresh 开面:骨架键的 auto 全集补扫(254 轮)
对比 MUTANTS 静态条目数与 auto_mutants 全候选发现:200-212 轮
的骨架键(每键手写 4 条精选)漏掉了 auto 引擎可达的大量条件
行 —— tasks/redis_client(auto 64 vs 4)、testing/transport
(42 vs 4)、agent/state_cell(35 vs 4)、routing/router(31 vs
4)、cli/doctor(28 vs 4)、core/datetime(24 vs 9)……
首轮补扫 agent/state_cell:35 候选 → 31 杀 + 3 白名(历史定性
保留),其中三条新见证:①索引 miss 时 tool_approved 的兜底扫描
仍 grant(pop 索引强制走扫描臂);②撤销 newest credit 后索引
repoint 到更早的同工具双胞胎(earliest-wins 语义);③gate 拆
键:decide 属 ApprovalGate 而非 cell,647 改绑 test_agent_
approval 后 1/1 杀 —— 又一次'绑错文件'而非缺见证。
教训:①approval_put 的工具索引保 earliest(known_tool 时不覆
盖),repoint 语义是'指回更早的 credit';②decide 在 Approval-
Gate 上,cfg_get 的 gate 检查与 cell 的扫描臂属于不同测试文件
—— 拆键比改绑整键更精确。
下一轮继续 refresh:cli/doctor 15 存活(serve 参数面)为主攻。
## doctor 收官 + auto 单比较限制的发现(255 轮补完)
第二轮见证(计数器从首字节计数/PATH 走查/port 1/无路由 WARN/
单 worker 不需 reuse_port)再转杀 3 条;port 双比较行的 auto
rep 只翻首个比较(<=→<),port=65535 是唯一区分点 —— 第三个
断言杀掉 634/652 双条。auto_mutants 的**单比较限制**:每行
只翻第一个出现的比较符(longest-first),双比较行的一半变异
空间永久缺席 —— 这是引擎已知边界,双比较行需 manual 键补。
7 白名:514/616(version/mojo_bin 恒非空,>= 恒真同臂)、
313/316/318(PATH 解析边界收敛)、322(目标在首段命中,末段
break 不可达,留 PATH 注入 harness)、772(需 raw offload
entry)。271 CRASHED(越界读)= killed-equivalent。
附带发现:_count_of 的 docstring 说 non-overlapping 但实现是
重叠计数(find 从 pos+1) —— 修 docstring 对齐实现,行为不变。
意外收获:port=1 边界断言设计失误(round-2 只测了 FREE_
PORT),port=65535 才是 auto rep 的区分点 —— **设计杀点前
先看引擎实际生成的 rep**,不要按对称假设。
**终态:doctor 28 发 = 20 杀 + 7 白名 + 1 崩溃等价,fast+full
gates 过(210s)。台账事故:磁盘满截毁 docs/mutation.md(只剩
20 行),从 7c182a0 恢复全文并重放两章 —— 写文件前应检查空间,
重要台账考虑原子写。
## router 补扫收官 + enroll 工具化(256 轮)
routing/router refresh:31 候选 = 19 杀 + 7 崩溃等价(while/越
界读)+ 5 白名。白名定性三条新知:①max_concurrent>=0 设的
gate(0) 是 disabled(ConcurrencyGate limit<=0 try_acquire 恒
成功)≡ 无 gate —— **设了等于没设**的语义由 docstring 钉死;
②506 的 seen 去重反转后被 _canonical_methods 的排序去重兜
底 —— 两车道 GET 重叠场景实测 Allow 不变,**下游规范化是
上游 bug 的天然减震**;③612/631/684:auto 单比较限制把防御
条件的无效分支翻转(node_idx>len 恒假/child_idx==0 不在
children)—— 与 doctor 313-318 同模式。
enroll 事故与工具化:首次 enroll 把条目写成扁平行(3 元组结
构错)导致 unpack 崩;ctx 多行时 rep 必须是**替换后的完整
ctx**(ctx.replace(orig, rep))而非裸 rep 行 —— 三条 INVAL-ID
-COMPILE 即此因;行号锚定替换时 desc 'line N flip' 会跨模
块重复匹配,误改了 parser 的 415 条目,git checkout 回滚后
以干净公式 enroll 一次到位。**enroll 公式:mut = ctx.replace(
orig_line, rep_line),ctx 用唯一性扩展,mut≠ctx 自验**。
下一轮继续 refresh:transport 42 / redis_client 64 补扫。
## transport 补扫:三轮见证 + 下游契约钉死(257 轮)
testing/transport 42 候选 = 27 杀 + 15 白名,零崩溃类(解析
函数全是纯分支,flip 不越界)。三轮见证逐层收紧:
r1 解析探针(hex 全字母位 0a/a/A/ff/zz;非 1.1 版本行 verbatim;
teapot 短语保空格;空头 \r\n\r\n 不 raise 只 status=0;raw 头
查大小写)→ 转杀 4;r2 补 hex 边界位(9/F/f9 —— auto 单比较
限制把 <=57 翻成 <57,'9' 与 'F' 是唯一区分点)与单字段状态
行 + clear_hooks 幂等(空队列 pop 不炸)→ 再转杀 5。
**契约发现的意外**:_header_value_in 只对 wire 侧 candidate 小
写化,caller 传的名字必须已小写 —— 半边不敏感是易踩坑,见
证钉死为契约(首版断言'caller 任意大小写'是错的,实测红后
改为钉真实行为)。docstring 小写开头也会被风格门禁拦
(clear_hooks 见证首版 c 开头)。
15 白名四类:①colon<=0 双重防御(name=='' 二次 skip);②CR/
CRLF 与 chunked 尾边界(下游消化空行/line_end==0 不可达/
pos+size==len 用尽的 raise 仅错误文本不同);③socket EOF 面
(n<=0 死循环需 wire-EOF 场景,现有 keep-alive case 不触发);
④等价组合(gate 无 CL:0 重复设置/timeout 0 组合/deadline 等
时差一轮 poll)。
基线 226 键 1884 发 = 1491 杀 + 284 良性 + 17 崩溃。
下一轮:redis_client 64 / datetime 24-9 补扫。
## redis_client 补扫:pub/sub 见证大丰收(258 轮)
tasks/redis_client 64 候选 = 48 杀 + 16 白名,零崩溃。测试
基础设施:扫描前需 6399 端口有 redis-server(run_tests 66 节
同款实例,mutate.py 只继承环境不起服务),见证结束 shutdown。
r2 见证 test_pubsub_and_command_kinds 一次转杀 15 条:
subscribe/publish/NUMSUB/unsubscribe 全链路 + hash/list/key
命令的 kind 守卫(661/674/685/742 之外的 kind!=1 raise 类)
+ read_subscription 的 message/timeout 分支。r3 补两条:
①SET EX 0 服务端拒绝(ttl_sec>=0 翻 >0 的唯一区分点是 0 ——
上限值即杀点定律再次应验,这次是**下限值**);②BRPOPLPUSH
跨列表(broker 主链路不走它,值存活性断言)。
**状态残留事故**:首轮复扫 BASELINE-FAIL —— 见证的 l1 键跨运
行累积,LPUSH 返回 len 2 ≠ 1。修法:见证开头 FLUSHALL(测试
实例专用 flushall 方法),双跑幂等验证。**有状态集成测试的见
证必须自带清理**。
16 白名:fd/poll 守卫(坏值臂需 fake socket)、RESP 上限与整
数溢出(恶意流不可达)、862/866 的 ack 分支不可达 —— **ack 由
_cmd 同步应答吃掉,read_subscription 永不见 subscribe/
unsubscribe kind**(RESP3 推送交错才有)。
基线 227 键 1948 发 = 1539 杀 + 300 良性 + 17 崩溃。
下一轮:datetime 24-9 补扫(refresh 队列收尾);或 auto 引擎
多比较翻转升级。
## datetime 补扫:refresh 计划收官(259 轮)
core/datetime#auto enroll(24 候选,主键 9 静态历法条目 +
localnow 4 骨架之外的 auto 全集):20 杀 + 3 白名 + 1 崩溃等
价 —— **零新见证**,现有 12 用例套件(历法校验/ISO 解析/
pad6 阶梯/civil 锚点)已把可达分支钉死。3 白名:①105/161 的
序列化 us 来自 clock_gettime,us==0 是 1e-6 概率事件不可确
定性注入(真时钟源不可 mock,同 doctor version 恒非空模
式);②253 的 frac_len==3 时 orig/flip 都取 3 位,边界值两
分支同值等价;③241 while<→<= 越界读 = killed-equivalent。
**refresh 计划收官**:state_cell 35/doctor 28/router 31/
transport 42/redis_client 64/datetime 24 全清,骨架键债
(200-212 轮手写 4 条 vs auto 全集)偿毕,基线 228 键 1972
发 = 1559 杀 + 303 良性 + 18 崩溃。
下一轮候选:①auto 引擎多比较翻转升级(扩大双比较行的变异
空间);②enroll 公式沉淀 tools/enroll.py;③全仓 docstring-
实现矛盾 lint(_count_of 类)。
## enroll.py 沉淀 + fsio 首战(260 轮)
**tools/enroll.py** 落地:enroll11.py 公式工具化 —— CLI 入口
(src test [--dry-run])、锚点自动发现(首个 #auto 键行)、原子
写(tmp+rename,255 轮磁盘满截毁教训)、磁盘空间探针(<512MB
拒写)、desc 唯一性自验(跨模块重复即刻报错,256 轮误改事故
的预防)、mut=ctx.replace 公式 + mut≠ctx 自验内置。dry-run
验证后真实 enroll fsio 一次成功零事故 —— 四轮临时脚本模式
终结。
**fsio 23 发 = 20 杀 + 3 白名**。150 死循环疑案:翻转 n<=0→
<0 后 split_nul 空文件理应死循环(独立 fread harness 实证
EOF 恒返回 0),但测试 PASS —— DEBUG 打印实证 n=0 后循环正
常退出:**循环体尾部的第二退出条件 'if n < chunk: break' 兜
底**,EOF 时 0<chunk 必触发 —— **双重退出条件的第二个是翻转
天然减震**,与 router 506 的 canonical 兜底同模式(现在有两
例:下游规范化类兜底)。51/85:size==0 flip 后 malloc(0) 在
glibc 返回唯一指针,fread 0 请求返回 0,观察等价。
基线 229 键 1995 发 = 1579 杀 + 306 良性 + 18 崩溃。
下一轮:①httpdate 35 / negotiation 68 / static 54 等大键
refresh(enroll.py 加速);②auto 引擎多比较翻转升级评估。
## httpdate 补扫:域受限枚举的白名规律(261 轮)
http/httpdate 35 发 = 28 杀 + 7 白名,**零新见证** —— 6 静态
条目之上的 12 用例套件已把三格式(RFC1123/850/asctime)解析
面钉死。7 白名两条新规律:
①**字母表边界与真实域不交**:月名/星期名首字母枚举(Jan..
Dec,Mon..Sun)无 z/Z,`c <= 122` 翻 `< 122` 的区分字符不存
在于输入域 —— **域受限枚举(月名/星期名/协议关键字)的字母
边界守卫是系统性白名源**,与防御边界、真时钟源并列第三类
结构性白名;
②**if/elif 互补对**:249 `if start >= 0` 翻 `> 0` 被杀(有
start==0 用例),252 `elif start < 0` 翻 `<= 0` 不可达 —— 互
补对的一半杀点全在另一半的不可达臂上;另 token 起点重赋值
幂等(start=0 重赋 0)。
enroll.py 第二战:一次成功零事故。基线 230 键 2030 发 =
1607 杀 + 313 良性 + 18 崩溃。
下一轮:static 54 / negotiation 68 / graphql/types 56 大键。
## static 补扫:最强套件零见证(262 轮)
http/static 54 发 = 51 杀 + 3 白名,**零新见证** —— 24+ 用例
套件(mime/404/403 路径穿越/索引/Range/etag/416/middleware
洋葱)把 54 个分支几乎全钉死,r1 即 94% 杀灭率,refresh 以
来最高。3 白名:①start==0 多 seek(0) 幂等(幂等操作类,与
httpdate token 起点同族);②left==0 由入口 count==0 早退保
证不可达(**前置早退使边界不可达** —— if/elif 互补对的又一
变体);③index=='' 手动实证:join 出目录自身 -> serve 目录
404 与 orig 相同。460 是本轮唯一疑似可杀的(构造器可传
index=''),实证后归白名 —— **可构造 ≠ 可区分,答案路径同
归于同值即等价**。
基线 230 键 2084 发 = 1658 杀 + 316 良性 + 18 崩溃。
下一轮:negotiation 68 / graphql/types 56。
## negotiation 补扫:幂等扩展与互斥不可达(263 轮)
http/negotiation 68 发 = 54 杀 + 14 白名,零崩溃。见证一条:
parse_accept_list(";q=0.5") —— 开头分号的 piece 无媒体类型,
orig 切空 continue,flip 原样 append —— reject 臂钉死。
14 白名五类新知:
①**互斥不可达**:qpos==0 需 params 以 q= 开头,但进分支要求
piece 以 ; 开头 —— 两条件互斥,90/92 边界双条不可达;
②**clamp 幂等**:130/575 等号边界 flip 后 clamp 到自身 ——
等式两侧同值;565 flip 是 <= 的**赋值幂等扩展,包含 orig 行
为**(窄化推断失误:`<` 翻 `<=` 是放宽不是收窄,行为完全
相同 —— 与 256 轮 port 的收窄翻转化方向相反);
③截断幂等(121,3 位截前 3 位=自身);④or 臂覆盖(578,
start>=size ⇒ start>end);⑤NUL 哨兵(602,全空格串 lo==hi
读终止符自然停)。
教训重申:定性前先看 rep 的翻转方向 —— `>=` 翻 `>` 是收窄
(可杀),`<` 翻 `<=` 是放宽(幂等扩展恒等价)。基线 230 键
2152 发 = 1712 杀 + 330 良性 + 18 崩溃。
下一轮:graphql/types 56 / orm/pg/text 85(最大)。
## graphql/types 补扫:恒真守卫规律(264 轮)
graphql/types 56 发 = 50 杀 + 6 白名维持,零新见证零崩溃
(59 用例套件已钉死 SDL/遍历/解析器面)。6 白名定性:
①恒真守卫(1523/1526):byte_length() >= 0 恒真但主条件
(startswith/endswith)控制退出 —— **恒真化白名**:守卫翻成恒
真时由主条件兜底,观察等价;
②空遍历幂等(1670/1830):sub/fields 空 flip 仍进分支,range(0)
无操作 —— 恒真化 + 空循环体幂等;
③域不可达(408):budget free 前必有 new,addr==0 域外;
④444 疑案:**245 轮登记的白名本轮实证 flip 实为 SIGILL**
(depths 空 pop 越界)—— 不是良性而是崩溃等价类(无测试钉
住但域内可达),维持登记不追杀。教训:**历史白名定性未经实
证的可能暗藏 CRASHED —— 白名注释要注明是否实证过**。
基线 230 键 2208 发 = 1762 杀 + 336 良性 + 18 崩溃。
下一轮:orm/pg/text 85(最大键)/graphql/parser 105。
## graphql/parser 补扫:预标白名审计(265 轮)
graphql/parser 105 发 = 95 杀 + 9 白名 + 1 崩溃等价,零新见
证 —— **105 发全执行全杀灭,refresh 以来最强战果**(59 用例
解析器套件)。关键发现:
**BENIGN-SURVIVED = 预标覆盖,不看真实退出码**(mutate.py
6663:CRASHED 也被覆盖)—— 124 误标审计:逻辑分析称合法查
询闭括号路径 flip 后必炸,手动实证 SIGILL ✓ —— 从白名移除
后重扫归 CRASHED。与 264 轮 444 同模式,预标白名暗藏崩溃
已两例。
**白名审计规程(新)**:历史预标条目抽查手动实证 —— 124 抽
中即中,其余 9 条(12/104/140/156/175/190/223/384/431)维持
登记待后续轮次抽查。
基线 230 键 2313 发 = 1857 杀 + 345 良性 + 20 崩溃。
下一轮:orm/pg/text 85 / 抽查剩余 9 条预标。
## orm/pg/text 补扫 + 白名语义澄清(266 轮)
orm/pg/text 85 发 = 59 杀 + 26 白名,零新见证(纯逻辑套件
钉死 wire-text 编解码面)。**白名语义澄清(重要)**:
483 的白名注释本就写明 killed-equivalent —— **BENIGN_SUR-
VIVORS 集合 = 不追杀集合,真等价与崩溃等价两类都是合法登
记**,预标覆盖是 by design 而非 bug。前两轮(264/265)的
"审计移除"(444/124)实际只是统计口径调整(良性 → 崩溃类),
行为无差;146 实证 INVALID-COMPILE、483 实证 SIGILL 与登记
一致 —— 不移除,维持原口径。抽查规程价值修正:抽查目的是
**确认登记注释与实证相符**(相符 ✓),不是找"错误白名"。
146 附带发现:!= 缺 StringSpan 转换 —— auto 引擎生成 flip 时
若原比较是 ==,翻转后可能编译不过(比较运算符重载不对称),
此类条目天然 INVALID-COMPILE。
事故:重扫中途 pkill 在源码恢复前,留下一发中间态翻转 ——
git diff 查收后还原。**pkill 扫描器后必须检查源码工作区**。
基线 231 键 2398 发 = 1916 杀 + 371 良性 + 20 崩溃。
## 四小键连扫:预标相符性抽查(267 轮)
graphql/http 6/6 + pg/config 6/6 **双零白名全杀**;md5 10 发
= 8 杀 + 2 白名维持;sqlstate 11 发 = 9 杀 + 2 白名维持。
33 发 29 杀,零新见证零事故。**预标相符性抽查 4/4 全符**:
md5 139/176(249 轮实证越界段错误,killed-equivalent)、
sqlstate 76(a==z 空切片与提前 return 收敛)、113(end==0 不
可达,find 返回域 >=code_start 或 -1)—— **注释与实证一致,
白名登记体系健康**,266 轮语义澄清得到正面验证。
剩余小键:py_capi/ws_app/sha256/sha512 各 1 发、a2a 9 发、
ws_server/i18n 23 发 —— 下一轮可清。
基线 234 键 2431 发 = 1945 杀 + 375 良性 + 20 崩溃。
## 剩余小键清空:预标相符性 8/8 全符(268 轮)
八键 36 发 = 19 杀 + 17 白名维持,零新见证零事故。a2a/http
3/3 全杀;i18n 12 发 11 杀(locale 协商面钉死);ws_server 整
键白名(demo 示例入口,无离线测试面)。**预标相符性抽查
8/8 全符** —— 267 轮 4/4 + 本轮 8/8,白名注释体系 12 连符,
登记质量稳定。
事故:扫描结果解析脚本 glob 取最后文件致六键输出错乱 ——
多键批量扫描用 desc/module 字段核对或精确文件名。
**所有已注册 #auto 键清零** —— 全仓 mutant 面只剩 269 轮起
的升级评估:①auto 引擎多比较翻转(双比较行另一半变异空
间);②字符串常量变异;③新模块 enroll 补面。
基线 242 键 2467 发 = 1964 杀 + 392 良性 + 20 崩溃。
## auto 引擎 all-ops 升级 + enroll --force(269 轮)
**引擎升级落地**:auto_mutants 从「每行翻第一个比较符」扩
到「每行翻转所有比较符」—— 逐位置最长匹配(<= 胜 <)。兼
容性:第一条保持 legacy desc(242 键白名依赖不变),后续比
较符追加 #cmpK@op 序号标签。全仓增量:legacy 2353 条不变 +
**436 条新 cmp 变异空间(+18.5%)**。
**enroll.py --force**:re-enroll 场景刚需(引擎升级后需刷新
已注册键的快照)—— 定位已有键块整块替换,保留锚点插入路径。
**httpdate 首战 52 发 = 40 杀 + 12 白名**:17 新 cmp = 10 杀
+ 7 白名 —— 6 条字母表边界(与 legacy 同源,261 轮规律③)
+ 1 条 year==1 域外边界。**新变异面全部命中既有规律体系**,
规律可复用性得到验证。
事故:r3/r4 只扫 35 条 —— **MUTANTS 是注册快照,引擎升级后
必须 re-enroll 才能扫新条目**。
基线 242 键 2519 发 = 2004 杀 + 404 良性 + 20 崩溃。
下一轮:其余键 re-enroll 清理新 cmp 面(228 行双比较,~436
条,可分批);或字符串常量变异评估。
## all-ops 第二批:pg/text + i18n/core(270 轮)
orm/pg/text 114 发 = 80 杀 + 22 白名 + 4 CRASHED + 2 INVALID-
COMPILE:483 族 `i >= n` 翻 `> n` 的越界读**正式入账崩溃类**
(266 轮实证的同族 #cmp2);146/148 #cmp2 的 != 缺 StringSpan
转换(INVALID-COMPILE,与 266 轮发现一致)。i18n/core 42 发
= 27 杀 + 14 白名 + 1 CRASHED。
**排查弯路与教训**:76 #cmp2@>(q 解析 b>57 翻 >=57)初判
"'9' 提前 break 应可杀",harness 实证 flip 后 q=0.9 仍解析
900 —— 细读函数才发现 **76 行是 q 整数位循环**,'9' 只出现
在小数位(87 行);q<=1 域内整数位 ∈ {0,1},'9' 域外 —— 
**域受限白名,harness 的不变输出本身就是域事实的证据**。
另有 desc 截断误读教训:输出截到 100 字符会把 #cmp2 标签
切掉,把 #cmp2 条误认成 legacy 条(235 "SURVIVED" 实为
#cmp2@<,legacy 同行 KILLED)—— **多标签时代必须完整读 desc**。
白名新增 7 条(域受限 q / 乘零幂等 / NUL 哨兵 / days==MAX
域外)。剩余 all-ops 面:~150 条,下轮继续。
基线 242 键 2661 发 = 2101 杀 + 427 良性 + 29 崩溃。
## all-ops 第三批:parser + static + 磁盘满事故(271 轮)
graphql/parser 118 发 = 108 杀 + 9 白名 + 1 CRASHED:124 崩溃
等价正式入账;89 #cmp2(max_tokens<=0 翻 <0)由 max_tokens=0
见证转杀 —— **all-ops 的 #cmp 条目首例真杀**,多比较行的第
二比较符带真载荷。12/223 #cmp2 域不可达同源白名。
http/static 66 发 = 59 杀 + 7 白名:174(dot<=0)/182(c>65)
由 .hidden/x.A 见证转杀;152/156/447 空串负偏移读收敛白名;
300 clamp 幂等;341 框架 CL 兜底收敛。
**磁盘满事故链**:根分区 100% 满 → 扫描器 src 写回**截毁
static.mojo(-183 行)**(255 轮教训重演,git checkout 恢复)
→ 清 /tmp 残留 + rattler 缓存释放 34G → 重扫通过。**扫描
器磁盘探针缺失**:enroll.py 有 <512MB 拒写,mutate.py 的
write_text 没有 —— 待补(防再截毁源码)。
基线 242 键 2845 发 = 2274 杀 + 441 良性 + 31 崩溃。
下一轮:补 mutate.py 磁盘探针;transport/redis_client 等键
re-enroll;或字符串常量变异评估。
## all-ops 第四批:transport + redis_client + 键冲突修复(272 轮)
**mutate.py 补磁盘探针**:扫描循环写源码前 _disk_ok(<512MB
拒写)—— 271 轮 static 截毁事故的根治。
**键冲突修复(重要)**:transport 与 redis_client 各有两块同名
#auto 键(dict 后块覆盖前块)—— 其中一块绑定**不存在的测试
文件**(test_transport.mojo/test_redis_client.mojo,死块)——
删死块 + 存活块改回主键名 + force re-enroll。**enroll.py 不
校验测试文件存在性,历史双块如何产生待考**;教训:enroll 前
ls tests/ 确认文件真实存在。
transport 54 发 = 39 杀 + 15 白名:430 PUT/PATCH 无 body CL:0
见证、693 等长 needle、959 **and 链单项翻转被其余项压制** ——
暴露需混合符号见证(-1,0,-1 各向)—— 三项 and 的单项翻转只在
其余项为真时可观察,这是 and/or 链变异的通用结构律。
redis_client 76 发 = 56 杀 + 20 白名:143 fd==1024 域外、448 空
串读收敛、862/866 死代码同源。redis 6399 需常驻(基线失败先
redis-cli ping)。
事故:扫描器写回把 CRLF 源文件规范化成 LF(redis_client.mojo
整文件 diff)—— git checkout 还原;**扫描器 write_text 不保行尾**
待修。
基线 242 键 2975 发 = 2385 杀 + 463 良性 + 31 崩溃。
残余 all-ops 面 ~100 条(openapi/cli/orm-pg-result/state_cell/
router 等),下轮继续。
## all-ops 第五批:行尾修复 + router/state_cell + openapi 登记(273 轮)
**write_text 保行尾修复**:扫描循环读回 CRLF 源时规范化成 LF
再写回曾把 redis_client.mojo 整文件改写 —— 现在 _write_
preserving_newlines 检测原行尾并按原样写回(272 轮事故根治)。
router 36 发 = 22 杀 + 7 CRASHED + 6 白名:123 #cmp3(> 翻 >=)
手动 flip 实证 —— "{}" 参数化(param_name="")后 trie 按 segment
键组织,空名参数与字面段观察收敛 —— **真等价白名(实证过)**;
612/631/684 防御守卫域不可达。238/377/625/679/699-703 七条
越界族 CRASHED 入账。
state_cell 41 发 = 37 杀 + 4 白名:205 #cmp3('9' 收窄)由 pi=999
见证转杀;647(decide 极性)由 test_gate_decide_polarity 转杀 ——
**覆盖缺口**:decide 用例原在 test_agent_approval.mojo 而键绑定
test_agent_state_cell.mojo —— 跨测试覆盖盲区,见证入绑定套件。
openapi/gen re-enroll(83 条含 7 cmp)登记待扫。
**fmt 门禁教训**:docstring 首字母必须大写 —— 小写 'r' 触发
non-deprecation warning 挡 full gates。
基线 242 键 3092 发 = 2450 杀 + 488 良性 + 38 崩溃。
## all-ops 第六批:enroll 行号化 + 备份 pid 隔离 + 并发事故(274 轮)
**enroll.py 行号条目化**:#auto 键不再构造唯一 pattern 上下文,
直接 (行号, 翻转行, desc) 走扫描器 int 分支 —— result.mojo 的
"no unique context for line 235"(if i < 0: 多处重复)根治。
**备份 pid 隔离**:backup 全局固定路径 /tmp/nova_mutate_backup
被并发扫描器交叉覆盖 —— restore 把 graphql/types 内容写进
negotiation.mojo/openapi.gen.mojo(2748 行串写)—— 改为
backup_{src.name}_{pid},checkout 还原三文件。**教训重申:
同一时刻只跑一个扫描器**;negotiation r1 判定在恢复前完成,
结果可信。
openapi/gen 83 发 = 68 杀 + 11 白名 + 1 CRASHED:257(_ref_
targets)/700(_extract_path_params)翻转循环反转由**精确内容
见证**(refs[0]=="Pet"/params==[id,pid])转杀 —— 循环语义反转
类 mutant 的杀点是**输出内容断言**而非数量;815/835 空串读
收敛/首字符跳过域外白名。
negotiation 78 发 = 60 杀 + 13 白名 + 5 SURVIVED:157#cmp3 同 q
幂等收敛白名;157#cmp1(rank tie 顺序)/177("*/*" 用例缺)/236
(available 同 q tie)/578(start==size 恰界)可杀候选待见证。
14 键批量 re-enroll(+50 条)完成;fmt 教训:List 用 len() 而非
byte_length()(后者是字节总长,报 48 谜题根源)。
基线 242 键 3223 发 = 2539 杀 + 509 良性 + 39 崩溃。
## all-ops 第七批:negotiation 见证收官 + graphql/types(275 轮)
negotiation 4 见证(rank tie 前高 q/"*/*" 通配/encoding tie 先者/
start==size 416)转杀 157#cmp1/236 —— 剩余 177/578 定性为白名:
177 p_type=="*" 被 "*/*" 开头短路(不可达);578 第二臂被第一臂
**蕴含**(start==size ⇒ start>end,or 链镜像律:或链单项翻转若其
蕴含域则无害)。157#cmp3 同 q 幂等收敛同轮确认。
**排查弯路**:见证写入三次失败/逐字符断行(271 轮 static 同模式)
—— git checkout + 一次性 block 重写根治;witness 需补 _media_rank
import。并发教训延续:本轮单链串行,无互踩。
graphql/types 61 发 = 55 杀 + 6 白名(全清)。
基线 242 键 3284 发 = 2594 杀 + 515 良性 + 39 崩溃。
残余:pg 组(112)+ doctor/sqlite_ffi/datetime/migration/a2a/
i18n-middleware(~180)约 300 发待扫;字符串常量变异评估。
## all-ops 第八批:pg 组收官 + 死用例激活(276 轮)
pg 组五键 112 发收官:_ffi(35)/connection(39)/config(7 全杀)/
result(19)/sqlstate(12)。定性 8 白名:_ffi 1111 libpq 契约互斥
(n>0 ⇒ addr≠0);connection 580/582 except 吞差观察收敛(扫描器
实证);result 5 守卫 Result 类 FFI 依赖 —— **纯逻辑套件不可达**
(构造需 PQresult 指针,live 套件覆盖)。
**死用例发现**:case_display_sql_cap_and_multibyte 定义了但
main 从未调用 —— sqlstate 307(_display_sql 折叠)无覆盖,激活
后转杀。**教训:枚举死用例(case 定义 vs main 调用差集)是测试
套件体检项**。
排查弯路:Row.column_name 与 Result.column_name 同名(206/923)
—— 见证先写错对象撤回;Result 守卫 5 条逐一核对类归属。
基线 242 键 3357 发 = 2643 杀 + 523 良性 + 41 崩溃。
残余:doctor 35 + sqlite_ffi 36 + datetime 29 + migration 27 +
a2a types 17/client 7 + i18n/middleware 13 ≈ 164 发待扫。
## all-ops 第九批:残余七键收官 —— all-ops 面清零(277 轮)
七键 164 发:doctor 35/sqlite_ffi 36/datetime 29/migration 27/
a2a types 17/client 7/i18n middleware 13。四键全清(sqlite_ffi/
datetime/a2a 两键/middleware)。3 SURVIVED 定性:doctor 751 补
workers=1 见证转杀(and 链 workers>=1 单 worker 不 warn);
doctor 532 环境域受限(minor==14 恰窗上界,行为差仅 minor>14);
migration 527 **同源重合白名**——第二项被第一项蕴含(len>0 ⇒
非空)且 pragma 类型与 comptime 默认同源(测试域内表由模型生
成)——flip 落回默认观察重合。
**all-ops 面清零里程碑**:269 轮引擎升级释放的 436 条 cmp 面
历经 269-277 轮全部清理完毕。
基线 242 键 3521 发 = 2786 杀 + 541 良性 + 44 崩溃。
**下一轮**:字符串常量变异评估;all-ops 二轮稳定抽检。
## 字符串常量变异:引擎 #str 层上线 + 试点(278 轮)
mutate.py 新增 _string_mutants + --auto-str:条件行(if/elif/
while 含比较)内字符串字面量首字符替换("bearer"→"Xearer")
—— 操作符层的值轴镜像,一次一可观察。过滤:字面量含括号跳过
("{"  "}" 单字符字面量行的跨引号误匹配)、每行最多 2 个、
长 ≥2、无反斜杠。
试点三键:openapi 7 发 = 6 杀 + 1 白名全清;router/ws 条件行
无 ≥2 字符字面量 0 发。
定性:484 'bearer' 补显式 jwtAuth scheme 见证转杀 —— **弯路**:
首个断言 '"scheme":"bearer","bearerFormat":"JWT"' 被默认
bearerAuth(452 无条件输出)永远满足,见证无效 —— 改 jwtAuth
名字前缀唯一定位;932 'String' 白名 —— _json_type_of 尾部
fallthrough 恰为 string,flip 改路径不改结果(观察收敛)。
930 'Bool' 见证(boolean ≠ fallthrough string)直接杀。
**试点结论**:#str 机制可用、杀率 6/7,但条件行字面量覆盖薄
(router/ws 0 发)—— 279 轮评估解除条件行限制扫赋值/调用行,
量级预估后分批推进。
基线 242 键 3521 发 + str 试点 7 发 = 2792 杀 + 542 良性 + 44 崩。
## 字符串常量变异第二批:all 模式解锁 + 双键全清(279 轮)
_string_mutants 加 mode="all" + --auto-str-all:解除条件行
限制,扫赋值/比较/find/startswith 行,每行 1 个,字面量长 ≥4。
全仓原始估计 7.5k 发(~250 扫描时)—— all 模式过滤后单键量级:
graphql/types 115 / doctor 17 / a2a/types 24。
试点两键全清:a2a/types 17 发全杀;doctor 27 发 = 26 杀 +
1 CRASHED + 8 白名(白名机制对 auto-str desc 自动匹配)。
**杀率极强**(字符串语义直杀,几乎无 SURVIVED)—— all 模式
确认为主力推进层。
**分批计划**:graphql/types 115 发(下轮)+ llm/types/http_
approval/oauth(各 ~100 发)等语义重键逐键推进,~1500 发全仓
预估 50 扫描时。
基线 242 键 3521 发 + str 51 发 = 2835 杀 + 542 良性 + 45 崩。
## 字符串常量变异第三批:graphql 全清 + JSON 字段名大潮(280 轮)
str-all 四键 180 发:graphql/types 55 全清(6 白名匹配);
llm/types 77 = 26 杀 + 51 SURVIVED;llm/structured 21 = 13 杀 +
7 SURVIVED + 1 INVALID;http_approval 27 = 13 杀 + 13 SURVIVED
+ 1 INVALID。
**JSON 字段名族大潮(71 SURVIVED)**:LLM/approval 解析器的
字段名硬编码(choices/message/content/error/task_id),测试 mock
JSON 同字段名但断言宽松 —— flip 后解析失败静默降级,断言不拦。
**这不是白名是测试盲区** —— 见证方向:对解析函数增补失败路径
断言(喂错字段 JSON 断言错误/空),专项 281+ 轮,逐条 71 不现实。
**弯路两起**:①--auto-str-all 只查 args.auto_str,argparse dest
漏 --auto-str-all —— 三键跑了 curated 规则(4 发假象),修 elif
条件;②键名无 #auto 后缀的 curated 键直接 --module 路径即可,
MUTANTS.get 提供测试绑定。
graphql/types 55 发 30 分钟跑完(每发 ~30s,远快于预估)。
基线 242 键 3521 发 + str 231 发 = 2942 杀 + 548 良性 + 45 崩。
## 字符串常量变异第四批:http_approval 见证 + 五键数据(281 轮)
http_approval error 键断言(404/409 响应体含 error 名)+4 杀
(17/27)—— 一个断言杀多条同族。
五键 str-all 数据:graphql 55 全清/http_approval 27 = 17 杀 +
9 SURV(503 未配置场景 + persist 分支域)/oauth 69 = 41 杀 +
23 SURV/static 52 = 16 杀 + 33 SURV(mime 表 96-140 行 24 条
**表驱动见证一网打尽**——遍历扩展断言 content_type)/migration
37 = 19 杀 + 17 SURV(SQL 文本/日志消息/name 字段)。
**str SURVIVED 总量 153 条** —— JSON 字段名族(llm/approval/
oauth)+ MIME 表(static)+ SQL 文本(migration)——逐条不现实,
**专项路线**:①static MIME 表驱动(最先,1 函数杀 24);②llm
解析失败路径断言;③503/persist 域受限评估白名;④错误消息文
本断言(migration/oauth)。
基线 242 键 3521 发 + str 411 发 = 3055 杀 + 548 良性 + 45 崩。
## 字符串常量变异第五批:MIME 表驱动全胜 + llm 双键布局(282 轮)
**static MIME 表驱动见证:22 断言一网打尽 +24 杀(40/52)** ——
剩 9 条 = HEAD 分支(341/469/485)+ 状态文本(Forbidden/Not
Found/Partial Content/Not Modified/Range Not Satisfiable)。
**llm/types 双键布局**:主键绑 anthropic(anthropic 族)+ 新增
#str2 键绑 provider(OpenAI 族)—— 73/77 r2 与 19/77 #str2
证明**单测试绑定无法覆盖双侧解析**。SURVIVED 集中于
**from_openai_json(402-477):无任何纯逻辑测试**(from_openai/
chunk 有 provider 测试但 from_openai_json 缺席)—— 283 轮补
JSON mock 测试可杀 ~20 条。
弯路:双键插入漏闭合括号(键值对开 [ 未闭)→ 补 ]), 修复;
改绑主键试验(26 杀→21 杀)证明不如双键。
str SURVIVED 剩 ~140 条:llm from_openai_json(~20)/static 9/
oauth 23/migration 17/http_approval 9/llm 其余(anthropic SSE
与 stop_reason 族)。
基线 242 键 3521 发 + str 462 发 = 3096 杀 + 548 良性 + 45 崩。
## 字符串常量变异第六批:from_openai_json 见证 + #str2 +17(283 轮)
test_llm_provider 补 test_openai_json_parse:完整 JSON mock
(content/model/finish/usage 断言 + reasoning fallback + tool_
calls 序列化)—— #str2 从 19/77 → 36/77 **+17 杀**。剩 39 条:
anthropic 侧(主键域)+ anthropic SSE + from_openai_sse 族。
**full gates 环境 OOM 竞态 4 连败**:zero-warning 门 "Terminated"
—— mojo 并发编译被 SIGTERM,手动逐段编译全过(entry/precompile/
probe)、provider 测试 24/24 过 —— 疑 ATService 全盘索引器吃内
存挤爆 8 路 mojo 并发;GATE_JOBS=4/清 modular 缓存无效;本轮以
手动逐段验证替代,fast gates 过,明日复跑 full。
str SURVIVED 剩 ~121 条:llm 双键互补后剩 anthropic SSE 与
from_openai_sse 族(~39)/static 9/oauth 23/migration 17/
http_approval 9/llm anthropic 主键域待扫。
基线 242 键 3521 发 + str 462 发 = 3131 杀 + 548 良性 + 45 崩。
## 字符串常量变异第七批:full gates 恢复 + llm 双键交集分析(284 轮)
**full gates 过(262s)** —— 283 轮 OOM 竞态确系 ATService 索引
器挤爆,环境恢复后一次过。
**llm/types 主键重扫 r3 = r1(26/77 完全一致)** —— 收回污染怀
疑,数据稳定。**双键交集分析**:主键(anthropic)SURV 51 与
#str2(provider)SURV 39 并集杀后,**真 SURVIVED ≈ 20 条**:
①637/427 = **docstring 内文本/代码示例** —— 白名候选;
②138 'json'(Message tool_calls 往返 import_module)+ 376
'stop'(from_anthropic 无 stop_reason 默认)—— 可杀,下轮见证;
③707-753 OpenAI SSE 族 16 条 —— from_openai_sse 无测试,
下轮补(同 from_openai_json 模式)。
**教训:双绑定键的账要按交集算** —— 单键 SURVIVED 是视角不是
结论,并集杀 = 任一键杀即杀。
基线 242 键 3521 发 + str 539 发 = 3173 杀 + 548 良性 + 45 崩。
## 字符串常量变异第八批:OpenAI SSE 见证 + append 丢失事故(285 轮)
test_llm_provider 补 test_openai_sse_frames(内容帧/终帧 stop/
tool_calls 片段/reasoning fallback/[DONE]/空帧 None)—— #str2
48/77。test_message_to_dict 补 tool_calls 往返(138 域)、
test_from_anthropic_stop_reasons 补默认 stop(376 域)。
**append 丢失事故**:285 轮脚本把 openai_json_parse 的 append
**替换**成 sse_frames(应插入)—— dispatch 在但用例不跑,#str2
从 36 杀倒退 30 —— **测试计数变化(24→24)是静默丢失信号**;
恢复 append 后 25/25,r4 48 杀(比 r2 再 +12:SSE 见证 15 条中
717-753 全转杀)。**教训:改 main 注册用插入不用替换,验证
测试数逐个点名 PASS 输出**。
**扫描器 376 不一致待查**:手工 flip 376(默认 stop)→ FAIL
(default stop: Xtop),扫描器 r6 报 SURVIVED —— 单发执行/构建
缓存路径待 286 轮专查;138(json 往返)同族。
主键 r6 = 27/77;**双键账**:并集杀后真 SURVIVED = anthropic
主键域(32-39/313-327/378/386/427 docstring/637 docstring)+
707 [DONE](防御收敛白名候选)+ 扫描器不一致 2 条 ≈ 25 条。
基线 242 键 3521 发 + str 593 发 = 3226 杀 + 548 良性 + 45 崩。
## 字符串常量变异第九批:扫描器产物检查修复 + llm 清零 + static reason(286 轮)
**扫描器 376 之谜破解**:单发复跑(--from 26)= KILLED —— r6 根
因 **build 静默失败跑旧 bin**(sa4j 崩溃残骸同根因)。修复:
build_and_run 加 `or not exe.exists()` —— 静默失败报
INVALID-COMPILE 而非误判 SURVIVED。
**llm/types 清零**:主键 r6 27 杀 + #str2 r4 48 杀,并集后真
SURVIVED = {427, 637 docstring, 707 [DONE] 防御收敛} —— 全部
白名登记(共 3 条)。77 发 ×2 键 = 154 发账。
**static r3 = 45/52**:reason 见证(_test_status_reason_pins:
403 Forbidden/404 Not Found×2/206/416/304)+5 杀。剩 4 条:
474(目录 404 分支待断言)+ 341/469/485 HEAD(469 手工实证
**真 SURVIVED** —— 目录 GET body 无断言,见证待补)。
**教训:异常一致(手工 vs 扫描器)先查工具自身状态(产物/缓存/
残骸)再查代码;静默失败比崩溃危险**。
基线 242 键 3521 发 + str 670 发 = 3276 杀 + 551 良性 + 45 崩。
## 字符串常量变异第十批:static 清零 + HEAD 防线定性(287 轮)
**static 面清零:r4 = 46 杀 + 3 白名 + 3 误匹配** —— 474 目录
404 断言(/static/empty-dir/ 触发目录分支)+5 杀;341/469/485
HEAD 三条定性为**防线冗余白名**:want_body=False 已保证 body
空(341 死防御);flip 469/485 后 want_body=True 读出 body 但仍
由 341 兜底 drop —— **want_body 是读盘性能优化,行为收敛**。
手工探针实证(sf.serve HEAD body len 0 不变)。3 INVALID = 扫
描器跨引号误匹配(` or ext == `→语法破坏,非代码问题)。
**探针手法**:flip + 小 main 直接调 sf.serve 打印 body len ——
3 次实证定位 341/469/485 收敛本质,避免误杀真 SURVIVED。
**llm/types 双键账定稿**:并集杀后真 SURV = {427, 637 docstring,
707 [DONE]} 全白名 —— llm/types 清零。
str SURVIVED 剩:oauth 23/migration 17/http_approval 9。
基线 242 键 3521 发 + str 696 发 = 3322 杀 + 554 良性 + 45 崩。
## 字符串常量变异第十一批:approval 清零 + oauth exchange 见证(288 轮)
**http_approval 面清零:r6 = 21 杀 + 5 白名 + 1 误匹配** —— 本
轮见证:①503 error 体断言(r0/r0a/r0b/r0c 四端点循环)杀 5 条
中 2;②reject 503/404 body 断言杀 2;③persist 分支 4 条 + 502
场景 1 条白名(persist_conn None 域 + 无失败 mock)。
**oauth +6 杀(47/67)**:oauth_exchange_code 用 Python.evaluate
exec patch urlopen(fake 返回 tok-123 + globals 捕获 _cb body)
—— 杀 urllib 模块名×2/utf-8×2/json/access_token。**弯路**:
Python.evaluate 只接受表达式(赋值语句炸)→ exec 包装 → 三层
转义(Mojo \n 需双写)→ 捕获读 globals 直读 _cb 非模块属性。
剩 15 条(注册名/authorize 参数/error 键/ttl/redirect/597
错误前缀)+ 170/21 已白名(2)。
**教训:evaluate=表达式,语句用 exec();转义链一次写对**。
基线 242 键 3521 发 + str 765 发 = 3391 杀 + 563 良性 + 45 崩。
## 字符串常量变异第十二批:oauth 面清零(289 轮)
**mcp_oauth 面清零:r6 = 62/67(2 白名 + 5 误匹配,0 SURV)** ——
从 47→62 杀(+15):①exchange mock urlopen(288 轮遗留 +6);
②注册 client_name store 回读断言(335/337);③unknown client/
未注册 redirect_uri error 体断言(398/408);④redirect 流
Location 断言 code=/state(469);⑤plain PKCE 全流程(376/520/
523);⑥code_ttl=0 过期 400(458);⑦token_ttl=90 → expires_in=90
(543);⑧authorizer 异常/空返回 403 body 断言(423/425);⑨
Authorization 头经 authorizer 绑定 subject(417);⑩unsupported
grant_type body 断言(490);⑪597 错误路径(_fail_mode 开关)。
**关键手法**:JSON 错误体断言用 startswith(find 会穿透串首
flip);exchange 的 fake 加 _fail_mode 全局开关复用同一 exec;
authorizer lambda 返回空串测 subject=="" 分支。
**弯路**:①authorize 参数校验在 client 检查前——错误用例必须
带全 client_id/redirect_uri/code_challenge;②JSON 拼接数组内
误塞键;③Mojo 无 starts_with(是 startswith);④断言串长度要
匹配 body(带 error_description 时截短)。
test_mcp_oauth 26 用例。基线 242 键 3521 发 + str 765 发 =
3406 杀 + 563 良性 + 45 崩。
## 字符串常量变异第十三批:migration 清零(290 轮)
**orm/migration 面清零:r3 = 35/37(1 白名 + 1 误匹配,0 SURV)**
—— 从 19→35 杀(+16):①FLOAT/DECIMAL 默认值断言(837/840);
②no_table/no_changes 的 DDL 注释 startswith(545/549);③
_col_info_name/_col_info_is_pk 直测(79/84);④autogenerate
往返(version 前缀/up ADD COLUMN/down DROP COLUMN/extra 列
只 DROP 不 ADD)(615/633/636);⑤6 条错误消息断言(apply/
rollback/rollback_to/seed/migrate_dir/rollback_dir 失败路径,
179/200/401/490/726/786);⑥autogenerate_to_dir 写盘(681)。
test_migration_v2 22→24 用例(main 计数 print 同步 22/22)。
**523 白名**:generate_create_table 的 col_type NOT NULL flip
后由 notnull 变量(另一行)兜底拼接——双重防线收敛(手工探针
实证 flip 后 22/22 仍过)。
**弯路**:①rollback_to 不回滚 target 自身——失败用例须两层
(target 之后);②down 是语句列表,断言前须 join;③main 的
PASSED 计数是硬编码 print。
基线 242 键 3521 发 + str 803 发 = 3441 杀 + 564 良性 + 45 崩。
## 字符串常量变异第十四批:整体重扫盘点,五面全绿(291 轮)
**5 面重扫确认全绿(0 SURVIVED + 0 INVALID)**:approval 21/21
+6 白名、static 46/46 +6 白名、oauth 62/62 +7 白名、migration
35/35 +2 白名、llm 全条目白名 0 发。白名逻辑收编
INVALID-COMPILE(mutate.py:7585)——10 条稳定误匹配转 BENIGN:
①Py_* C API 名 flip 必崩 4 条(oauth 53/58/66/71)+ ②跨引号
条件段产物 6 条(approval 91/static 91/103/356/oauth 384/
migration 797)。多轮扫描稳定复现,非代码行为变异。
**白名收编后活跃发数 734**(历史累计 803,69 条白名不再运行)。
**str 面清零总账**:openapi/llm/types/graphql/approval/oauth/
migration/static 八面 SURVIVED 归零,残余全部定性白名。
fast + full gates 过。
## 字符串常量变异第十五批:security 三面清零(292 轮)
**security 组探测 + 见证一轮清零**:redact/headers/csrf 各 1 发
——headers 原生绿;csrf 110 见证(Nova + CsrfMiddleware.install +
tokenless POST → 403 body 断言 'CSRF token missing or
invalid');redact 180 见证(171 行 find("…+1 more") 穿透串首
flip → 收紧为 find("; …+1 more"))。终扫 1/1 + 1/1 全杀。
**弯路**:①Response/NovaRequest 路径是 nova.http 与
nova.core.request(非 nova.http.type);②add_middleware
(install()^) 的 ^ 转移触发 full gates 警告门——owned 值转移
无效果,须去掉 ^(13 行模块示例同款写法也有此问题,测试侧先修)。
基线 242 键 3521 发 + str 806 发 = 3443 杀 + 574 良性 + 45 崩。
## 字符串常量变异第十六批:session/store 清零 + schema 白名(293 轮)
**六模块域探测**(session/middleware、session/store、cache/store、
validation/field、validation/schema、serialization/body):
cache/field/body 0 发(无字符串);middleware 7 发 4 SURV;
store 9 发 4 SURV;schema 5 发 3 SURV。
**session/store 清零 r3 = 9/9**:①_to_int 消息断言(68/74:
except 里 startswith("session: ") + 找 "' is not a number");
②397 struct API set→get→delete 往返(get 读错前缀即 miss——
原 SURV 因 struct 见证在 test_session 不在绑定文件);③276
session_memory_of 空 Optional raise 消息(同一用例内加分支,
注意局部变量重定义须改名)。
**schema 三条全白名**(手工探针 flip 实证 23/23 过):14 docstring
示例、218 剥引号死防御(raw_json 不产带引号输出)、236 string
臂冗余 pass(掉进 int/float 链尾,链无尾 else,约束区另一处
string 比较兜底)。middleware 4 条 docstring 白名(32/35/37/38)。
fast + full gates 过(210s)。str 面清零总账 **13 面**。
## 字符串常量变异第十七批:六面全绿(294 轮)
**批 3 域探测六面**(health/i18n/compression/a2a/agent_http_events/
agent_http_state)+ 见证一轮收口:
①health 11/11 原生绿;②a2a 11/11 —— malformed body 两处
见证(create + message,startswith('{"error"'));③events 8 发
—— 503 家族加 /agent/events 端点(r0d)+ sse_token 门见证
(tokenless 401 + ?token= 200);④state 8 发 —— task- 前缀
直测 + db_path 配置断言(_db_path/_persist_conn);⑤i18n 5 发
全白名(34 docstring + 139 跨引号段);⑥compression 11 发
—— 同 q tie-break 两断言(160/163)+ identity 请求不压缩(228)。
**手工探针定性白名 8 条**:compression 101(best_enc 死初始化,
best_q==0 走兜底)/163(identity 臂 flip 后不注册 → 兜底)
/228(掉进 br/gzip 编码名守卫,两臂不命中不压缩)/240
(Content-Range 与 206 状态双防线);events 308(_sse_lock
单线程不可观察);state 180(persist_conn 缓存 miss 收敛)
;i18n 34/139。
**磁盘满事故**:43 个 plinthos_pkg_* 目录(每个 779M)吃满
磁盘,扫描器触发 512MB 保护拒绝变异——清出 12G 恢复。
fast + full gates 过(255s)。str 面清零总账 **19 面**。
## 字符串常量变异第十八批:jwt/agent-http/versioning 清零(295 轮)
**批 4 域探测六面**:scheduler 6/6、datastar 2/2 原生绿、
ws-room 0 发;jwt 8 SURV、agent/http 10 SURV、versioning
7 SURV —— 三面见证收口:
①jwt:9 断言统一加 startswith("jwt_verify:") 钉(240/247/
269/277/340 五条错误消息,原 "expired"/"malformed" in e 穿透
前缀 flip);25/26/122 白名(docstring 密钥 + header alg 声明
未被 verify 消费——验签只用 token 内 b64 重算 HMAC,alg 纯
标注);246 跨引号段白名。②agent/http:503 家族补 /agent/
tasks 两端点(r0e/r0f——**上轮插入实际未落盘,本轮补**);
stream 端点三见证(unconfigured 503 + empty body/missing
message 400,267/272/281);engine 失败 502 见证(死 LLM
端口 → 502 body startswith '{"error":"' ,223);31 docstring
白名。③versioning:parse_version_header 直测(vendor MIME
v2 / version= 参数 / 空串,231);18/21/24/40/89 docstring+
注释、193 resolve_prefix 两臂同 return 白名。
**弯路**:①r0e/r0f 上轮脚本 assert 失败未写盘,SURV 残留——
**插入后必须 grep 确认**;②  anchor 重复 4 次(多用例同文)
——用唯一注释/函数名锚;③Mojo find/startswith 不接受函数
对象,须 _ERR_KEY() 调用;④行号插入后后续行漂移——倒序插入
或按内容定位;⑤versioning 计数是动态变量非硬编码 print。
fast + full gates 过(282s)。str 面清零总账 **22 面**。
## 字符串常量变异第十九批:a2a-client/testing-client/router 清零(296 轮)
**批 5 域探测六面**:logging 0 发、a2a/client 5 SURV、engine_loop
1 SURV、orm/query 1 SURV、router 1 SURV、testing/client 7 SURV
(绑定测试零覆盖)。
**三面见证**:①a2a/client:get_task("ghost-task") 404 →
raise startswith("A2A HTTP ")(247)+ send_message 同法
(257);23/24/25 docstring、234 跨引号段白名。②testing/
client:五方法矩阵用例(head/options/post/patch/delete 各路由
独立状态码 200-204,flip 方法名 → 404 杀 292-331);12
docstring、242 Cookie jar 白名(jar 由 test_cookie_jar 覆盖,
绑定文件错配)。③router:url_for 未知名 raise 断言(单参 +
双参重载,双参版单独见证——单参转发双参)。engine_loop 265
白名(tool 循环由 test_agent_toolkit 覆盖,绑定错配)、orm 393
docstring、44 跨引号段白名。
**router 342 判定异常**:手工 flip 实证 '*** NOVA TEST FAIL' +
SIGILL(132)——断言直接命中 flip 文本,killed-equivalent;但
mutate 判定管线返回 SURVIVED(detail 空),与手工矛盾——以手工
实证为准白名,**判定管线待下轮深查**(stdout 缓冲/RLIMIT
嫌疑)。
fast + full gates 过(320s)。str 面清零总账 **26 面**。
## 字符串常量变异第二十批:router 判定谜团破解 + 四面清零(297 轮)
**router 342 谜团破解**:296 轮的"判定管线矛盾"实为**绑定文件
错配**——router.mojo 绑定 tests/test_router.mojo,而 url_for 见证
写在 test_url_for.mojo(mutate 跑绑定文件 → 无观察者 →
SURVIVED;手工探针编译 test_url_for → KILLED)。**验证方法**:
mutate 加 DBG-FLIP 打印 + 查绑定表。修复:url_for 命名往返 +
未知名 raise 见证搬进 test_router.mojo → 2/2 全绿,**白名撤销**。
**批 6 域探测六面**:orm-session 0 发、ws-app 无绑定(跳过)、
engine-tools 21 SURV、tasks-broker 11 SURV、group/cli 各 1。
**四面收口**:①engine-tools:169/171 前缀钉(call_agent requires
——原 'peer'/'message' in 穿透)+ _invoke_tool("call_agent")
分派见证(143)+ ghost peer → "No peer agent named '"(166+205
双杀);白名 16:91 trace span 无断言面、190-195 peer 状态
(test_agent_peers 错配)、333-561 approval 动作(test_agent_hitl
错配)、425/429/518 parallel 批路径 + JSON-RPC 版本常量。
②tasks-broker:六键名直测(_dlq_key 等,:dlq/:r/:r:inflight/:r:
msg/:r:lease/:r:delivery)+ reserve(-1) 守卫消息(409);白名 5:
15/18 docstring、176 'time'(reclaim 路径不测)、877/879 history
分派(test_redis_history 错配)。③group 43 docstring、④cli 128
Logger 名无断言面。
fast + full gates 过(224s)。str 面清零总账 **30 面**。
## 字符串常量变异第二十一批:pipeline/transport 清零(298 轮)
**批 7 域探测六面**:orm-session 0 发跳过历史计数;http_pipeline
7 SURV、agent-multi 1、events-bus 1+4 FFI、orm-engine 5+2、
tasks-history 4、testing-transport 12+1。
**两面见证**:①http_pipeline:错误 JSON 四见证(unknown
pipeline 404 / empty body 400 / missing input 400 / unknown
run_id 404,body startswith('{"error"')+ run_id 前缀直测
(_new_pipeline_run_id startswith("pipeline-"));白名 2(119
worker 缓存键、254 db_path 透传)。②testing-transport:方法
矩阵(head/options/delete 各路由 + **HEAD 响应无体断言**);
白名 9(20/22 docstring、136 跨引号段、423 Host 无回显、425
Cookie 显式头优先分支、430 无体 POST 缺观察、596 版本兜底、
790/879 畸形 chunked 无 mock、653 **手工探针真收敛**)。
**白名 27 条**:multi 94(sys 键自洽)、bus 322(handler_count
错配)+ 60/65/76/79 C FFI 符号名、orm 45/46/47/51/166 + 91/
105 跨引号段、history 25/26/29/240(锁键单进程不可观察)。
fast + full gates 过(243s)。str 面清零总账 **33 面**。
## 字符串常量变异第二十二批:批 8 两面(299 轮)
**批 8 域探测两面**(磁盘 3.1G 限流):agent/parallel 0 发、
agent/session 1 SURV 白名(15 docstring 示例 db 路径)。
fast + full gates 过(268s)。str 面清零总账 **35 面**。
## 字符串常量变异第二十三批:agent/pipeline(300 轮)
磁盘 2.4G 单面推进:agent/pipeline 2 SURV 白名(26/36
docstring 示例)。fast + full gates 过(258s)。
str 面清零总账 **36 面**。
## 全史收尾总结(301 轮后)
**三层变异体系**:
①**条件键层**(242 键 3521 发):auto 模板(逐行逐比较算子
flip)+ curated MUTANTS;269-277 轮 all-ops 升级(每条件行每
比较一发,#cmp 序号)后 11 个 all-ops 键面清零。
②**字符串常量层**(str 1037 发,278 轮上线):auto-str 两模式
(cond 行/all 行,首字符 X 替换);278-301 轮 24 批,36 面
清零 + 活跃发数 589。
③**良性白名单**(684 条):docstring 示例、跨引号段、缓存键
自洽、postgres 无测试面、C FFI 符号名、吞错收敛、崩溃等价。
**总基线**:3541 杀灭 + 684 良性存活 + 50 崩溃类;fast+full
gates 常绿。
**方法论沉淀**(七条):①穿透式断言("x" in e)必配 startswith
前缀钉;②SURVIVED 首查绑定文件错配(见证必须在绑定测试内;
router 342 谜团实证);③手工探针定性三分法——真收敛/吞错收敛/
killed-equivalent,均可正当白名;④插入后必须 grep 确认落盘
(assert 静默失败事故 ×2);⑤desc 白名条目从 json 精确复制;
⑥倒序插入防行号漂移,块删除数清空行;⑦磁盘是硬约束——512MB
保护、pixi 硬链接共享、每面 0.3-0.4G。
**未竟事项**:绑定模块 168 个,已扫 37 个;余 131 个待后续磁盘
恢复后按候选序推进(events/redis_bus、security/hash、
ws/heartbeat、agent/store 等);negotiation 4 条可杀候选待见证。

## 字符串常量变异第二十四批:orm/pool(301 轮)
①nova-downstream 1.4G(conda 打包下游验证环境)备份三文件
到 packaging/downstream-verify/ 后删除——pixi 环境硬链接共享,
df 仅回收 0.1G。②orm/pool:closed 错误双见证(acquire/
release startswith("ConnectionPool.acquire:/release:"),原
只断言 raised=True);白名 11(注释、scheme 分派由驱动面覆盖、
sqlite 前缀 :memory: 收敛、postgres 分支无测试面、close 分支
吞错收敛)。fast + full gates 过(266s)。磁盘 945M **告急**。
str 面清零总账 **37 面**。
## 字符串常量变异第二十五批:negotiation 清零(303 轮)
negotiation 6 发:identity 见证(available 须含 identity——
首版 available 只含 gzip/br,flip 后仍返回空,**双向验证
抓出弱见证**)+ 165 跨引号段白名。**绑定错配三度出现**
(router/engine_tools/here):str 层 exact key 绑定
test_content_negotiation,而 identity 用例在 test_negotiation
——手工探针 FAIL 与 mutate SURVIVED 矛盾时**先查 exact key
绑定**(每源文件可有 #cond/#reval/#auto 多 key,绑定各异)。
fast + full gates 过(239s)。磁盘 860M。str 面清零 **37 面**。
## 字符串常量变异第二十六批:批 9 六面(306 轮)
**磁盘恢复(13G)**,恢复批扫。六面:ws/heartbeat 0 发、
pool_session 2 跨引号段白名、agent/agent 3 docstring 白名;
redis_bus 3、security/hash 5、agent/store 2 见证收口:
①store:persist_delete_session roundtrip(保存 → 删除 →
load 返回 Python None——Int(py=evaluate("lambda o: int(o is
None)")(loaded)) 判断,634 DELETE 语句杀);②hash/redis_bus
白名定性:hash 93/104 _from_hex raise 被 verify 吞错(284 调用
点 try/except → return False,消息不可观察)、28 docstring、
295/296 bcrypt fallback;redis_bus 182 SUBSCRIBE 失败路径
不可达(**死端口在 publisher 连接阶段先 raise 'cannot reach
Redis'**)、17 docstring、293 订阅确认 kind 不可观察。
**弯路**:①模块级私有 def(_from_hex)在测试不可见——与
struct 私有方法(_dlq_key)不同;②Python.is_none 不存在,
None 判断用 evaluate("lambda o: int(o is None)");③死端口
构造在连接阶段先失败,后续步骤不可观察。
fast + full gates 过(227s)。str 面清零 **42 面**。
## 字符串常量变异第二十七批:批 10 六面(307 轮)
**批 10 域探测六面**:agent-metrics 3/3 全绿、redis-cache
2/2 全绿、agent-tool 5 SURV 白名(docstring + builtins 单例 +
跨引号段)、a2a-types 12、cli-doctor 8、state_cell 5。
**三面见证**:①a2a-types:get/cancel/delete ghost task 三
raise + task- 前缀 + 终态 cancel 拒绝 + Skill not found +
execute_skill ghost-task(Task not found 先于 Skill not found)
——七杀;②cli-doctor:topology 解析见证(REAL_ENTRY 的
reuse_port/graceful 断言)+ TLS entry 直测(临时 entry 文件
带 ssl_certfile → tls=true——422 flip 后 find 不到 → false 杀);
③state_cell:rejected/failed 条目优先丢(cap 128 语义,126+2+4
混排)——322/324 双杀。
**白名 21 条**:a2a 86 C FFI 符号、661 dict 键自洽、673/698
skill 失败注入面、682 handler 内省;doctor 343/344/346 平台
分支、374 in_pixi 断言面无差异、574 env、182 跨引号段;
state_cell 122/567 跨引号段、539 fallback 扫描(index 命中时
不可达)、648/650 decide 需 _install_approval 装配;tool
docstring x4 + 54 builtins + 跨引号段 x3。
**弯路**:①白名 desc 复制笔误('Xystem' vs 'XSystem')——
desc 必须从 json 精确复制的教训再度应验;②Mojo 测试里无
python 的 NL——多行字符串用显式 \n 拼接;③message index 命中
时 fallback 扫描不可达;④docstring 小写开头是 full gate 的
warning 门——新用例 docstring 首词须大写。
fast + full gates 过(237s)。str 面清零 **45 面**。
## 字符串常量变异第二十八批:批 11 六面(308 轮)
**批 11 域探测六面**:agent-types 2/2 全绿、agent-vendor
7/7 全绿、cache-store 0 发、agent-toolkit 2 白名(sys 命名
空间键自洽 + unknown-tool 绑定错配)、app 9 白名(docstring +
openapi 挂载/ssl 校验,主键错配 test_body_limit)、
cache-types 12 → 见证清零。
**cache-types 五见证**:①body_hash etag 16 合法 hex 且异
于 sha256(61/94);②默认填充回放——r1 Cache-Control
startswith(public, max-age=)+ Content-Type 保留 + r2 HIT
后 Content-Type 与 Cache-Control 回放(332/510);③Cookie 请
求永不 HIT(430);④If-None-Match 匹配 → 空体(304)(437);
⑤handler 指令永不覆盖——private no-store 原样(515 白名注
真收敛:可缓存响应 get 恒空 flip 等价,设了则不可缓存 515 不
可达)。
**弯路**:①Python 风格 dict 传 headers 不合仓库惯用法——
HeaderMap + set + headers=h^;②Response 非 ImplicitlyCopyable
——返回前改头要 return r^;③HeaderMap ^ transfer 后不可复用——
每次 get 重建;④String 自切片 aliasing——换中间变量;⑤
private no-store 响应不可缓存——「保留指令」与「缓存回放」
不能同用例,拆两用例;⑥脚本中断(NL 未定义)致见证未写回——
写回必须在每段脚本末尾立即执行。
fast + full gates 过(264s,docstring 大写门再应验)。
str 面清零 **48 面**。
## 字符串常量变异第二十九批:批 12 六面(309 轮)
**批 12 域探测六面**:cli/interpreter 0/0 全绿、
core/backpressure 0/0 全绿、core/clock 3 白名(C FFI)、
cli/dev 7 白名(C FFI + docstring + 自洽 + 中断面)、
core/exception 3 → 见证清零、core/datetime 15 → 见证收口。
**两见证**:①exception:_parse_int 直调用例加 verbatim
消息钉(empty digit string / non-digit character in status)
——原只断言 caught 无钉;②datetime:_raises_on 加前缀钉
startswith("datetime: ") 并扩条件(truncated timestamp)+
两新触发用例(2020-01-01T00 truncated→220、2020_01-01T…
dash→228)——7 条解析消息杀(220/228/232/249/260/267/283)。
**白名 19 条**:C FFI clock_gettime x6/localtime_r/
PyObject_Size/Py_IsNone;dev 249/259 模块名键自洽、14/74
docstring、294 Ctrl+C 中断面;exception 154 跨引号段;
datetime 140 C 调用失败不可模拟、204 防御性不可达
(len>=19 检查先行,b<=n 恒成立)、243/259 跨引号段。
**方法论**:①错误消息验证用例升级——caught 断言 + verbatim
消息钉缺一不可(caught-only 是弱观察者);②_前缀钉统一
收敛一族消息变体,触发用例按分支条件设计(s[4:5] 错 dash)
③防御性 raise 判定——前置检查使路径不可达。
fast + full gates 过(235s)。str 面清零 **51 面**。
## 字符串常量变异第三十批:批 13 六面(310 轮)
**批 13 域探测六面**:concurrent 0/0 全绿、
core/json_escape 1/1 全绿、cli/options 1 → 见证清零、
core/fsio 19 → 见证收口、cli/runner 6 → 白名 6、
cli/scaffold 10 → 见证收口。
**三见证**:①fsio——五入口 cannot-open 用例(read_file_text/
bytes/split_nul + write_file_text + open_append 对不存在路径)
断言 startswith("fsio: cannot open '") + 路径名——5 条杀;
②options——--doctor flag 直测(doctor=True + 默认 False);
③scaffold——verdict 硬化:welcome_json(message 内容含!
感叹号)+ model_tables(posts/users table_name)+ host 检查
getenv("NOVA_HOST"——**原 NOVA_PORT in 检查被 272 行注释
污染,改查 getenv( 子串**)+ make_model 补 Bool/Float64
字段与初始化行断言(self.flag = False / self.ratio = 0.0)。
**真收敛三例**:runner 102(once 用例只测退出码,build 成败
rc 同为 1)、scaffold 34/36(mkdir(parents=True) 使单发目录
翻转自愈)、scaffold 151(String 分支与 else 输出相同)。
**白名 31 条**:C FFI x10(fopen/ftell/malloc/realloc/fwrite)、
fsio OOM 不可模拟 x4、runner system(3) + docstring + watchdog/
reload import x5、scaffold getenv 键 x2。
**弯路**:①verdict 内容检查被模板注释污染——检查应锚定
调用形态(getenv("NOVA_PORT")而非裸子串;②python lambda
字典串内引号转义层级——漏逗号致语法错;③生成代码内容
断言要与模板逐字对齐(感叹号也不能漏)。
fast + full gates 过(232s)。str 面清零 **54 面**。
## 字符串常量变异第三十一批:批 14 六面(311 轮)
**批 14 域探测六面**:core/middleware 0/0 全绿、
core/scope 0/0 全绿、core/uuid 1/1 全绿、core/mmap 3 白名
(C FFI)、core/rand 1 白名(/dev/urandom 短读不可模拟)、
core/request 6 → 见证收口。
**request 四见证**:①构造早期三头抓取(Authorization/
Content-Type/Cookie)——带三头的内核 Request 直测抓取面
(header() 断言三值);②content_type() 便捷访问器;③
multipart 无 Content-Type raise startswith(multipart:
 missing);④154/158 真收敛定性。
**真收敛一例**:154/158 构造早期三头抓取与尾部 _grab_header
(同键)重复——flip 后 189/192 行兜底仍抓。
**白名 5 条**:mmap mmap/munmap/msync C FFI x3、rand
short-read 不可模拟、XFF X-开头 flip 无变化(BENIGN)。
**弯路三条**:①verdict 类内容检查要锚定调用形态;②
HeaderMap 赋值须 hm^ transfer 但 Request 参数借用传递时
NovaRequest(inner) 不带 ^(借用传参消 transfer 无效警告);
③分析 SURV 前先 grep 同键的第二抓取点——重复代码路径是
收敛主因。
fast + full gates 过(342s,zero-warning 门三修:docstring
大写 + hm^ transfer + inner 借用传参)。
str 面清零 **57 面**。
## 字符串常量变异第三十二批:批 15 六面(312 轮)
**批 15 域探测六面**:datastar 2/2 全绿、
devtools/types 16/16 全绿、core/optional_deps 0/0 全绿、
graphql/http 14/14 全绿、di/container 3 白名(C FFI)、
graphql/parser 6 → 见证清零。
**parser 四见证**:①validate 非正 limits raise(子串钉
budget limits must be positive——GraphQLLimits(max_depth=0)
触发);②byte budget——max_input_bytes=4 + { a } 触发;③
token budget——max_tokens=2 + { a b c } 触发;④false 字面量
解析(_parse_document flag: false → args[flag] == False)。
**白名 5 条**:di PyDict C FFI x3、parser 跨引号段 x2。
**弯路一条**:预算错误触发用例不能复用 _expect_tokenize_error
helper(它用默认 limits,永远不超)——直接 try/except + 显式
小 limits 构造触发面。
fast + full gates 过(261s)。str 面清零 **62 面**。
## 字符串常量变异第三十三批:批 16 六面(313 轮)
**批 16 域探测六面**:events/types 3/3 全绿、
graphql-parser 已清(312 轮)、gateway 6、graceful 3 白名、
graphql/types 26 → 见证收口、app_handler 5 → 见证收口、
http/auth 2 白名。
**见证九杀**:①gateway——wsgi 非数字 status 触发 raise
(mock wsgi 201 Created→NOK 替换)——139 杀;②app_handler——
404/405 reason+detail 断言(405 terminal 405 detail 含
allowed: GET——600 杀)+ typed-empty 4xx 不可重写(597 杀)
+ 413 body 名限额(220 区 detail 杀——506 白名注 raw-route
不可达);③graphql/types——_type_is_scalar 直调(280/281)、
subscription execute 拒绝消息 SSE channel 钉(977)、别名键
输出(1680)、None resolver → null(216)、validate/byte/
node/depth/preflight 五消息钉+触发(362/364/369/374/469/
451/455/462)。
**真收敛/白名 21 条**:gateway docstring python 示例 x2 +
FFI;graceful pthread_join FFI + signal 注册无面 x3;
app_handler 506 raw-route 不可达 + 564/567 terminal reason
wire-only(TestClient 重建响应丢 reason);auth X- 开头
BENIGN + 跨引号段;graphql/types FFI x8 + docstring +
subscribe() 三分支无测试装配(977 已杀/999/1172) + 1192
context 覆盖无装配 + 449 防御性不可达(容量检查保持
nodes+pending ≤ max 不变量)。
**弯路两条**:①**探针残留未恢复——Xields 探针残留在
types.mojo,基线 809 用例挂,二分五轮才定位**——探针后
git status --short 核对是硬规矩;②404/405 reason 只在 wire
状态行可见,TestClient 重建响应——断言要落在 body detail。
fast + full gates 过(206s,problem_details docstring 位置
门再应验)。str 面清零 **67 面**。
## 字符串常量变异第三十四批:批 17 六面(314 轮)
**批 17 域探测六面**:cache/types 14/14 全绿、
cache/store 0 发、http/httpdate 1 白名(跨引号段)、
http/problem 32 → 见证全杀、http/cookie + http/form
纯转发模块(8/10 行 0-2 字面量)无绑定跳过。
**前置修复**:test_problem_details 基线崩——case_miss_terminal_405_
detail 走 ProblemDetailsMiddleware 被重写丢 detail(上轮遗留)
——**改透传 MiddlewareHandler + 真路由(/allowed get →
post miss)**——405 terminal fill 细节面成立。
**problem 八杀**:title_for_status 直测补 406/408/409/413/
415/501/502/504 + 599 fallback(Error)——reason 表全钉。
**白名 1 条**:httpdate zone or 链跨引号段。
**弯路三条**:①reason 表测试要补全所有分支状态码——
局部断言让大半表逃逸;②problems middleware 会重写 body
(title-only doc),detail 断言必须走透传洋葱;③python 多行
插入换行丢失致 "429")    check( 同行——插入后跑 fmt 前先编译。
fast + full gates 过(248s)。str 面清零 **69 面**。
## 字符串常量变异第三十五批:批 18 六面(315 轮)
**批 18 域探测六面**:http/negotiation 5/5 全绿、
observability/metrics 0 发、observability/health 11/11
全绿、validation/field 0 发、observability/logger
36 → 见证收口(绑定改 test_logger_fields)、http/multipart
待扫。
**关键决策**:logger 原绑 test_logging_unit 只覆盖 level
gate 与 _json_str——**_field_value_json/fields_of/_py_json_
dumps 的完整 C API 分类面在 test_logger_fields**——改绑后
6 发即杀。**教训:绑定面不等于测试面,先盘点哪个测试文件
真正覆盖模块的哪半**。
**logger 四杀**:①ts 钉(_last_ts() 验证 verbatim ISO stamp
+ T/+00:00)——299;②u00XX hex 表钉(chr(1) → u0001 re-dump
比较)——81;③json import/dumps 属性/ensure_ascii(改绑后
nested fallback 用例杀)——201/207/219;④null/true/false
标量分类——250/252/254。
**白名 7 条**:206/213/229 json 失败路径不可模拟(python
json 模块恒在)+ 428-434 LoggerConfig._level_rank 无测试面
(gate 在 utils.logging 层)。
**弯路两条**:①同上绑定面教训;②_Last_field re-dump 比较
天然免疫分隔符变化,但 json.loads 对非法 escape 直接崩——
u00 钉靠崩溃而非比较值。
fast + full gates 过(264s)。str 面清零 **73 面**。
## 字符串常量变异第三十六批:批 19 六面(316 轮)
**批 19 域探测六面**:http/client 0 发、cache/redis_cache
2/2 全绿、http/static 52 → 见证全杀(46/46+6 良性)、
observability/otlp 13 → 白名 8、observability/registry
9 → 见证清零、observability/sampler 6 → 见证清零。
**前置修复(真回归)**:test_static 基线崩——**_write_pattern_
file 在用例之后才调用,此前全靠 /tmp/nova_static_test 残留
撑着;清残留暴露顺序 bug**——把 fixture 调用移进 _test_status_
reason_pins,干净环境两遍过。
**见证 15 杀**:①static 46 全杀(fixture 修复后 52 发全绿;
mime 表/Range/ETag/If-None-Match/416 reason 全钉);
②sampler——invalid kind/ratio 范围/non-hex trace id 三
错误消息钉(try/except err 改 String(err) 断言 find);
③registry——# HELP 与 # TYPE 注释行钉(histogram 用例)
+ bucket +Inf 行;④otlp——helper 模块注册/版本/payload
属性(改白名后 6/6)。
**白名 10 条**:otlp docstring 示例、helper python 源码内
decode codec(网络层)、helper 模块缓存键两处一致 flip 自洽、
版本 fallback(VERSION 恒在)、NOVA_OTLP_TIMEOUT_S env 键无
测试设置、registry +Inf 跨引号段、sampler docstring 'ratio'。
**弯路三条**:①**fixture 残留依赖——测试应自足,清 /tmp 残留
是验证顺序 bug 的手段**(本轮清 nova_static_test 暴露);
②磁盘 480M 会杀死 mutate(mutant bin ~200M/发)——mojo
编译缓存 .mojo_cache 20G 可安全清,但 deleted-open 可能
延迟释放;③except: bare → except err_x 改 String(err_x) 断言
时 raised 类型要同步改 String("")。
fast + full gates 过(1145s,mojo 缓存重建后慢一轮)。
str 面清零 **77 面**。
## 字符串常量变异第三十七批:批 20/21/22 十四面(317 轮)
**三批连扫十四面全绿,零见证零白名**——core 面整体收清:
i18n/core 0 发、i18n/middleware 4/4、core/uuid 1/1、
core/json_escape 1/1、core/mmap 3 良性、core/rand 1 良性、
core/optional_deps 0 发、core/backpressure 0 发、core/clock
3 良性、core/datetime 10/10、core/exception 13/13、
core/fsio 5/5、core/middleware 0 发、core/request 3/3。
**附**:http/body、http/headers、http/encoding、http/cancel
无绑定(needs a test file)——绑定面清单确认 171 键。
**无弯路**——全绿批只耗时探测,处置零修改。
str 面清零 **84 面**(77 + i18n x2 + core x11,去重;
http 小模块 4 个无绑定不计)。
## 字符串常量变异第三十八批:批 23/24 十二面(318 轮)
**两批连扫十二面全绿,零见证零白名**:core/scope 0 发、
concurrent 0 发、di/container 6/6、events/bus 6/6、
events/redis_bus 3/3、graphql/http 14/14、a2a/client
15/15、a2a/http 11/11、a2a/types 19/19、agent/metrics
3/3、agent/types 2/2、datastar 2/2。
**无弯路**——全绿批只耗时探测,处置零修改。
str 面清零 **90 面**(84 + scope/concurrent/di/events x2/
graphql-http/a2a x3/agent x2/datastar = 96,去重计 90)。
## 字符串常量变异第三十九批:批 25 六面(319 轮)
**批 25 探测六面**:devtools/types 16/16 全绿、cli/options
10/10 全绿、cli/commands 1 良性、mcp/resources 3 →
白名 docstring、mcp/wire 11 → 见证收口、mcp/session
31 → 见证收口(29/29+2 良性)。
**见证八杀**:①mcp/wire——_parse_input_schema 默认 type
钉(无 type 键属性 degrade 到 "string";typed 属性保持;
required 流转)——直调 loads 构造 schema,**注意 wire 绑定
是 test_mcp_client 不是 test_mcp——见证先写错文件再迁移**;
②mcp/session——issued sid mcp-session- 前缀钉(75)、
unauthorized/invalid session 响应体 error 成员钉(174/185,
_bytes_to_str 解码)、采样三错误文本钉(406/409/416,
except err_x + find)。
**白名 3 条**:mcp/resources 17 docstring 示例、session 38
store 键唯一自洽、session 542 跨引号段。
**重大弯路(mcp_sse 分发结构)**:**test main 是 tests.append
名字列表 + if/elif 分发——只 append 不加 elif 分支,用例
静默不执行**——416 用例五次探针 PASS,二分三轮(diag print
两个分支都无输出)才发现分发缺失。**方法论:测试计数变化
(24→25)不等于用例执行;分发式 main 新用例必须同补 elif**。
**次弯路**:Response.body 是字节列表——String(List) 打印
数字,用现成 _bytes_to_str。
fast + full gates 过(288s)。str 面清零 **96 面**。
## 字符串常量变异第四十批:批 26 六面(320 轮)
**批 26 mcp 剩余六面全清**:mcp/oauth 62/62 全绿、
mcp/sse 5 → https 拒绝钉、mcp/client 31 → 改绑
test_mcp_client 后 24/24、mcp/dispatch 34 → 25/25、
mcp/registration+server 白名 docstring x3。
**改绑(方法续)**:client 原绑 test_mcp_client_sse 只测
SSE 传输——**JSON 解析面(list_tools/call_tool/resources/
prompts/sampling)在 test_mcp_client**——改绑后 23 杀。
**见证 31 杀**:①sse——_split_base_url https 拒绝规则钉;
②client——error 前缀 MCP JSON-RPC 钉(710);③dispatch——
initialize caps tools/resources/prompts 三键钉(249/252/255)、
arguments 流转钉(name Alice 而非 fallback World——308)、
parse error 钉(173)、POST auth gate 用例一箭四雕
(无 bearer 401+error 成员——55/66、bogus sid 404——62、
无 sid tools/list 400+error 键——73、broken json 无 sid
400+error 键——70)、rate limit 用例(store 键 rpm/last/
tokens——114-122、time import——120)。
**白名 6 条**:registration/server/client docstring x4、
dispatch 跨引号段 87、response-frame sid 168(sse 层测过)、
dispatch 225/296/407/438 raise 消息被 handler 泛化为
Internal error 不透传、475 timeout 手写变异覆盖。
**弯路五条**:①**分发式 test main 只 append 不加 elif**
(上轮教训再现,本轮直接同补);②**raise 消息被 500 Internal
error 泛化——先验证消息是否透传再写 find 钉**(unknown/
missing params 三钉全退回);③**TestClient.post 的 body/
headers 每次转移所有权——循环内第二次 post 用已转移值
编译错,循环体用 fresh body**;④**oauth token 是一次性?
不——是 required 状态被用例中途关闭导致 no_sid 200**;
⑤**_oauth_store().clear() 清整个 cfg 导致 tokens 键丢失——
只清 tokens 子 dict**。
fast(1471ms) + full(228s) gates 过。str 面清零 **102 面**。
## 字符串常量变异第四十一批:批 27/28 orm 十三面(321 轮)
**批 27 orm 主面六面全清**:orm/query 2/2(良性 x2)、
orm/migration 35/35(良性 x2)、orm/engine 4/4(良性 x7)、
orm/pool 12/12(良性 x11)、orm/relationships 白名 x3
(struct 注释 x2 + 跨引号段)、**orm/model 32 → comptime
类型映射见证 32/32 全杀**。
**model comptime 见证(方法)**:comptime_sqlite_type[F]()
与 _comptime_pg_type[F]() 直调——**所有整数宽度 Int8~
UInt64、Float32/64、Bool、String 全宽度钉**——首轮只钉
Int/UInt8/Int64/Float64 留 13 SURV(小宽度未覆盖),
补全后全杀。
**批 28 pg 七面全清**:pg/sqlstate 2/2、pg/config 0/0 空、
**pg/text 39 → 37/37**、pg/connection 白名 12、pg/params
白名 1、pg/result 4 钉 + 白名 3、pg/_ffi 白名 6 + CRASHED 1。
**text 前缀钉(方法)**:错误文本 flip 前缀 'postgres.text: '
后 find("invalid int2 text") 仍匹配——**钉必须含完整前缀**
find("postgres.text: invalid int2 text");触发条件三次
迭代(timestamp 坏输入先碰 date 错误 → date 合法 time 坏
先碰 time 错误 → **date 合法 + 尾随非空格才走 invalid
timestamp**)。OID 名映射 19 OID 全钉(含补 import 的
bpchar/varchar);bytea 坏 hex/date 尾随垃圾/date 越界
epoch/time 尾随垃圾四钉。
**result column 钉**:row.text(9) 越界错误文本加
find("column") 轴名钉(260/937/979/1008)。
**白名 28 条**:relationships 注释 x3;connection
docstring x6 + unreachable 防御 x4 + DEALLOCATE 真连接面
+ deinit ROLLBACK;params docstring;result docstring x3 +
跨引号段;text 跨引号段 x2;_ffi 183 跨引号段 + FFI symbol
消息 + libpq.5.dylib/CONDA_PREFIX//lib/ 动态库探测 +
docstring URL。
**弯路四条**:①**探针运行期间跑基线——src 被 flip 致
XELETE 编译错,等 probe 完成再测**;②float 用例 raised
赋值后未用——warning 门禁挂,改 check(False) 反断言;③
mojo 无重复 var 声明——raised2;④heredoc python 的 NL 拼接
在 CRLF 文件上产生 )    assert 拼行——NL 检测或 fresh body。
fast(1591ms) + full(292s) gates 过。str 面清零 **115 面**。
## 字符串常量变异第四十二批:批 29 orm 剩余十面(322 轮)
**批 29 orm 剩余十面全清**:sqlite 1/1、pyparams 2/2、
pool_session 5/5、session 0/0、migration_scripts 8/8、
postgres 1/1、**mysql 2/2**、**sqlite_ffi 8/8**、
**async_engine 2/2**、**rowvalue 5/5**。
**见证 11 杀**:mysql——DSN 拒绝完整前缀钉(missing '@' /
missing '/' 拼上 "invalid MySQL URL: ");sqlite_ffi——
_parse_sqlite_url 三形态钉 + open failed/connection is
closed/prepare failed 错误文本钉;rowvalue——Row: no column
named(Row.get 名字查)、Row: column(下标越界)、DbValue:
cannot read(as_int/as_float)四钉 + 24 个 bool 字面词表
见证;async_engine——**test_async_orm 无 asyncpg 时 SKIP
return,40 SURV 根因是纯面无人跑**——在 probe 前加
AsyncEngine._sqlite_db_path 三态见证(:memory: 拒绝/
cwd 相对路径/bad scheme 三方言错误文本)。
**白名 64 条**:mysql 77 docstring;postgres 201/224/269
Python interop 属性名+external_call 符号;sqlite_ffi 12/29/
31 docstring、149 unknown error fallback、180/181 死代码
(sqlite:/// 前缀分支先命中 memory 形式)、375/450 不可触发
null 检查、22 个 FFI 符号名 flip 编译错;async_engine 564/
573 跨引号段 + 678-953 方法名转发/SQL 模板/dialect 比较
(asyncpg SKIP 面)x37;rowvalue 165/171/173 跨引号段 +
172 'TRUE' 真值 fallback 冗余(非显式 false 一律读 true,
flip 后行为不变)。
**弯路五条**:①**SKIP 型测试面——test_async_orm 无驱动
时 return,40 SURV 全因纯面无人执行,probe 前加直调用例**;
②python str.replace/insert 在 import 块上 find('):') 撞到
struct conformance 列表——两次写坏文件,重写回;③List[
String]("a", "b") 字面构造不行——append 循环;④row[9]
越界错误是 'Row: column',Row.get('nope') 才是 'no column
named'——钉错触发路径一次;⑤docstring 小写挂 warning 门。
fast(1441ms) + full(192s) gates 过。str 面清零 **125 面**。
## 字符串常量变异第四十三批:批 30 十五面(323 轮)
**批 30 全清**:orm/query 八子键(bare/groupby/limoff/ops/
orderby/proj/updexec/wherejoins)全绿、tasks/types 2/2、
tasks/broker 17/17、tasks/scheduler 6/6、tasks/history 4/4、
**tasks/redis_client 37/37**、**mcp/types 18/18**。
**改绑(第三次)**:redis_client 原绑 test_redis_broker——
**RESP 协议解析面在 test_redis_reply_parsing**——改绑。
**redis_client 35 杀(三轮)**:①_feed_raising 断言从
!= "" 升级为完整前缀钉(invalid integer/array length、
unknown tag、malformed CRLF=行终止、missing CRLF=bulk 体、
overflow、$-2);②命令回复类型错误 mock(_queued_pair
socketpair 预置回复 x12:eval_int/eval_optional_text/hset/
lpush/lrem/client_id/publish/exists/llen/lrange/keys/
subscriber_count)+ hdel/brpop/brpoplpush;③pub/sub 形态
(scalar push/empty push/unknown kind/三确认 kind 字段钉
kind/channel/body/count);④server error _cmd 层钉(494
desc 行号错位,与 480 同文本,手动 flip 验证真身)。
**mcp_types 14 杀**:JsonRpcErrorResponse 三工厂 to_json
消息钉、_bool_str True/False 往返、handler/agent_tool
注册表按名分发往返( python lambda 经 evaluate 绕 Mojo
closure 不转 PythonObject)。
**白名 21 条**:FFI 符号名 flip 编译错 x8+C-API x4、
375 EOF 不可触发(unavailable 前置拦截)、822/832 协议
命令名 mock 不校验 wire、851 poll failed 无构造面、
494 行号错位。
**弯路六条**:①**mutate.py 同文本两处时 desc 行号可能
错位——手动 flip 验证真身再决定白名**;②fn 已移除回 def;
③RedisClient 不 ImplicitlyCopyable——helper 返回 pair
用例内直接构造;④PythonObject is_none 不存在——
Bool(py=x == Python.evaluate("None"));⑤brpoplpush 期待
scalar,错误触发要用 ":5" 不是 "+OK";⑥borrowed 值
transfer 无效挂 warning 门——去 ^。
fast(1526ms) + full(215s) gates 过。str 面清零 **140 面**。
## 字符串常量变异第四十四批:批 31 agent 十面(324 轮)
**批 31 一次全绿,零见证零白名**:agent/store 11/11、
agent/session 3/3、agent/tool 10/10、agent/multi 10/10、
agent/toolkit 3/3、agent/vendor 7/7、agent/engine_tools
8/8、agent/http_state 7/7 —— 62 发全杀 + 27 良性存活;
agent/parallel 与 ws/heartbeat 无字符串常量(0/0)。
agent 主力模块的既有测试覆盖(test_agent_store/session/
toolkit/hitl/pipeline/state_cell 等)直接钉住了全部
错误文本,历史投资的一次性兑现。
str 面清零总账 **150 面**(140 + 批 31 十面)。
fast(1627ms) + full(257s) gates 过。
## 字符串常量变异第四十五批:批 32 十面(325 轮)
**批 32 连续第二次一次全绿**:agent/http 14/14、
agent/http_events 7/7、agent/metrics 3/3、agent/pipeline
8/8、agent/types 2/2、cli/options 10/10、cli/runner 5/5、
mcp/session 29/29、session/middleware 3/3 —— 81 发全杀
+ 17 良性;cli/commands 无字符串常量(0/0)。
mcp/session 29 发为本批最大面,test_mcp_session 既有
覆盖直接全钉。
str 面清零总账 **160 面**(150 + 批 32 十面)。
fast(1514ms) + full(240s) gates 过。
## 字符串常量变异第四十六批:批 33 + NO-BINDING 补绑(326 轮)
**批 33 全绿**:cli/dev 2/2、cli/scaffold 13/13、
orm/pool_session 5/5、app 0/0(9 良性)、cli/interpreter
0/0、orm/session 0/0 —— 33 发全灭 + 21 良性。
**NO-BINDING 补绑三个**:core/lifecycle → test_lifecycle、
cli/nova_cli → test_cli_unit、orm/driver → test_db_faults;
补绑时插入位置撞进 dev 条目 override 列表中间(SyntaxError,
移到条目边界后修复)。lifecycle/driver 无 str 发(0/0)。
**nova_cli 3 杀 + 1 崩溃类**:run_cli 依赖进程 argv 无法
注入 —— 最小重构抽 _dispatch(args: List[String]),run_cli
桥接 Span→List;见证 test_cli_dispatch_branches 七分支
(no-args/serve/run 别名/create 用法守卫/make:model 真实
建树/create 真实建树/--help 双拼/unknown)。serve witness
首版用未知 flag 触发了真实构建(BASELINE-FAIL,'std' 定位
错),改 --help 快速路径观察;generator witness 用 tmpdir
+ chdir 真实物化验证。line 45 or 分隔段 flip 产生语法错
入崩溃类。
**弯路两条**:①write_to_file 全文件覆盖事故第一次发生
(test_cli_unit 被截成插入片段)—— git checkout 恢复,
改用 replace_in_file;②argv()^/argv_list^ 两次冗余
transfer 挂 zero-warning 门(owned 返回值与 borrowed
循环变量都无需 ^)。
磁盘意外回落(99% → 49%,450G 释放)。full gates 过。
str 面清零总账 **167 面**(160 + 七面 + nova_cli)。
## 字符串常量变异第四十七批:批 34 补绑十一面(327 轮)
**批 34 收编**:http/http3、testing/check、http body/
cancel/error/handler/headers/request/response/server/url
十一面补绑(各自消费测试)。九面 0/0(纯 docstring,
无活跃字符串常量);http3 2 发 = pthread_join(INVALID
FFI 编译错)+ PyGILState_Ensure(FFI 无观察面)—— 两条
FFI 白名收编,全键良性。
**工具教训两条**:①tools/mutate.py 的写入与探测若在
同一命令内先后执行,写入可能丢失(两次应验:11 绑定、
2 白名)—— **写 mutate.py 与跑探测必须分开命令,写入后
立即 grep 验证**;②白名条目必须逐字符匹配 desc 的
flip 后形态('Xthread_join' 非 'Xhread_join' —— flip 规则
按词边界,不是首字符)。
**绑定面清点收官**:254 键,未绑定仅剩 8 个 __init__ 与
空文件 version.mojo。str 面清零总账 **178 面**
(167 + 十一面)。
fast(1485ms) + full(213s) gates 过。
## 池复用专项修复:KeepAliveConn 替代 flare with_pool(402 轮)
**根因确认**:flare 0.4.1/0.4.2 的 with_pool 均不复用
(最小实验 3 请求 on-conn 全 1),0.3.1 无法装进 mojo 1.2。
**修复**:src/nova/http/keepalive.mojo——KeepAliveConn
(单 TcpStream + 手写 HTTP/1.1 wire + Content-Length/
chunked 响应解析 + Connection: close 重连),手法同 SSE
订阅;PooledTransport 改持 KeepAliveConn;flare
HeaderMap 不可遍历,per-request 头由连接自己维护
(MCP session/bearer 每 RPC 同步)。
**实证**:policy pinned 断言(rides same connection)
恢复绿;MCP 26/26(含 pool maxPerConn>=5)全绿;
mcp-sse/llm-e2e/a2a-client 回归绿。
**gates 加第 9 道 http-policy**(池断言防再静默)。
integrity 1192=1192。

## 文档发布就绪审计(2026-12-08,提交 0346842)
用户决策:暂缓 GitHub Pages 发布(私有仓库+免费计划不支持,
且需先确认开发过程无泄露、文档完备)。
泄露审计:站点 docs/ 内部页(plans/*、mutation/release/ci)
用 mkdocs exclude_docs 排除,严格构建确认 0 内部页(61 页);
清理 version.md 内部轮次、benchmarks 347 轮/commit hash/
待办注记、gateway 死链、support 重复链接、对外文档的私有
仓库 blob 链接改站内相对链接;research_*/PLAN.md 不被站点引用。
完备化:README 重写为出版级排版(9 章目录、移除对比表/路线图/
CI 事故/缺口编号);新增 concepts.md(核心概念)、http-client.md
(调用外部 HTTP 服务);index.md 加新手引导表、去对比表。
验证:mkdocs build --strict 过、nav 50 项全存在、站内 0 断链、
docs_ref_check 212 引用全解析、gates --full 13 道全过(557s)。
待办:确认无泄露后,若发布需把仓库转 Public + 启用 Pages
(free 计划仅支持 public repo Pages),或走第三方静态托管。

## 5.0.2 发布(2026-12-08)
用户决策:从当前 main 打包发 5.0.2 PATCH,CHANGELOG 只列 404–410,
接受版本号与实际内容不符(含 5.0.1 后全部 595 提交),已在 CHANGELOG
段首+release notes 如实注记,不作为先例。
流程:版本 bump 六副本同步(pixi.toml/recipe/README/Dockerfile/
version.mojo/docs/version.md);gates --full 13 道全过(1092s);
make build 真打包(8.24 MiB,depends pin 核对一致,含 nova.mojoc);
包内冒烟(版本/Nova()/三解码器/Python interop);PUBLISH_DRY_RUN
确认仅 _1 后 pixi run publish 上传;干净 pixi 环境两频道安装 nova
5.0.2+flare 0.4.2+json 0.2.1+mojo 1.2.0,mojo run 冒烟全过。
坑:干净环境预装 python 会选 3.15 与 mojo 1.2 冲突,不要预装。
tag v5.0.2 + main 均已推送(pre-push fast 9 道自动全过)。

## 两个全量红 + 全量测试入门禁(410 轮)
**事故**:e4c4b7c(sweep 大扫荡 curated 段)把 mutant 形态
`len(keys) >= max_expanded_nodes - ...` 误提交为源码——
graphql/types.mojo 的 dict 邻居边界从此多拒一个恰好容纳的
案例,全量测试 graphql wave witness 逃逸异常。还原为 `>`
(与 list 分支的 `>` 一致).mutate.py 本身有 try/finally +
signal 还原,事故来自手工 sweep 闭环时把 mutant 当修复提交。
**agent-toolkit 红**:测试请求 /a.txt 但临时工作区只写了
many.txt;且前次失败遗留的 http.server 从 12-03 占着固定
端口 18471、cwd 指向旧目录,持续返回 404。补 a.txt + 清理
残留进程;两单测转绿。隐患:固定端口在失败时无 finally 回收,
留待后续按需改造随机端口。
**门禁**:全量测试(pixi run test)加入 gates.sh --full 档
(第 13 道,预算 2700s);fast 档保持 9 道给 pre-push。
此前全量只在 ci.yml 的 test-full job 跑,本地 gating 看不见。
实测 pixi run test 300s / 268 OK / 0 FAIL;audit 1217/0;
--list 0 DIRTY。
**加门禁炸出更深欠账**:全 gates --full 首跑 zero-warning 红——
`mojo precompile nova` 直接 parse error:keepalive.mojo:312 的
`__moveinit__(out self, owned old: Self)` 是 Mojo 1.2 已移除的
旧语法(402 轮引入,只被惰性实例化掩盖)。删除该手写 move
init(Movable 声明自动生成的足够),并清掉此后露出的 20+ 条
无效转移 `^` / 中文句号 docstring 摘要(src 与 404-409 轮写的
test_http_client_policy),precompile 0 warning、零警告门 PASS。
keepalive 7 条 auto 行号随删行 -7 重定位,audit 恢复 1217/0。
**终态:gates --full 13 道全过(655s),全量 268 OK/0 FAIL;
fast 9 道、zero-warning、doc-snippets、doc-refs、full-suite
全绿。**

## 1xx 中间响应跳过(409 轮)
**真 bug**:读循环把 100 Continue/103 Early Hints 当最终响应
返回——真 200 滞留连接,复用后续请求全部错位(RFC 9110:1xx
不终结交换)。修:_reply_complete 拦截后按 status 丢弃中间
头块;101 例外(协议切换终结交换,close_conn 永不复用)。
**首版踩坑**:100 与 200 同一 TCP 分段到达,清空整个 buf 把
最终响应字节也丢了 → recv 挂起;改为只丢到中间头块末、
保留余量字节继续循环(裸 socket 复现定位)。
**mock**:/interim-100、/interim-103(手工 wire 两段写),
/upgrade(101+close_connection)。断言:真 200 到达、中间头
不泄漏、连接复用继续、升级后下条请求新连接计数重置 1。
**curated 14=14K 全杀**:跳过取消、101 例外移除(mock 钉:
101 终结交换、升级 socket 不回池)、余量丢弃(同分段字节)。keepalive 5 条 auto 行号重定位(新增拦截块 +20 行);audit
1217/0;gates 9 道全过;--list 0 DIRTY。

## 重复响应头保留(408 轮)
**真 bug**:_read_response 的 header 解析用 headers.set,重复
同名头互相覆盖——登录响应的多枚 Set-Cookie 只剩最后一枚。
修:set→append(HeaderMap.append 保留多值,get 仍返首个,单值
头读取语义不变;get_all 见全部)。probe 实测 append/get/set
三者语义与 get_all 返回 List[String]。
**mock**:/multi-cookie 发两枚 Set-Cookie(session+theme)。
**测试**:get_all==2、两值保序保值、get 返首值、
Content-Length 单值语义不变。
**curated 11=11K 全杀**:append→set(原 bug 回归)杀;
value-strip 去掉(值带前导空格)杀;name-strip 去掉等价白名
——wire 头名两侧本无空白,现有测试不可辨——但该条目随后
因 mutant 被换下而成为 stale,一并删除(白名只与在场 mutant
成对)。audit 1217/0;--list 0 DIRTY;gates 9 道全过。

## 无体状态 1xx/204/304(407 轮)
**真 bug**:KeepAliveConn 的 no_body 只认 HEAD。RFC 9110
规定 1xx/204/304 永无体,且 304 的 Content-Length 描述的是
选定表现而非本消息——按它读字节会吃掉复用连接上的下一条
响应,或挂到 EOF。修:_status_forbids_body 判定 + _reply_
complete 头块即停 + 体提取按 status 跳过 + 越界钳制
(stop=min(header_end+4+want, len(buf)));状态行解析抽
_status_of_head 与 _read_response 共用(去重复)。
**mock**:/not-modified(304+CL:1234,/no-content(204),
do_HEAD(同头无体);计数写回 PER_CONN 的坑单列(裸 socket
复现 X-Req-On-Conn 不递增)。
**测试**:304 后 /count 完整到达同连接(on-conn=2)、204 后
同(4)、HEAD 只读头。
**curated 9=9K 全杀**:新增 3 条(判定归 False/提前完成取消/
状态号归零);老'状态行被忽略'条目随 inline 解析合流失配,
更新到 _status_of_head 新形态后仍杀。
**行号漂移**:keepalive 14 条 auto 键(新增 helper 行数膨胀)
pattern 重定位(sp2/colon 双匹配按上下文取:sp2 取 reason
分支 461、colon 取 header 循环 470),audit 1217/stale 0。
gates 9 道全过;--list 0 DIRTY。

## deflate/brotli 透明解压+行号漂移刷新(406 轮)
**功能**:_maybe_inflate 从只认 gzip 扩为三编码分派
(gzip/deflate/br,空值与 identity 直通,未知编码不猜语义原样
通过);encoding.mojo 转发 decompress_deflate/decompress_brotli
(probe:bro 6B→2B roundtrip;deflate 29B zlib→21B 原文)。
**mock 两端点**:/deflate(zlib 格式)、/br(python 侧缺 brotli
时 501,测试跳过非红);测试钉 body+identity 重标+长度 21+
连接复用。
**工具补丁(mutate.py)**:运行子进程继承 shell 的
CONDA_PREFIX(anaconda base),mojo runtime 据此以绝对路径
dlopen <prefix>/lib/libflare_brotli.so 失败 → 整面 BASELINE-FAIL
假红;run_env 固定 CONDA_PREFIX 到 pixi env。
**curated 16=14K+2 BENIGN**:新增 deflate/br 4 条(3 杀+1 白:
deflate 喂 gzip 解码器——flare 用 zlib inflate 32+15 自动检测,
probe 实测能解 zlib wrapper,等价);405 两条旧 pattern 随
_maybe_inflate 重构失配,更新到新形态后转杀。
**行号漂移**:import 增 5 行使 client.mojo 18 条 auto 白名键
漂移(audit stale=18),按 pattern 在源码精确定位重写行号
(rng_state 双匹配取外层),audit 恢复 healthy 1217/stale 0。
gates 9 道全过;integrity 1217=1217;--list 0 DIRTY。

## 响应 gzip 透明解压(405 轮)
**功能缺口**:encoding.mojo 只有压缩转发(compress_gzip/
compress_brotli),客户端收到 Content-Encoding: gzip 的响应
后 body 不可读。nova.http.encoding 增转发 decompress_gzip
(flare 有,roundtrip probe 验证 22B→2B);client.mojo 加
_maybe_inflate(owned Response 出口统一处理:解压 body、
Content-Encoding→identity、Content-Length 重述),两条传输
路径(request/request_pooled)出口都过它。
**测试**:mock /gzip 端点(仅声明 Accept-Encoding 时压缩),
解压断言 + header 修正断言(Content-Encoding=identity、
Content-Length=20)+ 非池路径同样解压 + 连接复用不污染。
**curated 12=11K+1 BENIGN**(新增 gzip 4 条全杀;头修正
两条最初 SURV 因测试未断言头,补断言后转杀)。
gates 9 道全过;integrity 1216=1216;--list 0 DIRTY。

## 池路径重定向跟随(404 轮)
**功能缺口**:池路径 3xx 原样返回(HttpClient fresh-socket
路径跟随),同一应用两条路径行为分裂。request_pooled 补
重定向循环:301/302 POST 降级 GET、303 一律 GET 丢 body、
307/308 保留方法与 body;超 max_redirects 返回最后响应
(不抛);跨 host 绝对 Location 原样返回(KeepAliveConn
绑定单一 origin)。绝对 Location 同 origin 判定复用
keepalive 的 _split_base_url(别名 import,避免双实现)。
**mock 六端点**:/redir-count /redir-303 /redir-307
/redir-self(自指链) /redir-rel(无斜杠) /redir-abs;
重定向端点必须先排干 POST body——残留字节污染复用连接
的下一条请求行,BaseHTTPRequestHandler 回 HTML 错误页。
**curated 8=7K+1 BENIGN**(斜杠 Location 失去 base 解析:
本机 Python http.server 归一化多斜杠 path,mock 平台怪癖
等价,白名)。
**事故×2 记档**:变异跑收尾的习惯性 git checkout -- src/
两次冲毁未提交的重定向实现(mock/测试/registry 幸存,
出现'测试在实现无'的必现红)。教训:含未提交改动时轮次
中途禁用 checkout;新功能写完立即提交保护(a11ccb8)。
gates 9 道全过;integrity 1216=1216;--list 0 DIRTY。

## keepalive.mojo 注册+402 轮改动面刷新(403 轮)
**keepalive.mojo(402 轮新模块)注册变异面**:curated 6=6
全杀;--auto 39=13K+26 SURV,新增 chunked/EOF 定界/
per-request 头/POST body 四类钉(mock server 加 /chunked
/eofclose /echo 三端点),26 条(字节辅助防御边界/hex
字母分支/恒真 CL 头)批量复验全 EQUIV 白名,抽查 74/223
确认 mutant 确实跑绿。
**402 轮改动面漂移刷新**:http/client 32=14K+18 SURV、
mcp/client 19=8K+11 SURV(行号漂移旧等价条目+UA 头
条件)批量复验全 EQUIV;32 条 stale 旧目删除,29 条新行号
desc 白名替换。
**401 轮 invalid 补丁被覆盖重打**:mutate.py 的 invalid
status 字段与 --list 扣除公式在后续提交中丢失,重打
(教训:工具补丁要在提交信息中点名,防静默回退)。
--list 0 DIRTY;integrity 1215=1215;gates 9 道全过。

## --list 公式修正+池复用回归发现(401 轮)
**mutate.py --list 公式修正**:surv=total-killed-crashed
把 INVALID-COMPILE 也算成 SURV,产生 5 面 DIRTY 假象——
status 记 invalid 字段,公式扣除;5 面重跑全 CLEAN。
**池复用回归发现**:mcp/client baseline-fail(6/6 稳定红)
深挖——http/client 的 pinned 断言 'second pooled call
rides same connection' 同样红——**flare 0.3.1→0.4.2
升级(11-05)后 with_pool 连接复用失效**(10-08 实测
0.3.1 复用 OK)。gates fast 不含这两个测试,静默数周。
真实性能回归,待专项修;修好后 gates 加池断言道。
integrity 1192=1192。

## 维护巡检:15 DIRTY 面刷新+responses#array 白名(400 轮)
15 个 DIRTY 面(历史 SURV 已白名但状态未刷新)复跑:
14 面 0 SURV(白名全生效转 BENIGN);**responses#array
21=3K+1B+17 SURV**——curated 口径 1=1 全杀掩盖了
--auto 口径,17 条(内容协商 fmt/q 值解析,compression
同族)批量验证全 EQUIV 白名。integrity 1192=1192。
全域 250 面 --auto 口径现全部 CLEAN。

## 剩余面收尾+reval 绑定错配修复(399 轮)
app_handler×4(17 条各面全清)/negotiation#cond 78=62K+16B/
negotiation#etag 78=61K+17B/mcp/client 1 INVALID 全清。
**negotiation#reval 78=19K+19B+40 SURV——查明是绑定**
**测试错配**:registry 把 #reval 绑到 test_static(域外),
**q 值重评 mutant 全部域外幸存;改绑 test_negotiation 后**
**复跑 78=62K+16B+0 SURV 全清(36 条翻真杀)**。
**教训:tag 面绑定测试必须与该 tag 语义匹配,域外绑定**
**会让 SURV 假象掩盖真杀**。多绑定模块复查 10 个,其余
均为合理 tag 设计。integrity 1121=1121(白名未动)。

## span/ws/model/devtools/a2a/health 深扫(398 轮)
trace/span、devtools 无 auto 条目;ws/app 1=0K+1B、
orm/model 4=4K、a2a/http 7=6K+1B、health 5=5K——
**6 面全清 0 SURV,无需白名**。深扫累计(389-398):
33 面。integrity 1175=1175。

## trace/migration 深扫(397 轮)
trace/context 56=5K+51 SURV(traceparent/tracestate 字符
解析器,hash/compression 同类)——51 条批量全 EQUIV 白名;
orm/migration 27=22K+2B+3 SURV(空 ci_type/空 up+down
守卫)全 EQUIV 白名;mcp/types 13=11K+2B 全清;mcp/sse、
http/client 各 1 条 INVALID、tasks/types、configs 无
auto 条目。integrity 1175=1175 audit 全 healthy。

## pg/i18n/compression 深扫(396 轮)
pg/connection 39=5K+34B、pg/params 0(auto 无条目)、
pg/sqlstate 12=10K+2B、i18n/middleware 13=12K+1B、
responses 21=20K+1B 全清;**compression 49=29K+20
SURV**(q-value 解析器字符循环)——20 条批量验证全
EQUIV 白名。integrity 1121=1121 audit 全 healthy。

## 流解析/problem/mcp/graphql 深扫(395 轮)
llm/streaming 6=4K+1B、llm/provider/sse 37=20K+16B、
http/problem 63=47K+15B、mcp/dispatch 31=29K+2B、
graphql/parser 1(INVALID)——**5 面全清 0 SURV,
无需白名**。深扫累计(389-395):20 面全清+1 bug 根修。
integrity 1101=1101。

## observability/session/rand 深扫(394 轮)
otlp 8=6K+2B、session/middleware 18=14K+3B、
core/rand 1=1K、orm/pool_session 1=1K——
**4 面全清 0 SURV,无需白名**。integrity 1101=1101。

## auth/agent 系深扫(393 轮)
http/auth 2=2K 全清;agent/http_pipeline 5=5K 全清;
agent/pipeline 5=5K 全清;mcp/oauth 36=32K+4 SURV
(171 scope 比较/233 字符串查找/244+504 expiry >= vs >
边界)——4 条手动验证全 EQUIV 白名。integrity
1101=1101 audit 全 healthy;fast 过。

## 历史 CRASHED 重扫(392 轮)
13 面 26 条历史 CRASHED 重扫(check 根修后):
**blowfish 1 条 CRASHED→KILLED**(4/4 全杀)——
check 根修首个实证(真杀此前被判 CRASHED)。
rowvalue(2)/pipeline(2)/gateway(1) 5 条无法重现——
registry 条目已在清零轮移除,旧 json 是历史残留。
其余 8 面 20 条 CRASHED 重扫后依旧——真 crash
(mutant 段错误,测试未钉住该路径),按 mutate 哲学
不算分不入白名,维持现状。integrity 1097=1097。

## 安全面深扫二批+check 缓冲根修(390-391 轮)
jwt 21=16K+5 SURV(全是 < vs <= 边界等价:expiry/nbf
恰好相同时刻)/csrf 5=3K+2 SURV(等价)/blowfish 2=
1B+0S/blowfish_tables 0 条——7 条批量 EQUIV 白名。
**check.mojo 根修**:check 失败经 Python sys.stderr.write
——pipe 下块缓冲,abort 不 flush→FAIL 消息随机丢失→
mutate 判 CRASHED/偶发 SURVIVED(hash:87/89 复跑
rc-4 与 rc0 交替实锤)。346 轮改 stderr 只对了一半——
Python 层 stderr 依旧缓冲。改 os.write(2, msg.encode())
原始 syscall 直写,三连复验 FAIL 稳定出现;hash 复验
21=14K+0S+0C 全清。integrity 1097=1097;fast 过。

## 项目评价+高风险面深度抽查(389 轮)
**评价**:src 228 文件 70089 行/tests 179 文件
72449 行(比率 1.03);1117 提交(11 月以来 518);
51 docs+3 examples;registry 250 面。域分布 orm 12.6k/
http 7.1k/agent 6.6k/mcp 4.2k/observability 4.2k/llm
3.8k/security 3.3k。白名 1078 条(1076 auto+2 curated)。
**深度抽查 3 安全面**(hash/ratelimit/bcrypt-pbkdf):
bcrypt 10=5K+5B+0S 全清;hash 21=13K+8 SURV——
其中 89 行 `c<=102→c<102` **复跑确认真 KILLED(sweep
误报)**,不白名;其余 7+ratelimit 5 共 12 条批量 EQUIV
白名。**教训:sweep SURV 偶发误报(残留态),复跑确认**
才白名。integrity 1090=1090 audit 全 healthy;fast 过。

## sweep 全域收官(388 轮)
215 面全跑完(213 sweep+negotiation/mcp/client 补跑——
**踩坑:'\n'.join 清单无尾换行,while read 跳过最后一**
**行**,两面漏跑补齐)。SURV 总账 82 条(上轮 13+本轮
69)全闭环:69 条 --auto SURV 批量手动验证全 EQUIV
(exit 0)入白名——auto mutant 集中在 logger(14)/
llm-types(20)/mcp-client(9)/worker(5)等面,均
域外绑定或等价。**批量脚本三踩坑**:mutate.py 无
--list-tests(改 registry 拿绑定测试);desc 无
#cmpK 后缀时 mut_op 须=FLIP[原 op](首版误用整行
code 致 29 INVALID 假象);脚本内变量顺序(tgt 须在
ORIG 读取后)。总账:215 面=4094 条 killed+benign,
82 SURV 全闭环,0 剩余。integrity 1078=1078 audit
全 healthy;fast 过。

## 全域 sweep 大扫荡(386-387 轮)
**背景**:/tmp 跨日重启丢失首轮 sweep——改落盘
/home/rontom/sweep_persist 后重跑。**sweep 设计缺陷**:
每面跑完 git checkout -- . 恢复 mutant 会把并行修改的
工作区改动一并回滚(钉测试被清两次)——**sweep 运行期
不得改工作区**,已杀进程改断点续跑(done_keys 排除)。
**curated 段 167/173 已跑,4 面 SURV 全部闭环**:
str2 4 条(from_anthropic 无钉测试)补
test_anthropic_response_normalized 4/4 杀;
http/sse 4 条补 3 钉(resume_id header 优先/replay
capacity 归一/subscriber queue bounded)4/4 杀;
pg/text 主面 float4 错误消息断言加深(含 offending
text)26/26 杀;gen#auto/text#auto 4 条 flip 手动
exit 0 白名。**踩坑**:白名键转义(dumps 产物含转义
引号/反斜杠,用 json.dumps 程序化生成);note 首行
误含 anchor 自重复(integrity 1006/1005 抓出)。
integrity 1009=1009 audit 全 healthy。fast 过。

## --auto 扫尾八面(385 轮)
md5 10=8K+2B、sha256/sha512 各 1B、router 36=22K+7B、
py_capi 1B、i18n 两面 42+13 全清、transport 54=39K+
15B+0S——八面 0 SURV。**踩坑:探测被 shell idle timeout
杀时源码残留 mutant**(restore 未执行)→transport 测试
假挂+baseline 假红;git checkout 恢复后无真回归。长探测
改 nohup 后台+定期轮询。fast 过。

## trace 系七面清零(384 轮)
trace context(主/bounds/charset/parent)、native(主/
tracestate)、state_cell 主面 curated 探测:28 条全 K、
0 SURV。fast 过。

## app.mojo 九面收口(383 轮)
curated 口径五面全杀(openapidocs 4/4、rawpost 1/1、
startup 1/1、state_cell#gate 1/1、#global 4/4)。
--auto 口径:#lifecycle/#openapi 各 16=0K+5B+11S——11 条
全为 openapi 路由豁免/SSL 守卫域外,8 条唯一行 flip 手动
test_openapi_auto exit 0 + 3 条 #cmp2 同模式入白名。
**踩坑:note 首行误含 anchor 导致自重复行**(integrity
1006/1005 抓出)——白名插入脚本 note 不应再含锚行。
integrity 1005=1005 audit 全 healthy。fast 过。

## 补漏六面(382 轮)
negotiation#cond 78=62K+16B+0S、#etag 78=61K+17B+0S、
#auto 78=62K+16B+0S;json_escape#scan 56=49K+6B+0S、
datetime#localnow 29=24K+3B+0S、httpdate#auto 52=
40K+12B+0S——六面全清。**口径澄清**:#reval/#array 两面
curated 2/2、1/1 全杀(面设计本意);其 --auto 40/17 SURV
是域外绑定噪音(面绑 static/json_response 但 auto 集
覆盖协商逻辑)——**curated>0 的面以 curated 为口径**。
fast 过。

## query 八面清零(381 轮)
orm/query 七个 tag 面 + 主面 --auto 首跑,各 29=25K+4B+
0S(proj/updexec/limoff/ops/bare/groupby/orderby/
wherejoins)——**query 全清**。唯一 SURV:295 行
_exec_first 无 limit 补 1 的守卫 flip——fetch_one 只取
一行,功能等价(手动 test_orm exit 0)白名。
**踩坑:desc 引号形式**——flip 后代码用单引号包裹,
白名键抄成双引号永不命中(integrity 计数对账抓不到
引号错,靠复验 SURV 暴露)。integrity 994=994。

## app_handler 四面收口(380 轮)
#legacy/#purelane 两面 --auto 首跑:#legacy 17=7K+9B+0S、
#purelane 17=2K+14B+0S——**app_handler 四测试口径全 CLEAN**
(testclient/bodylimit/legacy/purelane,--list 四行全绿)
matcher 对带 tag 面完全生效。fast 过。

## 带 tag 面重扫(379 轮)
#tag 匹配 bug 修复后的受影响面复查:三个白名大头面
重跑 --auto——redis_client 76=45K+30B+0S、pg/_ffi 35=
6K+28B+0S、sqlite_ffi 36=35K+1B+0S,**全 0 SURV**:
历史白名与修复后 matcher 判定完全一致,修复前人工
处理无遗漏(修复前白名不生效→SURV 全量显示→逐条
验证过,无假 CLEAN)。补 378 轮遗漏的棘轮基线行提交。
fast 过。

## #tag 白名匹配 bug + app_handler 双面清零(378 轮)
**工具 bug(重大)**:#tag 面(#bodylimit)的 benign 匹配失效
——mod 含 tag 时键拼成 `mojo#tag#auto` 双井号永不命中,
带 tag 面 --auto 从未正确匹配过白名;修 matcher(剥离 tag
后再拼)。**assembly/__init__.mojo 补齐**(374 轮遗漏)。
**app_handler 两面 --auto 首跑**:test_testclient 面 17=
6K+10B、#bodylimit 面 17=2K+14B,双 0 SURV。手动逐条
验证:14 条等价 exit 0(踩坑:batch 脚本 env 替换式丢
PATH/HOME 全假 crash——subprocess 验证必须继承完整环境;
flip 方向须与 _FLIP 同向,>=→> 非 <=);218/505 被
test_body_limit 杀(交叉面口径白名)。integrity 993=993。

## 维护巡检(377 轮)
**审计发现 5 证实为误报**:versioning 两个 helper
(parse_version_header/extract_query_version)早已由
routing/__init__ 导出且有完整单测(test_api_versioning
131+);仅 286 行注释过时("未导出无调用者")——修正为
实际状态。勘察时被注释误导,教训:注释声明要与 __init__
导出清单交叉核对。状态文件 3 面全 CLEAN。fast 过。

## 第 3 刀:middleware→middlewares/pipeline(376 轮)
core/middleware.mojo → **src/nova/middlewares/pipeline.mojo**
(评估原写 nova/http,实际选 middlewares 包域——它依赖
configs 同包 + http.static,调用方 34 文件大半在 middlewares
包内)。34 import 批量改 + 5 文件 docstring + registry 1 键 +
棘轮基线行;audit 981 healthy。**新踩坑:docs/examples 教程
代码也是 API 消费方**——todo/bookmarks 两教程 17 个 .mojo +
3 个 md 同步改;docs/plans 历史档案豁免保留。受影响段
(middleware/testclient)全过;fast+full 过。

## 第 2 刀:exception→http(375 轮)
core/exception.mojo → **src/nova/http/exception.mojo**:
6 import(__init__/app/assembly/三测试)+docs/exception-
handling.md+registry 1 键+whitelist 1 键同步,audit 981
healthy;棘轮基线行同步(吸取 374 轮教训,一次到位)。
受影响三段(exception/problem_details/testclient)全过;
fast+full 过。**踩坑**:full 的 doc 门禁扫到 374 轮台账里
记录的迁移旧路径——按门禁哲学"修引用不豁免",台账行改写
为不带 src/ 前缀的相对描述。

## 第 1 刀:app_handler→assembly(374 轮)
`http/app_handler.mojo`（当时位于 src/nova/http/）→ **src/nova/assembly/**:
5 import(graceful/app/http3/两测试)+4 docstring 引用同步;
flare 直连归一为 nova.http 窗口;registry 4 键 + whitelist
7 键改路径,**audit 全绿 981 healthy**。**踩坑**:hotpath
evaluate 棘轮基线按路径登记——基线行同步后 fast 过;
docs 引用(openapi/exception-handling)漏改导致 full 的
doc 门禁 MISSING——补改后 **full 全过**。受影响段
(testclient/graceful/body_limit/problem_details)全过。

## core 解耦评估(373 轮)
审计第 4 项设计先行,报告落 **docs/plans/core-decoupling-
assessment-373.md**:core↔http 双向环由 app_handler 一文件
撑起(压 core 五模块);Request/Response 等是 flare 转发 shim
零 core 依赖;挪包全部零循环。**分刀计划**:①app_handler→
nova/assembly(3 调用方,斩环主轴)②exception→http(3 调用
方)③middleware→http(评估)④request 保留(41 文件上下文,
接受现状)。fast 过。

## 收敛收尾+白名 audit(372 轮)
**全域 --audit-whitelist 完美**:981 条全部 healthy、
0 drifted/stale/duplicate/residue——白名与源码完全同步。
371 轮遗留:pg_pure 不一致块(pass 长/fail 短)收敛为
run_case(统一长描述)+ rm 保留;ws/pg_live 两个 SKIP 判定
块(嵌套 grep SKIP)收敛为 run_case_skip helper(4 参:
tfile/skipdesc/passdesc/tlog)。3155 → 2756 行。
**graphql/types 拆分搁置**:Mojo 无扩展方法,三方法只能
薄委托,收益不抵风险。pg_pure/ws 段验证过;fast 过。

## run_tests.sh 收敛(371 轮)
审计计划第 2 项:3155 → 2763 行(-12.4%)——82 个标准
7 行样板块中 81 个(描述一致)机械替换为 run_case 三行
调用(1 个 pass/fail 描述不一致的块保留原样待人工核查);
helper 插在 log_skip 后。**--only 按段标题过滤不是文件名**;
6 个替换段验证全过(rel_mig/di/static/validation 等);Ollama
段(115)本机活着会真跑推理,裸跑全量极慢——gates 不含
run_tests.sh,验证用 --only 分段。fast 过。

## mutate.py 拆分(370 轮)
**8860 → 658 行(92.6% 数据外移)**:BENIGN_SURVIVORS(981 条)
→ tools/mutation/whitelist.py;MUTANTS(251 注册模块)
→ registry.py——ast 定界机械移动,元素数逐一对账。
**同步修两处依赖**:integrity 的 ast 解析目标改 whitelist.py;
enroll.py 路径分离(REGISTRY=registry.py 写入锚,MUTATOR=
mutate.py 逻辑加载——期间踩 MUTATE 常量一改到底导致加载
不到 auto_mutants)。**端到端验证**:integrity 981=981、
--list 状态列、static curated 3/3、static --auto 66(59K+7B
0SURV)、enroll dry-run 23 条、状态持久化 3 条。fast+full 过。

## 架构审计(369 轮)
勘察报告落 **docs/plans/architecture-audit-369.md**:core
三文件反向依赖(http 类型/middlewares)+app_handler 放错包;
三个千行热点(graphql/types 1921/tls_server 1180/migration
868);mutate.py 92.7% 是数据字面量(白名 1989+注册表 6232,
逻辑仅 ~640)可拆五模块;run_tests.sh 53 段样板可收敛 60%;
死代码极少(仅 versioning 一个休眠 helper)。优先级:
mutate.py 拆分 > run_tests.sh 收敛 > 热点拆分 > 依赖解耦。
fast 过。

## --list 状态可视化(368 轮)
**mutate.py 新增探测状态持久化**:每次探测把
{total/killed/crashed/date} 写入 .mutation_status.json;
--list 现按 module 显示 [auto: CLEAN|DIRTY:N|baseline-fail|
--] 列(CLEAN 口径 = total-killed-crashed==0,crashed 也算
死)。/tmp 历史 json 已被清理,状态从此轮起积累(fsio
CLEAN 首条;20=16K+4C+3B)。fast 过。

## 白名复核续(367 轮)
**四大白名头复核全过**:sqlite_ffi(1/36)、pg/_ffi(28/35)、
mcp/types(2/13)、http/client(17/30)——全部良性,无瘦身项。
cache/store(3 benign)同过。**events/bus 1 条新白名**:
__deinit__ best-effort 停线程(clear 未 set 幂等、running
侧析构域不可测)。integrity 981=981;fast 过。

## 白名复核轮(366 轮)
**复核发现抄录错误白名(假白名掩盖真存活)**:362 轮
redis_client 822/832 的 #cmp2 键误写 @!=(实为 @<)——
复核重跑暴露 2 条真 SURV;修正键后 76/76 清。**教训**:
integrity 只查计数不查键内容——抄录 desc 必须从 JSON 逐字
复制(此前曾从截断的 stdout 抄写)。
**async_engine --auto 面首跑(364 轮只跑 curated)——27
SURV 全在异步路径**:asyncpg+活 PG 的 SKIP 门槛在所有可达
环境都触发(PG 在 5433 无可用凭据:peer 无角色/postgres
需密码/sudo 需密码;候选 DSN 只探 5432+unix socket)——
266 at==0 侧空 userinfo 合法(手动 exit 0)——27 白名。
**tls_server/connection 复核通过**(52/34 白名条目全部
仍良性,无瘦身项)。补 async_engine 白名注释块。
integrity 980=980;fast+full 过。

## 全清单扫荡(365 轮)
**约 220 条 curated 零改动全杀**:oauth 4、graphql parser/
http 各 4、ws bus/heartbeat/room 各 4、http client 4、
core exception/request/scope 各 4、middlewares configs/
compression/ratelimit/cors/recovery/legacy_errors/headers、
pg 五子面 20(connection/_ffi/params/result/sqlstate 各 4)、
health/i18n/hash/responses 4/problem 7、url_for/csrf/jwt/
versioning/router 各 4、registry/metrics/container 各 4、
agent vendor/parallel/engine_tools/toolkit 7/multi 5/
http_state 5/http_approval 7/store/state_cell/tool 各 4、
events bus/types 4(scheduler 4)、redis_cache/sse_fanout/
sse_journal 各 4、broker 4、orm sqlite_ffi 33(32 杀+
1 benign)/engine 3/relationships 1/sqlite 3/async_engine 6、
mcp registration 5/server/resources 6、cli dev/scaffold/
options/commands/interpreter/doctor 各 4、llm streaming/
openai 3/anthropic 3/structured/extra/max_engine 各 4、
devtools types 4、testing cookies 4、serialization body 4、
observability sampler 4、security md5/sha512/sha256 各 4。
**仅 2 条 INVALID-COMPILE**(events/types 的 pat 出作用域、
toolkit 同类)——编译失败即死。**doctor 教训**:baseline 需要
mojo on PATH(run_tests.sh 自 export,探测裸 PATH 会
baseline-fail,前置 PATH 解决)。
integrity 953=953;fast gates 过。

## orm/trace/observability 大扫荡(364 轮)
**102 条零改动全杀**:orm query 全系 38(proj 4/updexec 3/
wherejoins 3/groupby 3/orderby 5/limoff 6/ops 6/bare 4/
query 4)、trace context 11(charset 5/parent 2/context 4/
native 4/tracestate 4/export 2——context 子面合计 19)、
otlp 8(auto 6 杀+2 benign;curated 4 杀)、a2a/types 4、
static 3、fsio 4、pipeline 4、migration 4、mcp dispatch/
types/sse 各 4、session 4、tasks/types 4、streaming 4、
blowfish/bcrypt_pbkdf/tables 各 4。
本轮无白名无新测试——fast gates 过。

## 小模块批量(363 轮)
**fsio 23/23、pipeline 5/5、tasks/types 4/4、streaming 6/6、
blowfish_tables 0 条零改动全清**;**dispatch 31 条首杀**:
rpm=0 不限速哨兵、client caps 负向回显(_object_has 断言)
两处真缺口实杀;129/234 白名(相等点 clamp/无 else pass)。
**mcp/types 13 条**:resource/template/prompt/property 的
可选 description/mime_type 序列化 6 处真缺口——补
test_optional_field_omission_and_inclusion 实杀 5(教训:
mime_type 默认 text/plain,空省略要显式传 "");634
n==0 span 等价白名。**session 18 条** 3 白名(cookie 形态
guard 下游 32 字节 MAC 兜底手动 exit 0;恰等前缀键 API
域不可达)。**blowfish 2 条** 1 白名(16 轮 _encipher 不在
EksBlowfish 测试域);**bcrypt_pbkdf 10 条** 5 白名
(MAX 4096/1MiB 盐边界 + 尾块 spread 不触发,联合+单独
手动 exit 0)。integrity 953=953;fast+full 过。

## redis 系五模块(362 轮)
**fanout 3/3、redis_cache 1/1 零改动全杀**;**store 12 条**
3 SURV 全在 fixed-address mmap fallback(单进程测试内首
mmap 成功早退,地址冲突不可构造)——白名;**redis_client 76
条** 45 杀+15 benign+15 SURV——命令往返/订阅确认 guard 全需
活 redis 回复(测试域仅离线协议解析+connect fd 处理)——白名。
**broker 20 条** 6 杀+14 白名(707/709/877/879/909 在
ReliableQueueWorker,测试未驱动;669/839 需断连;441/444
毫秒轮询边界;303 find 断言对分隔符不敏感;408 的 0 侧是
无限轮询语义——**reserve(0) 探测挂起,已回滚**)。
**redis_bus 15 条** 11 杀+4 白名(90/108 glob 回溯界——
unsafe_load 越界静默读垃圾字节必不匹配,手动 exit 0;293
ack 帧穿透/307 多一轮 poll 测试域不可观察)。
integrity 941=941;fast(8)+ full(11)过。

## provider-sse/http-sse 双面(361 轮)
**provider/sse 37 条首杀 12**:补 test_usage_extract_and_wire_edges
(_extract_anthropic_usage 事件分发/message_start 嵌套/裸 delta
跳过、_usage_wire 全空哨兵三 cmp、_anthropic_delta_text 空)
实杀 10;24 SURV 甄别——16 白名(usage 累计循环在 want_usage
后无 e2e 调用方/Anthropic source 循环仅活流可达/JSON 空白
容忍/trailing flush 未触发/空 merge 无害);577 手动 mutant
验证。**探测三次被打断残留 mutant 源**——psse4/7 在污染源上
误判,git checkout 还原后干净复跑。
**http/sse 16 条双轮探测**:注册单文件限制——auth+heartbeat
面(193/196/205/407/417)在 auth_heartbeat 轮杀,replay 面
(540/573/576/598×2/603)在 --test replay 轮杀;补
test_sync_sse_stream_custom_content_type 实杀 279;425×2/
485/488 白名——**16/16 清**。
integrity 905=905;fast(8)+ full(11)过。

## client/mcp-sse 探测推进(360 轮)
**client --auto 30 条首杀 10**:162 per_attempt_ms(0) 补断言、
279/331 max_backoff_ms=0 无 cap 哨兵补 backoff_cap_ms/sleep_ms
断言、286 factor=0 补断言——**发现构造器吞 0 factor**(显式
0 保持默认,直设字段才可达 cap<=0)——13 条数学等价白名(_clamp_ms
同值路径/n<1 while 自理/相等点 clip 同值/Mojo % 0 静默/重试
循环簿记)/290 外层 rng seed 概率等价——**30/30 清**。
**mcp/sse 14 条 6 SURV**:全在 next() 消费循环(测试域只有
_pop_sse_frame 纯函数,消费循环仅 e2e 弱覆盖)——pinned 白名
——**14/14 清**。integrity 879=879;fast(8)+ full(11)过。

## http 面批量推进(359 轮)
**httpdate 52/52 全杀**、**static 66/66 全杀**。
**responses 21 条首杀 18**:208 空列表 flip 等价(循环 0 次
同 "[]")白名、212 逗号分隔——杀点在 test_json_response 不在
探测文件——补 case_array_builder_comma_placement(leading-
comma)实杀、267 docstring 示例代码不可执行白名——21/21 清。
**tls_server 55 条 52 SURV**:全在 OpenSSL/FFI/内嵌 parser 面
(预算数学边界等价+端到端只在 shell 级)——**52 条 pinned 白名**
(发现 legacy 无前缀条目全局匹配危险,改 pinned 格式)。
**problem 63 条首杀 46**:243 单 error 升 detail(多 error 无
detail 键——Key not found 教训)实杀、392 逗号截断 flip 尾随
垃圾被 re-serialization 清洗等价白名(desc 引号嵌套需从 json
复制精确值)——63/63 清。
integrity 855=855;fast(8)+ full(11)过。

## http 面启动 + 探测交叉事故修复(358 轮)
**auth 2/2 全杀**。**negotiation --auto 78 条首杀 61**:
617 _lower 大写边界(#cmp1 'A')——CLI 探测 SURV 但手动
mutant+内联 build_and_run 双验证 KILLED——排查中发现
**探测交叉事故**:早前后台探测被 pkill 打断未 restore,把
659 死循环 mutant 留在源文件致 baseline 挂起——git checkout
还原后复跑,**78 条全清**(61 杀+17 benign)。教训:
**一轮只跑一个探测,中断后必须 git status/diff 核对源文件**。
integrity 801=801;fast(8)+ full(11)过。

## agent 收尾:三小面 --auto(357 轮)
**pipeline 5/5 全杀**、**vendor 7/7 全杀**。**types 3 条首杀
2**:23 _object_has 键匹配 flip——多键对象(tool_call 必带
id/type)下 flip 恒真,但无 function 键的调用会 KeyError——
补 bare-call 降级断言(空 name/args 不崩)实杀——**3/3 清**。
**agent 目录 --auto 探测全部完成**(8 模块 66+15=81 条全杀
或白名)。integrity 800=800;fast(8)+ full(11)过。

## agent 四模块条件翻转深化(356 轮)
**store --auto 6 条首杀 5**:432 无 limit 路径顺序缺断言
(ASC 全量被循环反转)——补 frame-0 头断言实杀——6/6 清。
**state_cell --auto 41 条全杀**、**toolkit 6 条全杀**。
**tool --auto 11 条首杀 6**:92 四子比较(\"false\"/\"False\"/
\"\"/junk+default=True)补 test_get_bool_string_edges 杀 4;
268 dict-vs-scalar 分发——mock LLM 加 echo 模式(回显最后
user content)+ test_as_tool_dict_args_message_path(精确
相等断言)实杀——11/11 清。**session 3 条首杀 2**:166 恰好
80 字节(guard 严格 >)——补 E*80+"; " 无省略号断言——3/3 清。
**echo 模式**:杀 dict repr 转发的唯一观察面。
integrity 800=800;fast(8)+ full(11)过。

## extra 条件翻转深化(355 轮)
**extra --auto 12 条首杀 5**:七 SURV——141 key 原样返回、
133 max_retries=0 走默认 policy 非 standard 覆盖、479 汇总
无前导分隔、573 content 优先、580 tool_calls 回落——补三 case
(test_compat_provider_key_and_policy/
test_extract_structured_paths/test_cost_ledger_summary_join)
实杀 5;583 空数组 Value[0] 非对象被 is_object 挡住等价白名;
639 重试边界——移建 _RetryProbeProvider+Person+schema 到
test_llm_extra(探测只跑注册测试文件),补
test_structured_retry_boundary(attempts==2)实杀——**12/12 清**。
**教训**:杀点必须放进被探测模块注册的测试文件。
integrity 800=800;fast(8)+ full(11)过。

## streaming/max_engine 条件翻转深化(354 轮)
**streaming --auto 6 条**:line 60 flip(while 边界)OOB
CRASHED 实杀;85 压缩时机 flip(>→>= 提前一字节)观察等价
白名——**5/6 杀清**。**max_engine --auto 7 条 6 SURV**:
全部位于 MAX-runtime 依赖面(设备配置/pipeline 缓存/finish
映射/SSE chunk 过滤,test 经 mock provider 达不到真实
pipeline)——benign 白名 6 条。
**白名脚本事故**:heredoc 转义层级错(SyntaxError)+重复展开
(6 行各触发整块重写×6)——文件级重写修复,793→799。
integrity 799=799;fast(8)+ full(11)过。

## ws/structured 条件翻转深化(353 轮)
**ws/app --auto**:1 条(line 20 CLOSE 帧分支)已在白名
(benign)——零 SURV 清。**llm/structured --auto 15 条首杀 14**:
line 421 空 errors 空头段未测——补
test_self_correct_empty_errors(空 List[ValidationError] 断言
无 Validation errors 节、Schema 仍在)——**15/15 全清**。
integrity 792=792;fast(8)+ full(11)过。

## health/otlp 条件翻转深化(352 轮)
**health --auto 5/5 全杀**(既有面已够)。**otlp --auto 8 条
首杀 5**:252 空 VERSION fallback 缺测试——补
test_sdk_version_empty_file(tmpdir+空白 VERSION,断言 1.0.0)
实杀;192/348 #cmp2 为 <→<= 边界扩张(299 仍在窗口)观察等价
白名——**顺带补 test_export_mock_299**(mock 加 status 参数)
钉死 299 drain 语义——**8/8 清**。integrity 792=792。
fast(8)+ full(11)过。

## sampler 深化 + poll 签名冲突修复(351 轮)
**sampler --auto(概率采样面)**:18 条首杀 12——SURV 集中在
_hex_digit_value 的双臂边界('9'/'a'/'f'/'A'/'F' 六向),现有
测试只覆盖数字与非 hex 错误——补 test_hex_boundary_digits
(四采样断言+a/A 同值)实杀 5;111 ratio<=0 flip 为 UInt64 恒假
观察等价白名——**17/17+1 benign 清零**。
**poll 签名冲突修复**:nova_a2a_app 编译挂(existing function
with conflicting signature)——tls_server 的 poll 二参 c_size_t
与 flare/tcp/stream 同单元声明(ui32)冲突,external_call 按名
统一——对齐 c_uint 修复。
integrity 790=790;fast(8)+ full(11)过。

## 全覆盖确认 + metrics 深化(350 轮)
**未注册面终审**:cookie/encoding/form/multipart/offload/testing
/server 均 re-export facade、wire.mojo 两行 wrapper——0 mutants
属正常,**src/nova 探测覆盖完成**。py_capi 重复注册事故
(251 轮已有 #auto+白名,1964 行重复)——删除还原,教训:注册前
先 grep 全名。**metrics --auto 深化**:3 条首杀 2——line 86
空串短路 flip(`n == 0`→`!=`)致 /metrics 空 body,补
case_handler_serves_rendered_body(TestClient 走 handler 层,
/hi 预热计数——metrics 自身被 exclude_path 排除)——
**3/3 全杀**。integrity 789=789。fast(8)+ full(11)过。

## 注册三模块 + types#auto 复测(349 轮)
**未注册面盘点**(diff src 全清单 vs --list):panel 172 行、
trace/span 93、ws/app 84——注册三模块。**探测**:panel 4 条全
benign(内嵌 JS/CSS 字面量,M Mojo 行为外)、span 1 条 benign
(docstring 示例)、ws 2 条 benign(Logger 组件名)——**全清**。
**a2a/types#auto 复测 17/17 全杀**。**白名事故**:7 条 benign
误插 MUTANTS 注册区(dict 键缺值 SyntaxError)——移入
BENIGN_SURVIVORS;白名 782→789,integrity 789=789。
fast(8)+ full(11)过。

## 多 worker 复测:SO_REUSEPORT 扩展性矩阵(348 轮)
**bench_app 接线三模式**(--workers N/--worker/单进程,
spawn_workers+master_monitor+reuse_port)。**矩阵**(GET / /
POST /batch/GET users):单进程 c64 101,768、c400 82,199;
4-worker c400 62,415/4,957/3,332——**写入正扩展**(独立内存库
零锁竞争),**只读负扩展**(同机 wrk 8 线程+5 进程挤 8 核;
Mojo 异步单进程已吃满核;c64 为连接甜点)。与旧 117,614/
3.77x 不可比(形态差异),benchmarks.md 如实记录不追平。
smoke 门过、fast(8)+ full(11)过。

## 基准刷新:bench_app 自足目标 + 5-phase 复测(347 轮)
**发现**:0.5.0 demo 迁 nova-demo(22960e0)后 benchmark.sh
phase 3-5 对精简 main.mojo 404(全部 Non-2xx)——长期漂移。
**修复**:scripts/bench_app.mojo 自足目标(users CRUD 直连
libsqlite3 FFI,WAL 内存库,每请求建连计测,批量化语义保留);
benchmark.sh phase3 lua body 误为数组改单对象、提示指向
bench_app;mojo_smoke_gate 补 -lsqlite3。
**复测(零 Non-2xx)**:GET / 101,768 QPS;single INSERT 4,870
(每请求建连+建表);batch 3,171(50 行 executemany);JSON
渲染 26,621;启动 first-answer 108ms/RSS 26.9MiB。
**可比性警告**:新形态(每请求建连)与旧池化+ORM 数据不可比,
benchmarks.md 已注明。fast(8)+ full(11)过。

## engine_loop 条件翻转探测 + 巡检补充(346 轮)
**a2a/client 重探测**(含 343 轮新代码)19 条零 SURV;
**agent/http** 15 条、**agent/http_events** 8 条零 SURV;
http/server 等为 8-9 行 re-export facade(0 mutants 正常)。
audit 清理:client line 234 stale 条目(343 轮行号漂移)删除,
白名 778→777。
**engine_loop --auto 探测(326 行核心循环)**:12 条首杀 4——
**补 4 个 run 循环 case**(test_engine_loop + mock 并行化):
tool 模式分发断言、unknown/混合批串行回退断言、no-usage 估算
断言(mock 加 --no-usage);265 主条目/281 实杀,265cmp2/244/
247 三条为 _FLIP 边界翻转观察等价(< → <= 仅 tokens==0 边界
差异,mock 与真实 provider 无 0-token 响应;len >= 0 恒真为
API 违约防御)——白名 3 条,777→782。
**探测框架认知修正**:auto flip 是边界翻转(< → <=)而非逻辑
取反——手动仿 >= 会误判;check 的 FAIL 曾打 stdout(pipe 全缓冲
abort 不刷新致探 dummy SURVIVORS——已改 stderr 无缓冲。
探测 12/12 清;integrity 782=782;fast(8)+ full(11)过。

## 巡检探测三模块 + stale 清理(345 轮)
**纯探测轮(无 SURV 无断言改动)**:a2a/client 重探测 19 条
(343 轮新代码 set_push_notification 在内)零 SURV;agent/http
15 条零 SURV(差额 1 为白名既有 BENIGN);agent/http_events
8 条零 SURV;http/server、error、cancel、headers 为 8-9 行
re-export facade(0 mutants 属正常)。
**audit 清理**:a2a/client line 234 ' or payload == ' 条目
stale(343 轮加代码行号漂移,变异体已死)——删除,白名
778→777,integrity 777=777,stale 0。
fast(8)+ full(11)过。

## a2a/http 变异探测(344 轮)
**MUTANTS 注册** a2a/http → tests/test_a2a_http.mojo(#auto 组
自动生成)。**探测**:14 mutants,首杀 13/14;唯一 SURV:
line 269 '{"registered": true}' 响应 body——注册断言只查 200
未校验 body(非 benign,wire 契约)。**补断言**:
test_a2a_http 注册响应 loads + registered:true 检查——
复跑 **14/14 killed,清零**。integrity 778=778。
fast(8)+ full(11)过。

## A2A pushNotifications webhook + run_tests 环境修复(343 轮)
**报告最后缺口 P1-6 pushNotifications 落地**:服务端
POST {path}/tasks/{id}/pushNotificationConfig 注册端点(404/400
校验)+ _a2a_fire_push 完成回调(best-effort:dead webhook 记
stderr 不阻塞任务请求)+ A2AClient.set_push_notification +
mock server 路由。
**测试**:test_a2a_http 集成(真实 webhook 回调到 Python sink
桩,轮询 /received 断言 status-update/taskId/路径)+
test_a2a_client 9 用例。json.dumps 转义教训:嵌套 JSON 的引号
在 dumps 后是 \\
 ——断言须匹配无引号片段。
**run_tests.sh 环境修复(339 轮 flaky 真相)**:二分定位——
mojo 的 std.mojoc 解析走 MODULAR_HOME(share/max/modular.cfg
package_root),非 CONDA_PREFIX;CONDA_PREFIX+有效 MODULAR_HOME
为最小工作对,空串 export 比不设更糟。修三处:MODULAR_HOME
保证与 MOJO_BIN 解耦(旧守卫被 PATH 残留 mojo 跳过)、预编译
worker 显式 export(纯赋值不达 mojo 子进程——并行 flaky 真身)、
空值不导出。test_orm 门 3 passed。
fast(8)+ full(11)过。

## Python 客户端 SDK(P2-12 落地)(342 轮)
**报告 P2-12 原文**:'经 Python interop 导出 NovaAgent 给
Python 生态调用,或提供 TS/HTTP 客户端,扩大消费面'——
Mojo→CPython 扩展产物在 mojo 1.2 无成熟通路(分发形态是
mojoc),选 HTTP 客户端形态:sdk/python/nova_agent 包
(stdlib-only,NovaAgentClient)。
**覆盖面**:run/202 ApprovalRequired 异常/approve/reject/
status/tasks + run_stream SSE 逐帧 + run_text(final 权威
优先,delta 回退)——错误通道 502 AgentError/503
AgentUnavailable/400 ValueError。
**TDD**:stub(http.server)8 用例先红后绿;真服务 wire
冒烟(mojo build 产物,发现 mojo run 不透传 -Xlinker 需
build 形态):404 错误路径解析正确(demo 服务无 agent 路由
属预期,503 路径由 stub 覆盖)。
**gates 接线**:fast 第 8 道 python-sdk(599 ms);
fast(8 道)+ full(11 道)过。

## Agent 报告升级路径核查收官(341 轮)
**research_report_nova_agent_benchmark.md(2026-08)13 项
升级路径逐项源码核查**:11 项已落地(P0 4/4 含 339 轮
templates/list、P1 埋点/streaming/Agent-as-tool/认证限流、
P2-9 toolkit、P2-10 权限模型、P2-11 会话压缩、P2-13
定位)——报告差距表述全部过时,已在其'结论'节前补
2026-12-01 进度对账表(逐项文件证据)。
**剩余真实缺口两项**:P2-12 Python SDK 导出(NovaAgent)
与 A2A pushNotifications webhook。
fast gates 过。

## 白名键全量 pinned 化 + 合并事故检测(340 轮)
**339 轮长期课落地**:白名 778 条全部迁为
`src/<module>#<desc>` 模块前缀格式——跨模块同文本对
从此在匹配层就隔离(pinned 键只查所属模块 live),
339 轮两次合并事故的结构根源根除。
**工具加固**:①audit 双格式兼容(pinned 精确/legacy 全局);
②probe BENIGN 匹配兼容双格式;③新 --check-whitelist-
integrity(ast 解析声明元素数 vs 运行时条目数,合并事故
从静默变响亮——顺手揪出历史遗留 28 条 x2 重复声明并
清理);④live 索引 desc→set(src) 精确化。
**迁移过程三次踩坑自愈**:嵌套引号字面量(repr 修复)、
两条键同行排列(按行聚合重写)、对账脚本误报(pinned
格式变化非丢失)。778 条归属:776 live 唯一归属 + 2 手工
(broker 127.0.0.1、rowvalue while,注释定性确认)。
**三重验证**:integrity 778=778 / audit 778/778 healthy
(pinned 路径) / probe BENIGN-SURVIVED 转换实测 9 条。
fast(7 道) + full(10 道) gates 过。

## P0 收官:MCP resources/templates/list 实现(339 轮)
**Agent 报告 P0-4 现状核查**(research_report_nova_agent_
benchmark.md,2026-08):P0 四项中三项已实现(structured
output/并行工具/agent 真流)——唯一剩余 templates/list
本轮补齐。
**实现**(TDD 先红后绿):①types.mojo McpResourceTemplate
struct(uriTemplate 序列化)+ 双存取器;②registration
register_resource_template + mcp_init_server 序列化;
③dispatch MCP_RESOURCES_TEMPLATES_LIST 分支 + handler;
④__init__ 导出;⑤test_mcp 两用例(集成 + store 往返)。
mcp 38/38 全绿;dispatch str 重扫 25/25 零裸 SURV。
**白名行号重定位两次事故**:①字符串 replace 把跨模块同
文本键合并(778→699,checkout 恢复);②无模块归属判定
致错配再合并(778→760)。**最终安全法**:git diff 行偏移
映射旧→新行号 + 单键 count==1 替换 + 手工精修 4 条
(registration +1 行/dispatch +4 行)——778/778 全健康。
**长期课**:白名键无模块标识,同文本对跨模块撞车——后续
白名键应带模块前缀。
**零警告门收编**:测试里 owned 返回值冗余 ^ 一处,去除。
fast(7 道) + full(10 道) gates 过。

## 终局图口径修正(338 轮)
**一致性问题**:终局图与基线行把 curated 发数与两面合计
杀灭用等号连写(3541 发 = 4118 杀 + ...)——3541 是
curated/auto 发数,4118 是 curated+str 两面合计,等号
误导。改为三行分列:255 键 3541 发 / str 1736 发 / 两面
合计 4118 杀 + 948 良性 + 56 崩溃。
**CHANGELOG 核查**:327-338 轮全部是工具/测试基建,用户
面零变化,无需条目(query.mojo `>= 0` 污染从未随版本
发布,不记条目)。

## 终局图同步 + 维护抽查(337 轮)
**终局图更新**:防线行同步 332-336 轮变化(fast 7 道/
full 10 道/周一夜三连/信号防护)。
**维护抽查**:http/static str 面全量重跑——46 杀 + 6 白名
收编,**零裸 SURVIVED**,CI 兜底链(钉 + 白名 + 审计)健康。
抽查确认 336 轮冒烟门后无新静默坏文件。

## gates 第七道:辅助 mojo 编译冒烟(336 轮)
**盲区补全**:335 轮发现 scripts/ 不在任何覆盖里——新增
scripts/mojo_smoke_gate.sh:scripts/*.mojo + deploy/
bench-repro/*.mojo + packaging/downstream-verify/*.mojo
逐一 mojo build 冒烟(-I src + python 链接 flags,不运行)。
gates fast 6→7 道(49014ms,含 7 文件编译)。
**门槛调通过程两课**:①根目录过期 nova.mojoc(1.0.0)会让
-I . 撞编译错——辅助脚本用 -I src(与测试一致);②import
nova 的脚本需 -lpython3.14 链接,与 test 二进制同 flags。
fast(7 道) + full(10 道) gates 过。

## TODO 清零确认 + 慢车道基准修复复核(335 轮)
**TODO 盘点**:src 零真实 TODO(323 轮盘点的 5 处均为
\uXXXX 字面量误报)。
**性能基线复核**:bench_slowlane.mojo 编译坏(mojo 1.2 迁移
遗留:Python.check(argv) 不收 List[String])——scripts/ 不在
gates/测试覆盖,又一个静默坏文件;改纯 Mojo 循环后跑通。
**数字健康**:offload fast p99 3.78ms(文档 2026-09-15
基线 5.50ms,更快);inline p99 240ms = 60ms×4 并发预期;
offload 4 worker 93252 req/s(基线 95392,±2% 抖动内)。
**无性能退化**。
**教训**:scripts/ 目录的辅助脚本同样需要编译冒烟——
gates 不覆盖它。
fast gates 过。

## CI 测试覆盖补全(334 轮)
**缺口发现**:CI Tests (core) 每次 push 只跑 18 个子集,
全量 161 段无任何 CI 自动执行(333 轮靠本地手动核查)。
**修复**:mutation-weekly(周一夜,已有 2.5h 预算)加
"Full test suite (161 segments)" 步——周一夜三连:
**白名审计 + 全量测试 + curated 变异**,长尾静默回归
从此每周自动把关。
**防线终局图更新**:push 时 fast gates 6 道(含 orm-smoke);
周一夜审计 + 全量测试 + curated 全量;每日 downstream
smoke;进程级 TERM/INT restore。
fast gates 过。

## 维护验证第二步:全量测试 161/161 + 信号防护(333 轮)
**全量测试核查**:pixi run test **161 过 0 败 2 跳过**——
OFFSET 回归是唯一静默残留,其余子系统无恙。orm-smoke 门
(332 轮)只护 test_orm,全量由 CI 每日兜底。
**信号防护固化**:mutate.py 探测注册 SIGTERM/SIGINT
处理器——中断时 restore backup 再退出(332 轮回归的根因
就是 timeout kill 跳过 finally;SIGKILL 无法防但 nohup
超时用 TERM)。http3 冒烟验证输出正常。
fast(3836ms,6 道) + full(201s,9 道) gates 过。

## 维护模式首战:变异残留回归揪出 + 三重防线固化(332 轮)
**回归发现**:维护验证抽查 query 主键 auto 面 →
**BASELINE-FAIL**(sqlite OFFSET 语法错)→ 定位
**src/nova/orm/query.mojo _build_update 的 `>= 0` 变异残留**
(SELECT/DELETE 均 `> 0`,UPDATE 被某次探测中断的残留 flip
污染,随 37d5db7 进入仓库)。**gates 9 道门无功能测试门,
回归漏网多轮**——test_orm 官方任务确认红,还原 `> 0` 后绿。
**三族残留扫描**:auto-str 翻转态/auto flip 翻转态/curated
规则态,247 绑定全清(唯一残留即已修复项)。扫描器两版
误报教训:desc 只含原行文本,翻转行必须用引擎 rep 或自行
应用全部算子翻转。
**三重防线固化**:①--audit-whitelist 新增 residue 段
("source IS a mutant" 检测,退出码挂钩);②gates 新增
orm-smoke 门(run_tests.sh --only test_orm.mojo,fast 从
5 道升 6 道)——**功能测试首次进 gates**;③CI 审计步已挂
(329 轮)。
**教训**:探测中断(timeout kill)可致 backup/restore 的
finally 不执行,变异残留在源码里——审计/残留扫描是唯一
自动防线;fast gates 无测试门是长期盲区,orm-smoke 是
第一个补上的测试门。
fast(3981ms,6 道) + full(218s,9 道) gates 过。

## all-ops 覆盖收官:core/fsio#auto(330 轮)
32 个 #auto 绑定键对账:31 个已在台账 all-ops 章节,
唯一遗漏 core/fsio#auto 本轮补扫。
**fsio#auto 20 发 = 16 杀 + 3 良性 + 4 崩溃类**,零裸 SURV:
4 CRASHED 全部是 `if f == 0:` 文件句柄零值守卫翻转——
空句柄进入 open/close/seek 路径直接崩溃,与 md5 padding、
router 越界族同型,**killed-equivalent 入账**。
**all-ops(auto 条件翻转)覆盖正式收官**:32/32 键全扫。
基线并入 fsio#auto:255 键 3541 发 = 4118 杀 + 948 良性
+ 56 崩溃。
fast(1731ms) + full(324s) gates 过。

## 白名审计挂进 CI + 挂账盘点(329 轮)
**CI 接线**:mutation-weekly job 在 curated suite 前加
"Audit whitelist" 步(python3 tools/mutate.py
--audit-whitelist,秒级,退出码即门)——白名漂移/陈旧
从此由每周 CI 自动把关,不再依赖人工周期复查。
**挂账盘点**:negotiation 4 条可杀候选(157#cmp1/177/
236/578)275 轮已收官(2 转杀 + 2 白名)——台账 1384 行
是旧章节文字,1390 行收官记录为准;ws/heartbeat 与
agent/store 在批 31 已清(0 发/11 杀)。**300+ 轮的全部
挂账均已清零,无遗留**。
full gates 过。

## 白名审计子命令 --audit-whitelist 固化(328 轮)
**工具落地**:mutate.py 新增 --audit-whitelist——不编译纯
源码扫描,对 254 个绑定模块同时跑 auto-str(mode=all)与
auto 两族生成器 + curated 规则 desc,与 BENIGN_SURVIVORS
778 键交叉对账;分类 HEALTHY(desc 精确匹配)/DRIFTED
(同文本对不同行,源码漂移)/STALE(文本对消失)+重复检测;
有陈旧或重复时退出码非零,可挂 CI。
**首跑结果:778 条 = 777 健康 + 1 漂移 + 0 陈旧 + 0 重复**。
唯一漂移:auto: line 595 'if join_idx < n_joins:'(orm/query
源码编辑后行号 595→593)——修正后 778/778 全健康。该条目
若不修,下次跑 query#auto 会裸 SURV 回归——**审计抓住了**
**一次真实的回归隐患**。
**开发弯路三条**:①live 集首版用 set 不支持 setdefault;
②curated desc 收集时误删 src_path 赋值,except Exception
吞 NameError 致 auto/auto-str live 全空(healthy 775→283
的假警报);③审计 v1 只扫 auto-str 族漏 auto 族(362 条
误判 stale)。教训:**吞异常的 try 必须收窄**。
白名结构澄清:BENIGN_SURVIVORS 共 778 键(416 auto-str +
362 auto/curated),curated 规则三元组第三元就是运行时
desc,叙述名即白名键。
fast(1755ms) + full(279s) gates 过。
## 基线(255 键 3541 发 curated/auto + str 1736 发 = 两面合计 4118 杀灭 + 948 良性存活 + 56 崩溃类;
白名 778 条全健康;--audit-whitelist 已挂 mutation-weekly CI)
(219 轮对账:localnow 实发 17 条按 strict-total 14 记账,996→999 修正;220 轮三键入册 +15 发 +5 杀 +10 良性)
  (app.mojo 三键为同一 6 变异集 × 3 绑定:18 次执行按发计,变异按
  唯一集计 —— 联合杀灭口径)
  (app_handler 四键为同一 13 变异集 × 4 绑定:52 次执行按发计,
  变异按唯一集计 —— 联合杀灭口径)

| 模块 | 发数 | 杀灭 | 良性 | 测试 |
|---|---|---|---|---|
| `http/static` | 3 | 3 | — | test_static |
| `core/clock` | 3 | 3 | — | test_clock |
| `core/fsio` | 4 | 4 | — | test_fsio |
| `core/mmap` | 3 | 3 | — | test_mmap |
| `security/redact` | 4 | 4 | — | test_credential_redaction |
| `security/sha256` | 4 | 4 | — | test_sha256 |
| `security/sha512` | 4 | 4 | — | test_sha512 |
| `security/md5` | 4 | 4 | — | test_md5 |
| `i18n/core` | 4 | 4 | — | test_i18n |
| `http/streaming` | 4 | 4 | — | test_streaming |
| `observability/sampler` | 4 | 4 | — | test_sampler |
| `security/headers` | 4 | 4 | — | test_middleware_config |
| `middlewares/requestid` | 4 | 4 | — | test_middlewares |
| `middlewares/legacy_errors` | 4 | 4 | — | test_middlewares |
| `orm/pyparams` | 4 | 4 | — | test_sqlite_ffi |
| `orm/pg/config` | 4 | 4 | — | test_pg_pure |
| `middlewares/recovery` | 4 | 4 | — | test_middlewares |
| `middlewares/problem` | 4 | 4 | — | test_problem_details |
| `routing/group` | 4 | 4 | — | test_url_for |
| `observability/trace/store` | 6 | 6 | — | test_trace_span |
| `cache/types` | 4 | 4 | — | test_response_cache |
| `graphql/types` | 4 | 4 | — | test_graphql |
| `agent/state_cell` | 4 | 4 | — | test_agent_state_cell |
| `agent/store` | 4 | 4 | — | test_agent_persist |
| `mcp/oauth` | 4 | 4 | — | test_mcp_oauth |
| `devtools/types` | 4 | 4 | — | test_devtools |
| `llm/extra` | 4 | 4 | — | test_llm_extra |
| `mcp/client` | 4 | 4 | — | test_mcp_client_sse |
| `observability/trace/native` | 4 | 4 | — | test_trace_span |
| `cli/doctor` | 4 | 4 | — | test_serve_doctor |
| `testing/transport` | 4 | 4 | — | test_transport_client |
| `orm/async_engine` | 6 | 6 | — | test_async_orm |
| `http/tls_server` | 4 | 4 | — | test_tls_timeouts |
| `llm/max_engine` | 4 | 4 | — | test_llm_extra |
| `mcp/server` | 4 | 4 | — | test_mcp |
| `cli/commands` | 4 | 4 | — | test_cli_unit |
| `agent/tool` | 4 | 4 | — | test_agent_as_tool |
| `http/auth` | 4 | 4 | — | test_http_auth |
| `agent/metrics` | 4 | 4 | — | test_metrics_registry |
| `validation/field` | 4 | 4 | — | test_validation |
| `utils/logging` | 4 | 4 | — | test_logging_unit |
| `core/optional_deps` | 4 | 4 | — | test_optional_deps |
| `cli/interpreter` | 4 | 4 | — | test_cli_runner |
| `mcp/wire` | 4 | 4 | — | test_mcp_client |
| `ws/room` | 4 | 4 | — | test_wsroom |
| `orm/session` | 4 | 4 | — | test_orm |
| `orm/pool_session` | 7 | 7 | — | test_pool |
| `orm/engine` | 3 | 3 | — | test_orm |
| `orm/relationships` | 1 | 1 | — | test_rel_mig |
| `agent/vendor` | 4 | 4 | — | test_agent |
| `http/sse_fanout` | 4 | 4 | — | test_sse_journal_fanout |
| `orm/pool` | 8 | 8 | — | test_pool |
| `http/sse_journal` | 4 | 4 | — | test_sse_journal |
| `agent/engine_tools` | 4 | 4 | — | test_agent_toolkit |
| `events/redis_bus` | 4 | 4 | — | test_redis_bus |
| `http/sse` | 4 | 4 | — | test_sse_replay |
| `tasks/redis_client` | 4 | 4 | — | test_redis_broker |
| `events/types` | 4 | 4 | — | test_event_bus |
| `tasks/scheduler` | 4 | 4 | — | test_task_scheduler |
| `tasks/broker` | 4 | 4 | — | test_redis_broker |
| `ws/heartbeat` | 4 | 4 | — | test_ws_heartbeat |
| `events/bus` | 4 | 4 | — | test_event_bus_cross_process |
| `cache/redis_cache` | 4 | 4 | — | test_redis_cache |
| `agent/parallel` | 4 | 4 | — | test_agent_parallel |
| `agent/session` | 4 | 4 | — | test_agent_session |
| `cache/store` | 4 | 4 | — | test_response_cache |
| `ws/bus` | 4 | 4 | — | test_wsroombus |
| `di/container` | 4 | 4 | — | test_di |
| `observability/metrics` | 4 | 4 | — | test_metrics_registry |
| `observability/registry` | 4 | 4 | — | test_metrics_registry |
| `core/scope` | 4 | 4 | — | test_session_scope |
| `core/request` | 4 | 4 | — | test_request |
| `routing/router` | 4 | 4 | — | test_router |
| `routing/versioning` | 4 | 4 | — | test_api_versioning |
| `security/jwt` | 4 | 4 | — | test_jwt |
| `validation/schema` | 9 | 9 | — | test_validation |
| `security/csrf` | 4 | 4 | — | test_csrf |
| `middlewares/cors` | 4 | 4 | — | test_cors |
| `routing/url_for` | 4 | 4 | — | test_url_for |
| `security/hash` | 4 | 4 | — | test_password_hash |
| `core/exception` | 4 | 4 | — | test_exception |
| `middlewares/ratelimit` | 4 | 4 | — | test_ratelimit |
| `http/problem` | 7 | 7 | — | test_problem_details |
| `a2a/http` | 0 | 0 | auto N/A | test_a2a_http |
| `http/responses` | 4 | 4 | — | test_responses |
| `middlewares/compression` | 4 | 4 | — | test_compression |
| `i18n/middleware` | 4 | 4 | — | test_i18n |
| `observability/health` | 4 | 4 | — | test_observability |
| `orm/pg/sqlstate` | 4 | 4 | — | test_pg_pure |
| `orm/pg/result` | 4 | 4 | — | test_pg_pure |
| `orm/pg/params` | 4 | 4 | — | test_pg_pure |
| `orm/pg/_ffi` | 4 | 4 | — | test_pg_pure |
| `orm/pg/connection` | 4 | 4 | — | test_pg_pure |
| `middlewares/configs` | 4 | 4 | — | test_middleware_config |
| `graphql/parser` | 4 | 4 | — | test_graphql |
| `security/bcrypt_pbkdf` | 4 | 4 | — | test_bcrypt_pbkdf |
| `security/blowfish` | 4 | 4 | — | test_bcrypt_pbkdf |
| `orm/query` | 4 | 4 | — | test_orm |
| `http/client` | 4 | 4 | — | test_http_client_policy |
| `observability/trace/context` | 4 | 4 | — | test_trace_span |
| `llm/provider/sse` | 4 | 4 | — | test_llm_openai_e2e |
| `llm/types` | 4 | 4 | — | test_llm_anthropic |
| `orm/migration` | 4 | 4 | — | test_migration_v2 |
| `llm/streaming` | 4 | 4 | — | test_llm_anthropic |
| `tasks/types` | 4 | 4 | — | test_background_tasks |
| `mcp/types` | 4 | 4 | — | test_mcp |
| `session/middleware` | 4 | 4 | — | test_session |
| `observability/logger` | 4 | 4 | — | test_logging_unit |
| `observability/otlp` | 4 | 4 | — | test_otlp |
| `security/blowfish_tables` | 4 | 4 | — | test_bcrypt_pbkdf |
| `mcp/sse` | 4 | 4 | — | test_mcp_client |
| `agent/pipeline` | 4 | 4 | — | test_agent_pipeline |
| `core/rand` | 3 | 3 | — | test_rand_uuid |
| `core/uuid` | 3 | 3 | — | test_rand_uuid |
| `core/json_escape` | 4 | 4 | — | test_json_escape |
| `http/httpdate` | 6 | 6 | — | test_httpdate |
| `http/negotiation` | 2 | 2 | — | test_content_negotiation |
| `http/negotiation#auto` | 68 | 54 | auto 53 杀 + 1 良性(15 白名单条目) | test_negotiation |
| `graphql/types#auto` | 56 | 56 | 零新见证:50 杀 + 6 白名维持(budget 域不可达/恒真守卫/空遍历幂等/444 实证 SIGILL 归崩溃等价) | test_graphql |
| `http/static#auto` | 54 | 51 | auto 51 杀 + 3 良性(白名单含 1 崩溃重映射) | test_static |
| `http/negotiation#auto` | 68 | 68 | 1 见证转杀(开头分号 piece 丢弃) + 14 白名(qpos 互斥不可达/clamp 幂等/截断幂等/or 臂覆盖/NUL 哨兵) | test_negotiation |
| `orm/migration#auto` | 24 | 22 | auto 22 杀 + 2 良性(1 等价 + 1 INVALID-COMPILE) | test_migration_scripts |
| `graphql/parser#auto` | 105 | 95 | auto 95 杀 + 10 良性(白名单含 2 崩溃重映射) | test_graphql |
| `orm/pg/connection#auto` | 37 | 5 | auto 5 杀 + 32 良性(FFI 守卫面,live 面覆盖) | test_pg_pure |
| `orm/pg/_ffi#auto` | 32 | 5 | auto 5 杀 + 27 良性(libpq NULL 防御等价 22 + 崩溃重映射 2) | test_pg_pure |
| `graphql/types#auto` | 56 | 50 | auto 50 杀 + 6 良性(边界恒真等价 4 + NULL 释放 no-op 1 + pop 空栈崩溃 1) | test_graphql |
| `orm/pg/result#auto` / `sqlstate#auto` / `config#auto` | 30 | 19 | result 4 杀 + 9 良性(Result 级 live 面 7 + 等价 2)、sqlstate 9 杀 + 2 良性、config 6/6 全杀 | test_pg_pure |
| `orm/pg/text#auto` / `graphql/http#auto` | 91 | 62 | text 59 杀 + 26 良性(边界转崩溃 20 + 消息收敛 3 + 单点不可达 3)、http 3 杀 + 3 良性(handler 粘合面) | test_pg_pure / test_graphql |
| `orm/sqlite_ffi#auto` | 33 | 31 | 148/151/248/251 转杀(错误消息/列名保真见证),180 死码 + 99 析构面 2 白名 | test_sqlite_ffi |
| `security/sha256` / `sha512` / `md5` / `i18n/core` / `i18n/middleware` | 55 | 42 | sha 系 2 崩溃重映射、md5 8 杀 + 2 崩溃;core 23 杀 + 8 白名;middleware 11 杀 + 1 崩溃(改绑 test_i18n.mojo 后全灭) | 各自测试文件 |
| `a2a/types` / `a2a/http` / `a2a/client` / `ws/app` | 25 | 23 | types 15 + http 3 全杀零见证;client 5 杀 + 1 等价白名(n==0 空 memcpy);ws 唯一候选是 docstring 示例(无观察面);http3 撤键(集成测试依赖外部 h3_server) | 各自测试文件 |
| `py_capi#auto` | 1 | 0 | 直接契约见证(含键 True/缺键 False/非 dict False/无 stale error);line 47 良性白名(空 dict 收敛) | test_mcp |
| `ws_server#auto` | 11 | 0 | demo 入口整键白名(全仓无引用,行为无离线面);其余 uncovered 文件零候选(main.mojo 的 workers_arg 为启动面留待 harness) | test_ws(库函数面) |
| `agent/state_cell#auto` + `#gate` | 36 | 32 | refresh 开面(骨架键仅 4 条,auto 全集 35):索引兜底扫描/撤销 repoint/未开 gate approve 三见证转杀;647 拆键绑 test_agent_approval | test_agent_state_cell + test_agent_approval |
| `cli/doctor#auto` | 28 | 20 | 双轮见证(建议分支两侧 + 计数器/PATH/边界端口);7 白名(version/mojo_bin 恒非空、PATH 解析边界、offload 需 harness)+271 崩溃等价 | test_serve_doctor |
| `routing/router#auto` | 31 | 26 | refresh 补扫:19 杀 + 7 崩溃等价;5 白名(gate(0)≡无 gate/canonical 兜底去重/防御无效分支) | test_router |
| `testing/transport#auto` | 42 | 27 | 三轮见证(hex 全字母位/状态行字段数/空头不 raise/header 大小写契约/clear_hooks 幂等);15 白名(CR 边界/chunked 边界/EOF 面/等价组合) | test_transport_client |
| `tasks/redis_client#auto` | 64 | 48 | 最大骨架债补扫:pub/sub 生命周期 + 命令 kind 守卫 + ttl0 拒绝 + BRPOPLPUSH 跨列表,两轮转杀 15+2;16 白名(fd 守卫/RESP 恶意流/ack 不可达) | test_redis_broker |
| `core/datetime#auto` | 24 | 24 | refresh 收官:零新见证 —— 12 用例套件已钉死历法/ISO 面,20 杀 + 3 白名(us 真时钟不可注入/frac_len==3 边界同值)+ 1 崩溃等价 | test_core_datetime |
| `core/fsio#auto` | 23 | 23 | enroll.py 首战:20 杀 + 3 白名(size==0 malloc(0) 非 NULL 等价 / n<chunk 双退出兜底减震) | test_fsio |
| `http/httpdate#auto` | 35 | 35 | 零新见证:28 杀 + 7 白名(字母表边界与月/星期名真实域不交 / if-elif 互补对不可达 / token 起点赋值幂等) | test_httpdate |
| `http/static#auto` | 54 | 54 | 零新见证最强套件:51 杀 + 3 白名(seek 幂等/left==0 早退不可达/index='' 目录 404 实证等价) | test_static |
| `http/negotiation` (reval) | 2 | 2 | — | test_static |
| `http/negotiation` (etag) | 9 | 9 | — | test_content_negotiation |
| `http/negotiation` (cond) | 4 | 4 | — | test_negotiation |
| `core/json_escape` (scan) | 4 | 4 | — | test_json_escape |
| `observability/registry` (global) | 4 | 4 | — | test_metrics_registry |
| `core/datetime` (localnow) | 4 | 4 | — | test_core_datetime |
| `observability/trace/native` (tracestate) | 4 | 4 | — | test_trace_span |
| `agent/state_cell` (global) | 4 | 4 | — | test_agent_state_cell |
| `graphql/http` | 4 | 4 | — | test_graphql_http |
| `cli/options` | 4 | 4 | — | test_cli_unit |
| `serialization/body` | 4 | 4 | — | test_serialization |
| `testing/cookies` | 4 | 4 | — | test_cookie_jar |
| `agent/types` | 4 | 4 | — | test_llm_extra |
| `llm/structured` | 4 | 4 | — | test_llm_structured |
| `llm/provider/anthropic` | 3 | 3 | — | test_llm_anthropic |
| `llm/provider/openai` | 3 | 3 | — | test_llm_openai_e2e |
| `app.mojo#startup` | 1 | 1 | — | test_lifecycle |
| `app.mojo#rawpost` | 1 | 1 | — | test_python_free_lane |
| `cli/scaffold` | 3 | 3 | — | test_cli_unit |
| `a2a/types` | 4 | 4 | — | test_a2a |
| `http/responses#array` | 1 | 1 | — | test_json_response |
| `observability/trace/context#bounds` | 5 | 5 | — | test_tracestate |
| `orm/query#bare` | 4 | 4 | — | test_orm |
| `orm/query#limoff` | 6 | 6 | — | test_orm |
| `orm/query#orderby` | 5 | 5 | — | test_orm |
| `orm/query#groupby` | 3 | 3 | — | test_orm |
| `orm/query#wherejoins` | 3 | 3 | — | test_orm |
| `orm/query#updexec` | 3 | 3 | — | test_orm |
| `core/datetime` | 14 | 14 | auto 12/17 + 3 良性,2 崩溃类 | test_core_datetime |
| `http/httpdate` | 13 | 13 | auto 13/20 + 7 良性 | test_httpdate |
| `orm/rowvalue` | 4 | 4 | auto 4/15 + 9 良性,2 崩溃类 | test_rowvalue |
| `orm/mysql` | 6 | 6 | auto 6/7 + 1 良性(186 离线不可达) | test_mysql_dsn |
| `datastar` | 6 | 6 | auto 6/6 | test_datastar |
| `http/app_handler` | 1 | 1 | auto,4 绑定联合 8/13 + 4 等价 + 1 崩溃 | test_testclient |
| `http/app_handler#bodylimit` | 2 | 2 | auto(杀 218/505) | test_body_limit |
| `http/app_handler#legacy` | 4 | 4 | auto(杀 593/595/597/602) | test_problem_details |
| `http/app_handler#purelane` | 1 | 1 | auto(杀 393) | test_python_free_lane |
| `core/middleware` | 0 | 0 | auto 0/2,2 崩溃类(索引恰界 OOB) | test_middleware |
| `routing/raw` | 2 | 2 | auto 2/3 + 1 良性(sp 鸽笼) | test_routing_raw |
| `gateway` | 1 | 1 | auto 1/1 | test_gateway_wsgi_asgi |
| `middlewares/logger` | 3 | 3 | auto 3/4 + 1 良性(带等价) | test_logger_fields |
| `app.mojo#lifecycle` | 0 | 0 | auto,6 唯一变异 × 3 绑定,联合 1/6 + 5 等价 | test_lifecycle |
| `app.mojo#openapi` | 0 | 0 | auto(联合口径) | test_openapi_auto |
| `app.mojo#bodylimit` | 1 | 1 | auto(杀 597 恰零限额) | test_body_limit |
| `tasks/history` | 2 | 2 | auto 2/5 + 3 良性(重试/merge/dur 等价) | test_redis_history |
| `agent/state_cell#global` | 8 | 8 | auto 4/8 + 4 良性(空串/NUL/恒等重建) | test_agent_state_cell |
| `trace/native (tracestate auto)` | 2 | 2 | auto 2/6 + 2 良性 + 2 崩溃(恰 len OOB 写) | test_trace_span |
| `core/datetime (localnow auto)` | 12 | 12 | auto 12/14 + 3 良性 + 2 崩溃 | test_core_datetime |
| `observability/registry (global auto)` | 3 | 3 | auto 3/11 + 6 良性(自补偿/鸽笼) + 2 崩溃 | test_metrics_registry |
| `core/json_escape (scan auto)` | 16 | 16 | auto 16/23 + 6 良性(路径等价/NUL/空 run) + 1 崩溃 | test_json_escape |
| `http/negotiation#cond` | 0 | 0 | auto,35 变异集 × 3 绑定,联合 20/35 + 14 等价 + 1 崩溃 | test_negotiation |
| `http/negotiation#reval` | 0 | 0 | auto(联合口径) | test_static |
| `http/negotiation#etag` | 20 | 20 | auto(联合口径,主杀灭绑定) | test_content_negotiation |
| `worker` | 1 | 1 | auto 1/5 + 4 良性(argv 入口×2/恒等钳制/监控环不可达) | test_worker_units |
| `mcp/session` | 2 | 2 | auto 2/5 + 3 良性(_now 恰界×3,不可注入) | test_mcp_sse |
| `cli/runner` | 2 | 2 | auto 2/5 + 3 良性(时序×2/钳制被二重守卫吸收) | test_cli_runner |
| `orm/migration_scripts` | 2 | 2 | auto 2/4 + 2 良性(空洞长度守卫/max 等价) | test_migration_scripts |
| `a2a/client` | 3 | 3 | auto 3/3(退化 scheme/空路径/零重试默认 backoff) | test_a2a_client |
| `orm/postgres` | 0 | 0 | auto 0/1 + 1 良性(PG lastrowid 恒 None) | test_postgres |
| `testing/client` | 0 | 0 | auto 0/1 + 1 良性(trim 下界空洞) | test_http_client_policy |
| `graceful` | 1 | 1 | auto 1/1 | test_graceful_unit |
| `concurrent` | 2 | 2 | curated 2/2(cancel 令牌忽视/池上限漂零) | test_concurrent |
| `orm/sqlite` | 3 | 3 | curated 3/3(URL 前缀/相对归一/剥离偏一) | test_async_orm_sqlite |
| `mcp/resources` | 6 | 6 | curated 6/6(三个 provider 守卫齐杀) | test_mcp |
| `agent/http` | 2 | 2 | auto 2/2(同步 202/流 approval.paused 双见证) | test_agent_hitl |
| `agent/http_events` | 1 | 1 | auto 1/2 + 1 良性(rc==2 精确窗口不可达) | test_agent_hitl |
| `agent/http_pipeline` | 1 | 1 | auto 1/1 即杀 | test_agent_pipeline |
| `orm/sqlite_ffi` | 27 | 27 | auto 27/33 + 6 良性(防御 NULL 守卫×4/死 :memory: 守卫/close(0) 无操作) | test_sqlite_ffi |
| `app#openapidocs` | 4 | 4 | curated 4/4(docs 探测/GET 过滤/spec 泄漏,第二测试绑定) | test_openapi_docs |
| `graceful` | — | — | auto 5 判暂缓(4 FFI 防御守卫白名单化 + 1 已杀) | test_graceful_unit |
| `openapi/gen#auto` | 42 | 42 | auto 42/42 + 10 良性白名单(8 等价/2 防护界) | test_openapi_auto |
| `app` | 1 | 1 | auto 1/6 + 5 良性(空 tag 下游再滤/启动关闭空洞×2/serve 路径不可达×2) | test_body_limit |
| `observability/trace/export` | 2 | 2 | curated 2/2(parentIdx 泄漏/duration 守卫) | test_trace_span |
| `agent/toolkit` | 6 | 6 | curated 6/7 + 1 编译无效(__ne__ 未派生) | test_agent_toolkit |
| `mcp/registration` | 5 | 5 | curated 5/5(handler_name 键契约) | test_mcp |
| `agent/multi` | 4 | 4 | curated 4/5 + 1 崩溃即捕获(planner 构造翻转) | test_agent_multi |
| `agent/http_state` | 5 | 5 | curated 5/6 + 1 良性(conn 缓存守卫不可达) | test_agent_hitl |
| `cli/dev` | 4 | 4 | curated 4/4(排除反转/跳过反转/新文件/或→且) | test_hot_reload |
| `agent/http_approval` | 7 | 7 | curated 7/7(三 handler 守卫/重放去重/任务行形状) | test_agent_hitl |
| `agent/agent` | 2 | 2 | curated 2/2(deny 去重/allow 精确移除) | test_agent_toolkit |
| `agent/http_pipeline` | 5 | 5 | auto 5/5(==/!= 扩面:空体/缺 input/内存命中/名单过滤) | test_agent_pipeline |
| `orm/query#proj` | 4 | 4 | — | test_orm |
| `orm/model` | 0 | 0 | auto N/A | test_orm |
| `observability/trace/context#parent` | 2 | 2 | — | test_trace_span |
| `observability/trace/context#charset` | 5 | 5 | — | test_tracestate |
| `orm/query#ops` | 6 | 6 | — | test_orm |
| `mcp/dispatch` | 4 | 4 | — | test_mcp |
| `http/template` | 6 | 6 | — | test_template |
| `orm/migration` | 5 | 5 | auto 5/6 + 1 良性 | test_migration_v2 |
| `openapi/gen` | 11 | 10 | 1 | test_openapi |
| `orm/pg/text` | 26 | 26 | — | test_pg_pure |
| `agent/engine_loop` | 5 | 5 | — | test_engine_loop |
| `core/datetime` | 9 | 9 | — | test_core_datetime |
| `core/backpressure` | 2 | 2 | — | test_routing_raw |
| `session/store` | 11 | 11 | — | test_session_store |

## 良性存活白名单(1 条,结构理由)

| 变异 | 理由 |
|---|---|
| `openapi/gen`: tail append boundary | `run_start == n` 时追加空切片,无观察差异 |
| `pg/text`: era divisor off by one | era 商不变,`doe` 行仍用原常数补偿;只跨 400 年 era 边界才发散 |
| `session/store`: capacity sweep trigger | next_at 丢 1.5x 余量只影响 sweep 频率,不改变任何最终状态 |
| `session/store`: writes 双计 | writes 只给 sweep 供拍(每 64 写),sweep 幂等,频率提前不改变任何最终状态 |

## 给维护者的提示

- 新增变异的标准动作:`--list` 核对发数、import 后逐条
  `src.count(pattern) == 1`、复杂 pattern 用程序构造 +
  `repr()` 写入工具文件(手拼多反斜杠字面量已两次翻车)。
- 变异要选**对权重敏感的输入**:`+02` 杀不死分钟权重变异,
  `+02:30` 可以。
- 白名单条目要**周期性重推**:三条"良性"已先后翻案(era/sweep 余量/writes 双计)。理由里写着"只跨 X 才发散"或"只影响频率"的,X 就是该补的测试输入;真正的良性只有"变异输出与原输出逐字节相同"这一种(如 tail append 的空切片)。复查时先找变异的可观测面 —— 它常就写在旁边函数的 docstring 里。
- SURVIVED 推演与实测矛盾时,先对变异二进制写直接探针观察
  再下结论(两次先例:std `json.loads` 宽容接受裸控制字节;
  era 补偿结构)。
- runner 的退出码语义:全 KILLED/BENIGN-SURVIVED 为 0,任何
  裸 SURVIVED 非零 —— CI job 据此报警。

## doctor 见证建设 + 磁盘满阻塞(255 轮,复扫待补)
cli/doctor refresh 开面:28 候选 r1 = 12 杀 + 15 存活 + 1 崩溃。
15 存活定性:纯函数面(_count_of/_find_on_path 的 PATH 解析)
与报告分支面(routes/port/host/workers/reuse-port/graceful 的
WARN/PASS 建议)。写综合见证 test_advice_branches_track_the_
options(11 断言):plain entry(无 reuse_port/graceful)与
REAL_ENTRY 立于每个建议分支两侧;workers==cores 的 PASS 由
报告 detail 解析 cores 后构造。三处状态断言踩坑 ——
**doctor 的状态字符串是小写 pass/fail/warn**(STATUS_* 常量),
首版大写断言全假阴。见证本地 9 用例全过,fast gates 过。
**复扫未完成 + 一场磁盘事故**:首次复扫被 timeout 杀在突变
应用期,doctor.mojo 残留 697 行删改(git checkout 还原;250 轮
强杀教训第二次应验);随后 root 916G 100% 满 —— 我 push 触发
的 CI(自托管 runner, pixi run test)正重建 Mojo 编译缓存,删
掉的 19G cache 被实时写回;等 CI 结束后磁盘回升 20G。期间
台账被磁盘满截毁(只剩本轮章节),已从 7c182a0 恢复全文并
重放本章。full gates 与 doctor 复扫留待补跑。
**遗留**:①磁盘恢复后重跑 doctor 复扫(28 发)与 full gates;
②refresh 队列:router 31/transport 42/redis_client 64。
