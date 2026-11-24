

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
强杀教训第二次应验);随后 root 916G 100% 满(可用 0-400M) ——
我 push 触发的 CI(自托管 runner, pixi run test)正在重建
Mojo 编译缓存,删掉的 19G cache 被实时写回;等 CI 结束后
磁盘回升至 20G 可用。full gates 与 doctor 复扫留待补跑。
**遗留**:①磁盘恢复后重跑 doctor 复扫(28 发)与 full gates;
②refresh 队列:router 31/transport 42/redis_client 64。
