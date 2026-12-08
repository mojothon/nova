#!/usr/bin/env bash
# 从 pixi.lock(lock v7)生成依赖清单 DEPENDENCIES.md(SBOM 样式,OWASP 供应链透明)
# 用法:bash scripts/gen_sbom.sh
set -euo pipefail
cd "$(dirname "$0")/.."
LOCK="pixi.lock"
# 第二个参数可覆盖输出路径（供 check_sbom_sync.sh 生成到临时文件做比对）。
OUT="${2:-DEPENDENCIES.md}"
if [ ! -f "$LOCK" ]; then
  echo "ERROR: $LOCK not found (run pixi install first)" >&2
  exit 1
fi
python3 - "$LOCK" "$OUT" <<'PY'
import os, re, sys
lock, out = sys.argv[1], sys.argv[2]
txt = open(lock).read()
pkgs = []
# conda 包:environments.default.packages 段下的 "      - conda: <url>"
for m in re.finditer(r'^      - conda: (\S+)$', txt, re.M):
    url = m.group(1)
    fname = url.rstrip('/').split('/')[-1]
    stem = fname[:-6] if fname.endswith('.conda') else (
        fname[:-8] if fname.endswith('.tar.bz2') else fname)
    # name-version-build:version 以数字开头且不含 '-';build 为最后一段
    mm = re.match(r'^(?P<name>.+)-(?P<version>\d[\w.]*)-(?P<build>[^-]+)$', stem)
    if not mm:
        continue
    # channel:URL 中 linux-64 前一段(conda-forge / mojo-force / modular-community / max / max-nightly)
    parts = url.rstrip('/').split('/')
    channel = '-'
    for i, p in enumerate(parts):
        if p in ('linux-64', 'noarch') and i > 0:
            channel = parts[i - 1]
            break
    pkgs.append(('conda', mm.group('name'), mm.group('version'), mm.group('build'), channel))
# pypi 包(如有):"      - pypi: <url>"
for m in re.finditer(r'^      - pypi: (\S+)$', txt, re.M):
    url = m.group(1)
    fname = url.rstrip('/').split('/')[-1]
    mm = re.match(r'^(?P<name>.+)-(?P<version>\d[\w.]*)$', fname)
    if mm:
        pkgs.append(('pypi', mm.group('name'), mm.group('version'), '-', 'pypi'))
pkgs.sort(key=lambda x: (x[1].lower(), x[2]))
# 保留旧文件中的手动维护段落(如「## CVE 审计流程」):只重建自动头部与表格,
# 不整体覆盖——覆盖写会丢失 DEPENDENCIES.md 顶部人工维护内容(0.13.0 回归)。
manual = []
if os.path.exists(out):
    old_lines = open(out, encoding='utf-8').read().split('\n')
    # 手动段起始:第一个 '## ' 标题(自动头部只用 '# ' 单级标题,无 '## ')
    start = next((i for i, l in enumerate(old_lines) if l.startswith('## ')), None)
    if start is not None:
        # 手动段结束:表格表头 '| 包 |' 之前
        end = next((i for i in range(start, len(old_lines))
                    if old_lines[i].startswith('| 包 |')), None)
        if end is not None:
            manual = old_lines[start:end]
            # 去掉段尾空行,统一由下方拼装补一个空行
            while manual and manual[-1] == '':
                manual.pop()
lines = [
    '# 依赖清单 (DEPENDENCIES)',
    '',
    f'本清单由 `scripts/gen_sbom.sh` 从 `pixi.lock`(lock v7)自动生成,共 {len(pkgs)} 个依赖包。',
    '依赖的精确版本与构建均锁定于 `pixi.lock`;CVE 审计以本清单 + 上游 channel 公告为准。',
    '',
]
if manual:
    lines += manual
    lines.append('')
lines += [
    '| 包 | 版本 | build | 类型 | channel |',
    '|---|---|---|---|---|',
]
for kind, name, version, build, channel in pkgs:
    lines.append(f'| {name} | {version} | {build} | {kind} | {channel} |')
with open(out, 'w') as f:
    f.write('\n'.join(lines) + '\n')
print(f'{len(pkgs)} packages -> {out}')
PY
