#!/usr/bin/env bash
# 阶段 1（1.1–1.4）验证数据准备脚本。
# 生成：本地 SVN 仓库、主工作副本（修改 / 删除 / 新增且大小确定）、
#       被锁的半成品工作副本（1.2）、慢检出包装与启动脚本（1.1）、隔离的应用数据目录（1.3 / 1.4）。
#
# 用法：
#   scripts/verify-phase1-setup.sh                 全量生成（目录须不存在或为空）
#   scripts/verify-phase1-setup.sh --force         清空后重建
#   scripts/verify-phase1-setup.sh --reset-locked  只重建 locked-wc 的锁定场景
#   scripts/verify-phase1-setup.sh --reset-config  只把隔离配置复位（工作副本指向 wc-main）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFY_ROOT="$ROOT/.workbuddy/verify/phase1"
REPO_DIR="$VERIFY_ROOT/repo"
URL="file://$REPO_DIR/trunk"
BIN="$ROOT/gpui-app/target/debug/GpuiSVN"

usage() {
  sed -n '2,11p' "$0"
}

FORCE=0
RESET_LOCKED=0
RESET_CONFIG=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --reset-locked) RESET_LOCKED=1 ;;
    --reset-config) RESET_CONFIG=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$arg" >&2; usage; exit 1 ;;
  esac
done

for tool in svn svnadmin sqlite3 python3; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "缺少 $tool 命令，请先安装（例如 brew install subversion）" >&2
    exit 1
  }
done

REAL_SVN="$(command -v svn)"

# 生成一份 svn 包装：仅对 checkout 子命令按 PHASE1_CHECKOUT_DELAY 延迟，
# 其它子命令原样透传。普通目录默认 0 秒，慢检出目录（bin-slow）默认 135 秒。
write_wrapper() {
  local dir="$1" default_delay="$2"
  mkdir -p "$VERIFY_ROOT/$dir"
  cat > "$VERIFY_ROOT/$dir/svn" <<EOF
#!/bin/sh
# 验证用 svn 包装：仅对 checkout 子命令延迟，其它子命令原样透传。
REAL_SVN="$REAL_SVN"
DELAY="\${PHASE1_CHECKOUT_DELAY:-$default_delay}"
sub=""
for arg in "\$@"; do
  case "\$arg" in
    -*) ;;
    *) sub="\$arg"; break ;;
  esac
done
if [ "\$sub" = "checkout" ] && [ -n "\$DELAY" ] && [ "\$DELAY" != "0" ]; then
  sleep "\$DELAY"
fi
exec "\$REAL_SVN" "\$@"
EOF
  chmod +x "$VERIFY_ROOT/$dir/svn"
}

write_wrappers() {
  write_wrapper bin 0
  write_wrapper bin-slow 135
}

write_launchers() {
  cat > "$VERIFY_ROOT/start.sh" <<EOF
#!/bin/sh
# 普通启动（1.2 / 1.3 / 1.4）：隔离数据目录，svn 包装不做检出延迟。
VERIFY="$VERIFY_ROOT"
BIN="$BIN"
[ -x "\$BIN" ] || { echo "缺少 \$BIN，请先执行：cargo build --manifest-path $ROOT/gpui-app/Cargo.toml" >&2; exit 1; }
exec env GPUISVN_DATA_DIR="\$VERIFY/app-data" PATH="\$VERIFY/bin:\$PATH" "\$BIN" "\$@"
EOF
  cat > "$VERIFY_ROOT/start-slow.sh" <<EOF
#!/bin/sh
# 慢检出启动（1.1）：checkout 默认延迟 135 秒（超过原 120 秒上限）；
# 冒烟时可用 PHASE1_CHECKOUT_DELAY=5 $VERIFY_ROOT/start-slow.sh 缩短等待。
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
wc = f"{verify}/wc-main"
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

write_notes() {
  local status_output
  status_output="$(cd "$VERIFY_ROOT/wc-main" && "$REAL_SVN" status 2>&1 || true)"
  cat > "$VERIFY_ROOT/INFO.txt" <<EOF
阶段 1 验证数据（生成于 $(date '+%Y-%m-%d %H:%M:%S')）
==================================================

仓库 URL： $URL
主工作副本：$VERIFY_ROOT/wc-main      （r2；含修改/删除/新增，验证 1.3 / 1.4）
提交者副本：$VERIFY_ROOT/wc-committer （r3 已提交，供主副本的「更新」页预览）
锁定副本：  $VERIFY_ROOT/locked-wc    （已有同 URL 的工作副本、缺 docs/readme.txt、.svn/wc.db 被锁，验证 1.2）
普通包装：  $VERIFY_ROOT/bin/svn      （checkout 不延迟）
慢检出包装：$VERIFY_ROOT/bin-slow/svn （checkout 默认延迟 135 秒，可用 PHASE1_CHECKOUT_DELAY 覆盖）
应用数据：  $VERIFY_ROOT/app-data     （启动脚本已设 GPUISVN_DATA_DIR 指向它）

启动脚本（推荐，已配好全部环境变量）：
  普通验证（1.2 / 1.3 / 1.4）：  $VERIFY_ROOT/start.sh
  慢检出（1.1，延迟 135 秒）：   $VERIFY_ROOT/start-slow.sh
  短延迟冒烟（例：5 秒）：        PHASE1_CHECKOUT_DELAY=5 $VERIFY_ROOT/start-slow.sh

注意：检出页的「仓库地址」「本地目录」必须粘贴下面的完整绝对路径。
应用界面不会展开 \$VERIFY 这类 shell 变量：例如填 \$VERIFY/slow-checkout 会按字面
在当前工作目录下另建一个名为 \$VERIFY 的目录，既不会走慢包装，也不是预期位置。

主工作副本预期状态（svn status）：
$status_output

提交页预期文件大小：
  changelog.txt（修改）          123 B          tooltip：123 字节
  docs/readme.txt（修改）        900 B          tooltip：900 字节
  docs/old-file.txt（删除）      不显示大小
  assets/medium.bin（修改）      1.5 KB         tooltip：1536 字节（精确 1536）
  assets/big-new.bin（新增）     2.5 MB         tooltip：2621440 字节（精确 2621440）
目录行（docs、assets）不显示大小。

锁定场景（1.2）：
  检出 URL = $URL
  本地目录 = $VERIFY_ROOT/locked-wc
  预期首次检出失败并出现锁面板；清理后重试检出成功，docs/readme.txt 被恢复。
  需要重测时运行：$ROOT/scripts/verify-phase1-setup.sh --reset-locked

完整步骤见：$ROOT/docs/verify-phase1.zh-CN.md
EOF
}

reset_locked() {
  [ -d "$REPO_DIR" ] || { echo "仓库不存在：$REPO_DIR，请先执行 --force 全量准备" >&2; exit 1; }
  rm -rf "$VERIFY_ROOT/locked-wc"
  svn checkout -q "$URL" "$VERIFY_ROOT/locked-wc"
  rm -f "$VERIFY_ROOT/locked-wc/docs/readme.txt"
  # 在 wc.db 的 WC_LOCK 表插入根目录锁，模拟检出中断留下的锁定状态。
  sqlite3 "$VERIFY_ROOT/locked-wc/.svn/wc.db" \
    "INSERT INTO WC_LOCK (wc_id, local_dir_relpath, locked_levels) SELECT id, '', -1 FROM WCROOT;"
  echo "已重置锁定场景：$VERIFY_ROOT/locked-wc（缺 docs/readme.txt，且工作副本已锁定）"
}

if [ "$RESET_LOCKED" = 1 ]; then
  reset_locked
  exit 0
fi

if [ "$RESET_CONFIG" = 1 ]; then
  write_config
  echo "已复位隔离配置：$VERIFY_ROOT/app-data/gpui-config.json（last_workspace = wc-main）"
  exit 0
fi

# 仅允许清理本脚本自己的固定目录。
case "$VERIFY_ROOT" in
  "$ROOT"/.workbuddy/verify/phase1) ;;
  *) echo "拒绝操作非常规目录：$VERIFY_ROOT" >&2; exit 1 ;;
esac

if [ -e "$VERIFY_ROOT" ] && [ "$FORCE" != 1 ]; then
  if [ -n "$(ls -A "$VERIFY_ROOT" 2>/dev/null || true)" ]; then
    echo "目录非空：$VERIFY_ROOT" >&2
    echo "重建请用：scripts/verify-phase1-setup.sh --force；只重置锁场景请用 --reset-locked" >&2
    exit 1
  fi
fi
if [ "$FORCE" = 1 ]; then
  rm -rf "$VERIFY_ROOT"
fi
mkdir -p "$VERIFY_ROOT"

echo "== 创建仓库基线（r1 建 trunk，r2 提交文件）"
svnadmin create "$REPO_DIR"
svn mkdir -q -m "verify: create trunk" "file://$REPO_DIR/trunk"

STAGE="$VERIFY_ROOT/.stage"
svn checkout -q "file://$REPO_DIR/trunk" "$STAGE"
mkdir -p "$STAGE/docs" "$STAGE/assets" "$STAGE/notes"
python3 - "$STAGE" <<'PY'
import pathlib, sys
stage = pathlib.Path(sys.argv[1])
(stage / "changelog.txt").write_text("phase-1 verification baseline\n", encoding="utf-8")
(stage / "docs/readme.txt").write_text(
    "".join(f"line {i:02d}: baseline text for diff\n" for i in range(1, 21)),
    encoding="utf-8",
)
(stage / "docs/old-file.txt").write_text("deleted in the main working copy\n", encoding="utf-8")
(stage / "assets/medium.bin").write_bytes(bytes((i * 7 + 3) % 256 for i in range(2048)))
(stage / "notes/update-demo.txt").write_text("update demo baseline\n", encoding="utf-8")
PY
svn add -q "$STAGE/docs" "$STAGE/assets" "$STAGE/notes" "$STAGE/changelog.txt"
svn commit -q -m "verify: baseline (r2)" "$STAGE"
rm -rf "$STAGE"

echo "== 检出主工作副本（r2）与提交者副本"
svn checkout -q "$URL" "$VERIFY_ROOT/wc-main"
svn checkout -q "$URL" "$VERIFY_ROOT/wc-committer"

echo "== 提交 r3，供主工作副本的更新页预览"
python3 - "$VERIFY_ROOT/wc-committer/notes/update-demo.txt" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
path.write_text(
    "update demo baseline\nr3: changed by wc-committer for the update preview\n",
    encoding="utf-8",
)
PY
svn commit -q -m "verify: update demo (r3)" "$VERIFY_ROOT/wc-committer"

echo "== 在主工作副本制造本地修改 / 删除 / 新增（大小确定）"
python3 - "$VERIFY_ROOT/wc-main" <<'PY'
import pathlib, sys
wc = pathlib.Path(sys.argv[1])

readme = b"phase-1 modified readme line\n"
readme = (readme * (900 // len(readme) + 1))[:900]
assert len(readme) == 900
(wc / "docs/readme.txt").write_bytes(readme)

changelog = b"phase-1 verification local change (123 bytes)\n"
changelog = (changelog * 4)[:123]
assert len(changelog) == 123
(wc / "changelog.txt").write_bytes(changelog)

(wc / "assets/medium.bin").write_bytes(bytes((i * 11 + 5) % 256 for i in range(1536)))
(wc / "assets/big-new.bin").write_bytes(bytes((i * 13 + 1) % 256 for i in range(2621440)))
PY
svn delete -q "$VERIFY_ROOT/wc-main/docs/old-file.txt"
svn add -q "$VERIFY_ROOT/wc-main/assets/big-new.bin"

echo "== 构造被锁的半成品工作副本"
reset_locked

echo "== 写入包装脚本、启动脚本、应用配置与 INFO.txt"
write_wrappers
write_launchers
write_config
write_notes

"$VERIFY_ROOT/bin/svn" --version --quiet >/dev/null || {
  echo "包装脚本自检失败" >&2
  exit 1
}

echo
echo "验证数据已生成：$VERIFY_ROOT"
echo "普通启动（1.2–1.4）：$VERIFY_ROOT/start.sh"
echo "慢检出（1.1，135 秒）：$VERIFY_ROOT/start-slow.sh"
echo "步骤说明：$ROOT/docs/verify-phase1.zh-CN.md"
