# 阶段 1（1.1–1.4）实际验证步骤

本文对应以下四处改动的手工验证：检出取消 120 秒固定超时、检出遇锁提供清理入口、默认对比视图、提交列表显示本地文件大小。

验证全程使用隔离数据目录 `GPUISVN_DATA_DIR`，不会读写日常使用的 `~/Library/Application Support/GpuiSVN` 配置。

> **路径填写注意**：检出页的「仓库地址」「本地目录」是应用内输入框，**不会展开 shell 变量**。
> 下文给出的都是可直接粘贴的完整绝对路径；不要填 `$VERIFY/...` 这类写法，否则会在启动目录下按字面创建名为 `$VERIFY` 的目录，既走不到慢包装，也不是预期位置。

## 0. 准备

验证数据已生成在 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/`，重建用：

```sh
cd /Users/bjosong/projects/GpuiSVN
./scripts/verify-phase1-setup.sh --force
```

应用需为包含本期改动的最新调试版（已编译；如改过源码请重跑）：

```sh
cd /Users/bjosong/projects/GpuiSVN
cargo build --manifest-path gpui-app/Cargo.toml
```

**用启动脚本启动**（脚本内已配好 `GPUISVN_DATA_DIR`、`PATH` 等全部环境变量，避免漏设）：

```sh
# 普通验证（1.2 / 1.3 / 1.4，以及 1.1 的中止回归）
/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start.sh

# 慢检出（1.1）：checkout 前默认等待 135 秒，超过原 120 秒上限
/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start-slow.sh

# 短延迟冒烟（例：5 秒，仅确认流程和延迟生效）
PHASE1_CHECKOUT_DELAY=5 /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start-slow.sh
```

不要用 `/Applications/GpuiSVN.app`（旧版本，不含本期改动），也不要绕过启动脚本直接运行二进制。

数据概览见 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/INFO.txt`：

- 仓库 URL：`file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/repo/trunk`（r1 建 trunk，r2 提交基线文件，r3 由 `wc-committer` 提交更新演示）
- `wc-main`：主工作副本（r2），含修改 / 删除 / 新增，供 1.3、1.4
- `locked-wc`：已有同 URL 工作副本、缺少 `docs/readme.txt`、`.svn/wc.db` 已加锁，供 1.2
- `bin/svn`：普通包装（checkout 不延迟）；`bin-slow/svn`：慢包装（checkout 默认延迟 135 秒）
- `app-data`：隔离配置（`last_workspace` 指向 `wc-main`，`default_diff_view` 初始为 `unified`）

每组验证前可先重跑 `--force` 回到初始态（重建约 1 秒）；1.2 只需重置锁场景时用：

```sh
/Users/bjosong/projects/GpuiSVN/scripts/verify-phase1-setup.sh --reset-locked
```

---

## 1.1 取消检出固定 120 秒超时

**步骤**

1. 关闭已打开的验证用应用窗口，执行：

   ```sh
   /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start-slow.sh
   ```

2. 左侧「添加远程副本」进入检出页，**粘贴完整绝对路径**：
   - 仓库地址：`file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/repo/trunk`
   - 本地目录：`/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/slow-checkout`
3. 点击「开始检出」，期间不要操作；延迟发生在 `svn checkout` 启动前，所以 `slow-checkout` 目录会晚约 135 秒才出现。
4. 等待约 135 秒。

**预期**

- 按钮文字变为「检出中…」，全程没有超时错误；旧逻辑会在 120 秒报超时失败。
- 约 135 秒后检出完成，底部提示 `Checked out revision 3.`，页面自动切到「工作区」并打开 `slow-checkout`。
- `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/slow-checkout/docs/readme.txt` 存在。
- 若 120 秒左右就失败并提示超时，说明 1.1 未生效。
- 只想先看流程是否跑通，可用 `PHASE1_CHECKOUT_DELAY=5 /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start-slow.sh`、目录填 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/slow-checkout-smoke` 做 5 秒冒烟；只有 135 秒那次能证明突破了 120 秒上限。
- 若点击后**秒完成**：先确认「本地目录」填的是上面的完整绝对路径（不是 `$VERIFY/...`），并且是通过 `start-slow.sh` 启动的。

**中止回归**（新开一次 `start-slow.sh`，或另起进程）

1. 检出页填同一 URL，本地目录填 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/slow-abort`，点击「开始检出」。
2. 2–3 秒内点击「中止」。

**预期**

- 立即回到空闲状态：按钮恢复「开始检出」，底部提示「已取消：检出」，无错误残留。
- `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/slow-abort` 没有被创建。
- 说明：包装脚本此时正在 `sleep`，应用中止会杀掉脚本；`sleep` 子进程可能在后台自行结束，但不会再执行 `svn`，属验证脚本的正常现象。

> 1.1 结束后 `last_workspace` 会变成 `slow-checkout`，继续做 1.2–1.4 前建议执行一次 `scripts/verify-phase1-setup.sh --force` 复位。

---

## 1.2 检出遇锁提供 Cleanup / Retry

**步骤**

1. 若刚跑完 1.1，先执行 `/Users/bjosong/projects/GpuiSVN/scripts/verify-phase1-setup.sh --force` 复位；确认 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/locked-wc/docs/readme.txt` **不存在**。
2. 用普通启动脚本启动应用：

   ```sh
   /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/start.sh
   ```

3. 进入左侧「添加远程副本」检出页：
   - 仓库地址：`file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/repo/trunk`
   - 本地目录：`/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/locked-wc`
4. 点击「开始检出」。

**预期（首次检出）**

- 显示红色错误块，内容含 `svn: E155004` 与 `Working copy ... locked`。
- 错误块下方出现面板：标题「目标目录被工作副本锁占用」，说明「先清理锁定，再按当前填写的参数重新检出。」，带「清理工作副本」「重试检出」两个按钮。
- 不弹出凭据 / 证书浮层。
- `locked-wc/docs/readme.txt` 仍缺失。

5. 点击「清理工作副本」。

**预期（清理）**

- 面板消失，底部提示「清理完成，可以重新检出」；不会自动开始检出。
- 输入框中的地址与目录保持不变。
- 注：`svn cleanup` 很快，「清理中…」按钮文案可能一闪而过，不作为通过条件。

6. 点击表单里的「开始检出」。

**预期（重试）**

- 检出成功，底部提示 `Checked out revision 3.`，自动切到工作区并打开 `locked-wc`。
- `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/locked-wc/docs/readme.txt` 已被恢复（对应底层输出 `Restored '.../docs/readme.txt'`）。

**可选子项**

- 锁定状态下不点清理、直接点「重试检出」：仍报锁错误，面板保留（`docs/readme.txt` 仍缺失）。
- 清理失败提示：锁定时先在终端执行 `chmod -R a-w '/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/locked-wc/.svn'`，再点「清理工作副本」；面板底部出现红色 `清理失败：<svn 报错>`。随后执行 `chmod -R u+w '/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/locked-wc/.svn'`，再点「清理工作副本」应成功。
- 非锁错误不误判：URL 填 `file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/repo/does-not-exist`、目录填 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/not-a-repo`，开始检出后**不应**出现「目标目录被工作副本锁占用」面板（是否弹出连接提示属既有逻辑，不影响本项结论）。

**重测锁场景**

```sh
/Users/bjosong/projects/GpuiSVN/scripts/verify-phase1-setup.sh --reset-locked
```

---

## 1.3 默认对比视图

数据初始配置为 `"default_diff_view": "unified"`。

**步骤与预期**

1. 用 `.../start.sh` 启动，确认自动打开 `wc-main` 工作区；点击列表中的 `docs/readme.txt`。
   - 右侧差异应为单栏「行内」显示（非左右并排）。
2. 点击右上角设置（齿轮）→「外观」卡片 →「默认对比视图」一行点「并排」。
   - 立即生效：回到「工作区」后选中 `docs/readme.txt`，差异变为左右两栏并排。
3. 打开 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/app-data/gpui-config.json`，确认 `"default_diff_view": "split"`。
4. 完全退出应用（Cmd+Q）并重新执行 `.../start.sh`：
   - 启动后选中 `docs/readme.txt`，差异直接为并排（无需再设置）。
5. 更新页验证：点顶部「更新」，应看到来自 `wc-committer` 的 r3 变更 `notes/update-demo.txt`；预览该文件差异，应为并排。
6. 日志页（可选）：点顶部「日志」，加载后选中 r3「verify: update demo (r3)」的 `notes/update-demo.txt` 查看差异，应为并排。若日志页需先更新才展示文件差异，跳过此子项，以第 1–5 步为准。
7. 页内临时切换不回写：在工作区把差异视图切回「行内」，重新读取 `gpui-config.json`，应仍为 `"split"`；重启后又默认并排（符合“各页可临时切换”）。
8. 再在设置里点「行内」：工作区立即变单栏，`gpui-config.json` 变为 `"unified"`，重启后默认行内。

> 若后续操作把当前工作副本切到了别的目录，左侧选中 `wc-main` 即可。

---

## 1.4 提交列表显示本地文件大小

**步骤**

1. 用 `.../start.sh` 启动，确保当前工作副本是 `wc-main`。
2. 点顶部「提交」进入提交页，初始树为：`assets`、`docs` 两个目录行，以及根目录文件 `changelog.txt`。
3. 展开 `docs` 与 `assets` 两个目录。

**预期**

| 行 | 状态 | 行最右侧大小 | 悬停提示（tooltip） |
| --- | --- | --- | --- |
| `changelog.txt` | M | `123 B` | `123 字节` |
| `docs/readme.txt` | M | `900 B` | `900 字节` |
| `docs/old-file.txt` | D | 不显示大小 | — |
| `assets/medium.bin` | M | `1.5 KB` | `1536 字节` |
| `assets/big-new.bin` | A | `2.5 MB` | `2621440 字节` |
| `assets`、`docs` 目录行 | — | 不显示大小 | — |

**补充检查**

- 悬停在大小文字上 1 秒左右出现 tooltip；中文界面为「N 字节」。
- 点击大小文字本身不会勾选/取消该行；点击行其它区域才切换勾选。
- 大小来自工作副本磁盘上的本地文件：`docs/old-file.txt` 已删除，因此无大小属预期。

对照校验（终端）：

```sh
cd /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/wc-main
wc -c changelog.txt docs/readme.txt assets/medium.bin assets/big-new.bin
# 123 / 900 / 1536 / 2621440
```

---

## 收尾

- 正常退出应用。
- 验证数据都位于 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/phase1/`，不影响日常配置；不需要时 `rm -rf` 该目录即可，之后可用脚本重新生成。
- 若隔离配置被弄乱（如 `last_workspace` 指向不存在的目录），执行 `scripts/verify-phase1-setup.sh --reset-config` 复位。
- 任一项不通过时记录：操作步骤、界面文案/截图、`INFO.txt` 及 `gpui-config.json` 当前内容。
