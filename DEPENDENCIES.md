# 依赖清单 (DEPENDENCIES)

本清单由 `scripts/gen_sbom.sh` 从 `pixi.lock`(lock v7)自动生成,共 96 个依赖包。
依赖的精确版本与构建均锁定于 `pixi.lock`;CVE 审计以本清单 + 上游 channel 公告为准。

## CVE 审计流程

依赖安全审计以本清单与 `pixi.lock` 为唯一事实来源,按以下入口、节奏与策略执行:

- **审计入口**:①本清单——`scripts/gen_sbom.sh` 重新生成(`bash scripts/gen_sbom.sh`,脚本直接写文件、不重定向 stdout),核对表格头部依赖总数与新增/移除项;②上游 channel 安全公告——conda-forge 公告、MAX/Modular 公告、mojo-force 频道自产包(nova/flare/json,由仓库安全流程覆盖,见 `SECURITY.md`);③OSV 批量查询(`osv.dev`,按包名与锁定版本检索公开 CVE)。
- **审计节奏**:每次版本发布前必查;上游出现与本清单锁定版本相关的 CVE 公告时即时响应;无事件时至少每月例行一次(与 `docs/support.md` 安全更新承诺对齐)。
- **升级策略**:优先在锁定区间内升级受影响包至修复版(`pixi.toml` 定义区间,`pixi install` 更新 `pixi.lock`);升级后必须通过全量测试(`pixi run test`,78 节)与零警告门禁方可合入;无法升级的受影响包按 `SECURITY.md` 流程评估缓解措施并留档。
- **审计记录**:每次审计的结论(时间/涉及包/CVE/处置)登记于 CHANGELOG 对应版本条目,随发布对外可见。

| 包 | 版本 | build | 类型 | channel |
|---|---|---|---|---|
| _openmp_mutex | 4.5 | 20_gnu | conda | conda-forge |
| _python_abi3_support | 1.0 | hd8ed1ab_3 | conda | conda-forge |
| bcrypt | 5.0.0 | py314h7e8cd81_3 | conda | conda-forge |
| brotli | 1.2.1 | h505cf86_0 | conda | conda-forge |
| brotli-bin | 1.2.1 | h9908984_0 | conda | conda-forge |
| bzip2 | 1.0.8 | hda65f42_10 | conda | conda-forge |
| ca-certificates | 2026.10.23 | hbd8a1cb_0 | conda | conda-forge |
| click | 8.5.0 | pyh5ded981_0 | conda | conda-forge |
| cpython | 3.14.10 | py314hd8ed1ab_100 | conda | conda-forge |
| cyrus-sasl | 2.1.28 | hac629b4_1 | conda | conda-forge |
| exceptiongroup | 1.3.1 | pyhd8ed1ab_0 | conda | conda-forge |
| flare | 0.4.2 | hb0f4dca_0 | conda | mojo-force |
| h2 | 4.4.1 | pyhcf101f3_0 | conda | conda-forge |
| hpack | 4.2.0 | pyhd8ed1ab_0 | conda | conda-forge |
| hyperframe | 6.1.0 | pyhd8ed1ab_0 | conda | conda-forge |
| icu | 78.3 | py310h44b86e0_2 | conda | conda-forge |
| importlib-metadata | 10.0.0 | pyh5ded981_0 | conda | conda-forge |
| jinja2 | 3.1.6 | pyhcf101f3_1 | conda | conda-forge |
| json | 0.2.1 | hb0f4dca_0 | conda | mojo-force |
| jupyter_client | 8.6.3 | pyhd8ed1ab_1 | conda | conda-forge |
| jupyter_core | 5.9.1 | pyhc90fa1f_0 | conda | conda-forge |
| keyutils | 1.6.3 | h7cc23a3_1 | conda | conda-forge |
| krb5 | 1.22.2 | hbc21106_2 | conda | conda-forge |
| ld_impl_linux-64 | 2.46.1 | default_hbd61a6d_103 | conda | conda-forge |
| libblas | 3.11.0 | 12_h4a7cf45_openblas | conda | conda-forge |
| libbrotlicommon | 1.2.1 | h39a168f_0 | conda | conda-forge |
| libbrotlidec | 1.2.1 | ha411449_0 | conda | conda-forge |
| libbrotlienc | 1.2.1 | h018ffa1_0 | conda | conda-forge |
| libcblas | 3.11.0 | 12_h0358290_openblas | conda | conda-forge |
| libedit | 3.1.20260512 | pl5321h373387f_0 | conda | conda-forge |
| libexpat | 2.9.0 | hd2095e1_0 | conda | conda-forge |
| libffi | 3.5.2 | h3435931_0 | conda | conda-forge |
| libgcc | 16.2.0 | ha9f2e26_7 | conda | conda-forge |
| libgfortran | 16.2.0 | h69a702a_7 | conda | conda-forge |
| libgfortran5 | 16.2.0 | h6b99dfc_7 | conda | conda-forge |
| libgomp | 16.2.0 | he0feb66_7 | conda | conda-forge |
| liblapack | 3.11.0 | 12_h47877c9_openblas | conda | conda-forge |
| liblzma | 5.8.3 | hb03c661_1 | conda | conda-forge |
| libmpdec | 4.0.0 | hb03c661_2 | conda | conda-forge |
| libntlm | 1.8 | hb9d3cd8_0 | conda | conda-forge |
| libopenblas | 0.3.34 | pthreads_hf13c14d_2 | conda | conda-forge |
| libpq | 18.6 | h3883810_3 | conda | conda-forge |
| libsodium | 1.0.22 | hebe6cf0_3 | conda | conda-forge |
| libsqlite | 3.54.1 | h13e7031_0 | conda | conda-forge |
| libstdcxx | 16.2.0 | h934c35e_7 | conda | conda-forge |
| libuuid | 2.42.4 | hcfc3c73_0 | conda | conda-forge |
| libxcrypt | 4.4.38 | h280c20c_0 | conda | conda-forge |
| libzlib | 1.3.2 | h25fd6f3_3 | conda | conda-forge |
| markdown-it-py | 4.2.0 | pyhd8ed1ab_0 | conda | conda-forge |
| markupsafe | 3.0.4 | py314h93e9acf_4 | conda | conda-forge |
| max | 26.7.0 | 3.14release | conda | max |
| max-core | 26.7.0 | release | conda | max |
| mblack | 26.7.0 | release | conda | max |
| mdurl | 0.1.2 | pyhd8ed1ab_1 | conda | conda-forge |
| mojo | 1.2.0 | release | conda | max |
| mojo-compiler | 1.2.0 | release | conda | max |
| mojo-python | 1.2.0 | release | conda | max |
| msgspec | 0.22.0 | py314h89acca1_0 | conda | conda-forge |
| mypy_extensions | 1.1.0 | pyha770c72_0 | conda | conda-forge |
| mysql-common | 9.7.4 | hf28f99e_0 | conda | conda-forge |
| mysql-connector-python | 9.7.0 | py314hed024ac_2 | conda | conda-forge |
| mysql-libs | 9.7.4 | h94ef061_0 | conda | conda-forge |
| ncurses | 6.6 | hdb14827_1 | conda | conda-forge |
| numpy | 2.5.4 | py314hd3a7d6b_0 | conda | conda-forge |
| openldap | 2.6.13 | hbde042b_0 | conda | conda-forge |
| openssl | 3.6.5 | h781a0a9_0 | conda | conda-forge |
| packaging | 26.3 | pyhc364b38_0 | conda | conda-forge |
| pathspec | 1.1.1 | pyhd8ed1ab_0 | conda | conda-forge |
| platformdirs | 4.14.5 | pyh5ded981_0 | conda | conda-forge |
| psutil | 7.2.2 | py314hfe1a184_3 | conda | conda-forge |
| psycopg2 | 2.9.13 | py314hce6ae18_0 | conda | conda-forge |
| pygments | 2.21.0 | pyhcf101f3_0 | conda | conda-forge |
| python | 3.14.0 | h32b2ec7_103_cp314 | conda | conda-forge |
| python-dateutil | 4.0.0 | pyh5ded981_0 | conda | conda-forge |
| python-gil | 3.14.10 | h4df99d1_100 | conda | conda-forge |
| python-tzdata | 2026.6 | pyh5ded981_0 | conda | conda-forge |
| python_abi | 3.14 | 9_cp314 | conda | conda-forge |
| pyyaml | 6.0.3 | py314h19d427c_3 | conda | conda-forge |
| pyzmq | 27.3.0 | py312h8a5ba0d_0 | conda | conda-forge |
| readline | 8.3 | hd6e31c0_1 | conda | conda-forge |
| redis-server | 8.10.2 | h89b2107_1 | conda | conda-forge |
| rich | 15.0.0 | pyhcf101f3_0 | conda | conda-forge |
| taskgroup | 0.2.2 | pyhd8ed1ab_0 | conda | conda-forge |
| tk | 8.6.13 | noxft_h1df4ec4_4 | conda | conda-forge |
| tomli | 2.5.0 | pyh5ded981_0 | conda | conda-forge |
| tornado | 6.5.10 | py314h89acca1_0 | conda | conda-forge |
| traitlets | 5.16.1 | pyhcf101f3_0 | conda | conda-forge |
| typing-extensions | 4.16.0 | h69aa097_0 | conda | conda-forge |
| typing_extensions | 4.16.0 | pyhcf101f3_0 | conda | conda-forge |
| tzdata | 2026e | h5d301ff_0 | conda | conda-forge |
| watchdog | 6.0.0 | py314h9e666f3_4 | conda | conda-forge |
| yaml | 0.2.5 | hebe6cf0_3 | conda | conda-forge |
| zeromq | 4.3.5 | h901266b_12 | conda | conda-forge |
| zipp | 4.1.2 | pyh5ded981_0 | conda | conda-forge |
| zlib | 1.3.2 | h25fd6f3_3 | conda | conda-forge |
| zstd | 1.5.7 | hb78ec9c_7 | conda | conda-forge |
