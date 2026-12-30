#!/usr/bin/env bash
# 阶段 3.1 / 4.x 手动验证数据准备脚本（通知日志 + 更新后本地 BASE 对比）。
# 生成：本地 SVN 仓库（r1 含 2050 个小文件、r2 修改/新增/删除若干文件）、
#       停在 r1 的待更新工作副本 wc-update、带延迟的 svn 包装与启动脚本、
#       隔离的应用数据目录。
#
# 用法：
#   scripts/verify-tasklog-setup.sh               全量生成（目录须不存在或为空）
#   scripts/verify-tasklog-setup.sh --force       清空后重建
#   scripts/verify-tasklog-setup.sh --reset-wc    只把 wc-update 复位到 r1（重测更新日志）
#   scripts/verify-tasklog-setup.sh --reset-config 只复位隔离配置
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFY_ROOT="$ROOT/.workbuddy/verify/tasklog"
REPO_DIR="$VERIFY_ROOT/repo"
URL="file://$REPO_DIR/trunk"
BIN="$ROOT/gpui-app/target/debug/GpuiSVN"

usage() {
  sed -n '2,13p' "$0"
}

FORCE=0
RESET_WC=0
RESET_CONFIG=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --reset-wc) RESET_WC=1 ;;
    --reset-config) RESET_CONFIG=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$arg" >&2; usage; exit 1 ;;
  esac
done

for tool in svn svnadmin python3; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "缺少 $tool 命令，请先安装（例如 brew install subversion）" >&2
    exit 1
  }
done
REAL_SVN="$(command -v svn)"

write_wrapper() {
  local dir="$1" default_delay="$2"
  mkdir -p "$VERIFY_ROOT/$dir"
  cat > "$VERIFY_ROOT/$dir/svn" <<EOF
#!/bin/sh
# 验证用 svn 包装：仅对 checkout / update 子命令延迟，其它子命令原样透传。
REAL_SVN="$REAL_SVN"
DELAY="\${TASKLOG_SVN_DELAY:-$default_delay}"
sub=""
for arg in "\$@"; do
  case "\$arg" in
    -*) ;;
    *) sub="\$arg"; break ;;
  esac
done
if { [ "\$sub" = "checkout" ] || [ "\$sub" = "update" ]; } && [ -n "\$DELAY" ] && [ "\$DELAY" != "0" ]; then
  sleep "\$DELAY"
fi
exec "\$REAL_SVN" "\$@"
EOF
  chmod +x "$VERIFY_ROOT/$dir/svn"
}

write_launchers() {
  cat > "$VERIFY_ROOT/start.sh" <<EOF
#!/bin/sh
# 普通启动：隔离数据目录，svn 包装不做延迟。
VERIFY="$VERIFY_ROOT"
BIN="$BIN"
[ -x "\$BIN" ] || { echo "缺少 \$BIN，请先执行：cargo build --manifest-path $ROOT/gpui-app/Cargo.toml" >&2; exit 1; }
exec env GPUISVN_DATA_DIR="\$VERIFY/app-data" PATH="\$VERIFY/bin:\$PATH" "\$BIN" "\$@"
EOF
  cat > "$VERIFY_ROOT/start-slow.sh" <<EOF
#!/bin/sh
# 慢启动：checkout / update 前默认等待 3 秒，便于观察流式日志、暂停跟随与取消。
# 可用 TASKLOG_SVN_DELAY=8 $VERIFY_ROOT/start-slow.sh 延长等待。
VERIFY="$VERIFY_ROOT"
BIN="$BIN"
[ -x "\$BIN" ] || { echo "缺少 \$BIN，请先执行：cargo build --manifest-path $ROOT/gpui-app/Cargo.toml" >&2; exit 1; }
exec env GPUISVN_DATA_DIR="\$VERIFY/app-data" PATH="\$VERIFY/bin-slow:\$PATH" "\$BIN" "\$@"
EOF
  chmod +x "$VERIFY_ROOT/start.sh" "$VERIFY_ROOT/start-slow.sh"
}

write_config() {
  mkdir -p "$VERIFY_ROOT/app-data"
  python3 - "$VERIFY_ROOT/app-data/gpui-config.json" "$VERIFY_ROOT" <<'PY'
import json, sys
path, verify = sys.argv[1], sys.argv[2]
wc = f"{verify}/wc-update"
config = {
    "recent_workspaces": [wc],
    "last_workspace": wc,
    "theme": "auto",
    "language": "zh-CN",
    "default_diff_view": "unified",
    "svn_executable": "",
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

checkout_r1() {
  rm -rf "$VERIFY_ROOT/wc-update"
  "$REAL_SVN" checkout -q -r 1 "$URL" "$VERIFY_ROOT/wc-update"
}

reset_wc() {
  [ -d "$REPO_DIR" ] || { echo "仓库不存在：$REPO_DIR，请先执行 --force 全量准备" >&2; exit 1; }
  checkout_r1
  echo "已复位待更新副本：$VERIFY_ROOT/wc-update（r1，可重测更新日志与更新结果）"
}

if [ "$RESET_WC" = 1 ]; then
  reset_wc
  exit 0
fi
if [ "$RESET_CONFIG" = 1 ]; then
  write_config
  echo "已复位隔离配置：$VERIFY_ROOT/app-data/gpui-config.json（last_workspace = wc-update）"
  exit 0
fi

# 仅允许清理本脚本自己的固定目录。
case "$VERIFY_ROOT" in
  "$ROOT"/.workbuddy/verify/tasklog) ;;
  *) echo "拒绝操作非常规目录：$VERIFY_ROOT" >&2; exit 1 ;;
esac
if [ -e "$VERIFY_ROOT" ] && [ "$FORCE" != 1 ]; then
  if [ -n "$(ls -A "$VERIFY_ROOT" 2>/dev/null || true)" ]; then
    echo "目录非空：$VERIFY_ROOT" >&2
    echo "重建请用：scripts/verify-tasklog-setup.sh --force；只复位待更新副本请用 --reset-wc" >&2
    exit 1
  fi
fi
if [ "$FORCE" = 1 ]; then
  rm -rf "$VERIFY_ROOT"
fi
mkdir -p "$VERIFY_ROOT"

echo "== 创建仓库 r1（2050 个小文件 + docs）"
svnadmin create "$REPO_DIR"
STAGE="$VERIFY_ROOT/.stage"
mkdir -p "$STAGE/items" "$STAGE/docs"
python3 - "$STAGE" <<'PY'
import pathlib, sys
stage = pathlib.Path(sys.argv[1])
for index in range(2050):
    (stage / "items" / f"f{index:04d}.txt").write_text(
        f"r1 item {index:04d}\n", encoding="utf-8"
    )
(stage / "docs" / "log.txt").write_text(
    "log line 1\nThe second line stays in r1\nlog line 3\n", encoding="utf-8"
)
(stage / "docs" / "keep.txt").write_text("unchanged across r1 and r2\n", encoding="utf-8")
PY
"$REAL_SVN" import -q -m "verify: baseline with 2050 files (r1)" "$STAGE" "$URL"
rm -rf "$STAGE"

echo "== 检出待更新副本（r1，用于更新日志）与提交者副本"
"$REAL_SVN" checkout -q -r 1 "$URL" "$VERIFY_ROOT/wc-update"
"$REAL_SVN" checkout -q "$URL" "$VERIFY_ROOT/wc-committer"

echo "== 提交 r2（修改 13、新增 6、删除 3）"
python3 - "$VERIFY_ROOT/wc-committer" <<'PY'
import pathlib, sys
wc = pathlib.Path(sys.argv[1])
for index in range(12):
    path = wc / "items" / f"f{index:04d}.txt"
    path.write_text(path.read_text(encoding="utf-8") + "r2: updated upstream\n", encoding="utf-8")
(wc / "docs" / "log.txt").write_text(
    "log line 1\nr2: remote change for the update preview\nlog line 3\n",
    encoding="utf-8",
)
(wc / "docs" / "new").mkdir(exist_ok=True)
for index in range(6):
    (wc / "docs" / "new" / f"n{index:02d}.txt").write_text(
        f"r2 new file {index:02d}\n", encoding="utf-8"
    )
PY
"$REAL_SVN" add -q "$VERIFY_ROOT/wc-committer/docs/new"
for index in 2047 2048 2049; do
  "$REAL_SVN" delete -q "$(printf '%s/items/f%04d.txt' "$VERIFY_ROOT/wc-committer" "$index")"
done
"$REAL_SVN" commit -q -m "verify: update demo (r2)" "$VERIFY_ROOT/wc-committer"

echo "== 统计检出与更新输出（在探针上真实执行后删除）"
# 检出按仓库当前 HEAD（r2）统计，与用户在检出页实际得到的结果一致。
CO_OUT="$VERIFY_ROOT/.checkout-output.txt"
PROBE_CO="$VERIFY_ROOT/.probe-checkout"
"$REAL_SVN" checkout "$URL" "$PROBE_CO" > "$CO_OUT"
rm -rf "$PROBE_CO"
PROBE="$VERIFY_ROOT/.probe-update"
cp -R "$VERIFY_ROOT/wc-update" "$PROBE"
"$REAL_SVN" update "$PROBE" > "$VERIFY_ROOT/.update-output.txt"
rm -rf "$PROBE"
python3 - "$CO_OUT" "$VERIFY_ROOT/.update-output.txt" "$VERIFY_ROOT" <<'PY'
import pathlib, sys
co = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
up = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
verify = pathlib.Path(sys.argv[3])
def summarize(text):
    raw = text.splitlines()
    lines = [line for line in raw if line.strip()]
    actions = [line for line in lines if len(line) >= 6 and line[0] in "ADUCGERB" and line[4] == " " and any(c in "ADUCGER" for c in line[:4])]
    counts = {}
    for line in actions:
        letter = next(c for c in line[:4] if c in "ADUCGER")
        counts[letter] = counts.get(letter, 0) + 1
    return len(actions), sum(counts.values()), counts, len(raw)
co_actions, _, co_counts, co_lines = summarize(co)
up_actions, _, up_counts, up_lines = summarize(up)
def display(counts):
    return "、".join(f"{key} {value}" for key, value in sorted(counts.items()))
(verify / ".stats.txt").write_text(
    f"CO_ACTIONS={co_actions}\nCO_LINES={co_lines}\nCO_COUNTS='{display(co_counts)}'\n"
    f"UP_ACTIONS={up_actions}\nUP_LINES={up_lines}\nUP_COUNTS='{display(up_counts)}'\n",
    encoding="utf-8",
)
PY
. "$VERIFY_ROOT/.stats.txt"
rm -f "$CO_OUT" "$VERIFY_ROOT/.update-output.txt" "$VERIFY_ROOT/.stats.txt"

echo "== 写入包装脚本、启动脚本、应用配置与 INFO.txt"
write_wrapper bin 0
write_wrapper bin-slow 3
write_launchers
write_config
cat > "$VERIFY_ROOT/INFO.txt" <<EOF
阶段 3.1 / 4.x 验证数据（生成于 $(date '+%Y-%m-%d %H:%M:%S')）
==================================================

仓库 URL： $URL
待更新副本：$VERIFY_ROOT/wc-update （r1，2050 个 items 文件 + docs；打开「更新」页即可演示更新日志与本地 BASE 对比）
提交者副本：$VERIFY_ROOT/wc-committer（r2 已提交：修改 13、新增 6、删除 3）
检出目标：  $VERIFY_ROOT/checkout-target（当前不存在，供检出日志演示；每次重测前请先确认它不存在）
普通包装：  $VERIFY_ROOT/bin/svn      （checkout / update 不延迟）
慢包装：    $VERIFY_ROOT/bin-slow/svn （checkout / update 默认延迟 3 秒，可用 TASKLOG_SVN_DELAY 覆盖）
应用数据：  $VERIFY_ROOT/app-data     （启动脚本已设 GPUISVN_DATA_DIR 指向它，last_workspace = wc-update）

启动脚本（已配好全部环境变量）：
  普通验证：$VERIFY_ROOT/start.sh
  慢启动（观察流式输出 / 暂停跟随 / 取消）：$VERIFY_ROOT/start-slow.sh
  自定义延迟：TASKLOG_SVN_DELAY=8 $VERIFY_ROOT/start-slow.sh

预期结果（由真实 SVN 输出统计）：
  检出 checkout-target（仓库 HEAD = r2）：文件动作 ${CO_ACTIONS} 条（${CO_COUNTS}），输出共 ${CO_LINES} 行
    → 超过 2000 条上限：面板保留最近 2000 条并显示「显示最近 2000 / ${CO_LINES}」，
      动作计数仍按全部 ${CO_ACTIONS} 条累计。
  更新 wc-update（r1 → r2）：文件动作 ${UP_ACTIONS} 条（${UP_COUNTS}），输出共 ${UP_LINES} 行
    → 动作计数应显示 U/D/A 与上述一致；更新结果清单应列出 ${UP_ACTIONS} 个条目（含新增目录 docs/new）。

重测：
  只重测更新：$ROOT/scripts/verify-tasklog-setup.sh --reset-wc
  全量重建：  $ROOT/scripts/verify-tasklog-setup.sh --force
  复位配置：  $ROOT/scripts/verify-tasklog-setup.sh --reset-config

注意：检出页的「仓库地址」「本地目录」必须粘贴完整绝对路径，应用不会展开 shell 变量。
仓库地址：$URL
本地目录：$VERIFY_ROOT/checkout-target

完整步骤见：$ROOT/docs/verify-tasklog.zh-CN.md
EOF

"$VERIFY_ROOT/bin/svn" --version --quiet >/dev/null || { echo "包装脚本自检失败" >&2; exit 1; }

echo
echo "验证数据已生成：$VERIFY_ROOT"
echo "普通启动：$VERIFY_ROOT/start.sh"
echo "慢启动：  $VERIFY_ROOT/start-slow.sh"
echo "步骤说明：$ROOT/docs/verify-tasklog.zh-CN.md"
