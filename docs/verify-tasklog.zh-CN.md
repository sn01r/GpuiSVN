# 阶段 3.1 / 4.x 实际验证步骤

本文对应以下改动的手工验证：

- **3.1 通知日志**：检出页与更新页的流式日志面板（阶段、耗时、动作计数、2000 条上限、上滚暂停跟随与「跳到最新」、取消/失败后保留条目）。
- **2.1 侧栏右键「复制仓库 URL」**（顺带复验）。
- **4.1 更新后本地 BASE 对比**：更新结果的差异直接读 `.svn/pristine` 前后两份基准文件，不混入未提交修改；新增/删除等缺基准的路径回退到 `svn diff`。
- **4.2 预取与复用**：更新完成后后台预取首个可对比文件；同一修订对的差异命中缓存后不再重新计算。
- **4.3 显示时序**：统一视图拿到差异后立即解析显示；并排视图仍为一次性加载（不做分侧并行请求）。

验证全程使用隔离数据目录 `GPUISVN_DATA_DIR`，不会读写日常使用的配置。

> **路径填写注意**：检出页的「仓库地址」「本地目录」是应用内输入框，**不会展开 shell 变量**，请粘贴下方完整绝对路径。

## 0. 准备

验证数据已生成在 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/`，重建用：

```sh
cd /Users/bjosong/projects/GpuiSVN
./scripts/verify-tasklog-setup.sh --force
```

应用需为包含本期改动的最新调试版（已编译；如改过源码请重跑）：

```sh
cd /Users/bjosong/projects/GpuiSVN
cargo build --manifest-path gpui-app/Cargo.toml
```

**用启动脚本启动**（脚本内已配好 `GPUISVN_DATA_DIR`、`PATH` 等全部环境变量）：

```sh
# 普通验证（更新日志、本地 BASE 对比、取消后的保留状态）
/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/start.sh

# 慢启动：checkout / update 前默认等待 3 秒，便于观察流式输出、上滚暂停与取消
/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/start-slow.sh

# 自定义延迟（例如 8 秒）
TASKLOG_SVN_DELAY=8 /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/start-slow.sh
```

数据概览见 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/INFO.txt`：

- 仓库 URL：`file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/repo/trunk`（r1 含 2050 个 `items/fXXXX.txt` 与 `docs/`；r2 修改 13 个文件、新增 6 个文件与新目录 `docs/new`、删除 3 个文件；仓库 HEAD 已是 r2，所以检出得到的是 r2 内容）
- `wc-update`：停在 r1 的工作副本，启动后默认打开；点「更新」即可演示更新日志与更新结果
- `wc-committer`：已提交 r2 的副本
- `checkout-target`：**当前不存在**，供检出日志演示；重测前请确认它不存在
- `bin/svn`：不延迟；`bin-slow/svn`：checkout / update 延迟 3 秒
- `app-data`：隔离配置（`last_workspace` 指向 `wc-update`）

只重测更新（把 `wc-update` 复位到 r1）：

```sh
/Users/bjosong/projects/GpuiSVN/scripts/verify-tasklog-setup.sh --reset-wc
```

只复位配置：

```sh
/Users/bjosong/projects/GpuiSVN/scripts/verify-tasklog-setup.sh --reset-config
```

---

## 3.1 通知日志

### A. 检出日志：流式输出、2000 条上限与计数

使用慢启动：

```sh
/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/start-slow.sh
```

1. 进入「检出」页，仓库地址填 `file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/repo/trunk`，本地目录填 `/Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/checkout-target`，点击检出。
2. **预期**：
   - 前 3 秒处于「进行中」，日志面板显示「等待 SVN 输出…」。
   - 随后行逐条出现，每行带 `+耗时` 前缀与动作字母（`A`）及路径；标题右侧阶段徽标为「进行中」，耗时持续增长。
   - 完成后阶段变为「完成」，右侧计数显示 `A 新增 2058`，并出现截断提示 **「显示最近 2000 / 2059」**（保留最近 2000 条，计数仍覆盖全部 2058 条动作；2059 为 SVN 输出总行数，含 `Checked out revision 2.` 一行）。
   - 列表向下滚动为完整 2000 条，最早保留的条目是 `items/f0048.txt`（seq 60，前 59 条被淘汰）。
3. **上滚暂停自动跟随 + 跳到最新**：在输出进行中（或用 `TASKLOG_SVN_DELAY=0` 时快速往上滚）把日志列表向上滚离底部，此时标题栏出现「跳到最新」按钮，新行不再强行把视图拉到底部；点击「跳到最新」恢复跟随并滚到最后一行。

> 重测检出日志前，请先删除 `checkout-target`（`rm -rf /Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/checkout-target`）。

### B. 取消后条目保留

仍用慢启动，再启动一次应用（或重建 `checkout-target` 后再检出）：

1. 点击检出，等待日志出现若干行后，点击顶栏的取消按钮（停止当前任务）。
2. **预期**：阶段徽标变为「已取消」，已出现的日志条目**仍然保留**，耗时停止增长；若在延迟阶段就取消，面板显示「已取消」且正文为「没有输出」。

### C. 更新日志：动作计数与阶段冻结

使用普通启动（`start.sh`），应用默认打开 `wc-update`（r1）：

1. 进入「更新」页，点击「立即更新」。
2. **预期**：
   - 工具条下方出现更新日志条，输出逐行展示；完成后阶段徽标为「完成」并冻结耗时。
   - 计数显示 `A 新增 7`、`D 删除 3`、`U 更新 13`（`docs/new` 目录也计 1 条 `A`；`U` 为 12 个 `items/f00XX.txt` 与 `docs/log.txt`）。
   - 总行数为 25 行，未超过 2000 上限，因此**不出现**「显示最近 …」提示。
   - 「更新结果」页签列出 23 个条目（含新增目录 `docs/new`）。
3. **取消更新**（可选）：执行 `/Users/bjosong/projects/GpuiSVN/scripts/verify-tasklog-setup.sh --reset-wc` 后用 `start-slow.sh` 启动，点击「立即更新」在 3 秒延迟内点取消，阶段变「已取消」，日志条保留。

---

## 2.1 侧栏右键「复制仓库 URL」（复验）

在侧栏对**未选中**的项目（例如 `wc-committer`）点击右键，选择「复制仓库 URL」，粘贴后应为：

```
file:///Users/bjosong/projects/GpuiSVN/.workbuddy/verify/tasklog/repo/trunk
```

---

## 4.1 更新后本地 BASE 对比

接着 3.1 的 C 小节（已更新到 r2，更新结果清单已出现）：

1. 在**更新结果**列表点击 `docs/log.txt`。
2. **预期**：差异显示 r1 → r2：
   ```diff
   -The second line stays in r1
   +r2: remote change for the update preview
   ```
   不会出现其他本地内容。
3. **验证不混入未提交修改**：任选一个本次更新修改但未被预取的文件（例如 `items/f0001.txt`，首个可对比文件是 `docs/log.txt`），先在本机用编辑器改坏它（不提交），再回到更新结果列表点击 `items/f0001.txt`。
   **预期**：差异仍是 r1 → r2，只含 `r2: updated upstream` 新增行，**不包含**你刚写入的本地内容。
4. **回退验证**：点击本次新增的 `docs/new/n00.txt`（动作 `A`，缺旧基准）或本次删除的 `items/f2047.txt`（动作 `D`，缺新基准）：
   **预期**：仍能显示差异（来自 `svn diff` 回退），新增项显示 `+r2 new file 00`，删除项显示原内容被移除。

> 基准对比依赖 `.svn/pristine` 中同时保留更新前后的副本；`svn cleanup --vacuum-pristines` 清理过旧副本后会自动回退到 `svn diff`，结果不变。

## 4.2 预取与复用

1. **预取**：`--reset-wc` 后用 `start.sh` 启动并执行「立即更新」。更新完成后立刻点击更新结果列表的**第一项**（实测为 `docs/log.txt`，排序固定在最前）。
   **预期**：差异几乎立即出现，不经历「正在计算差异…」的加载态（后台已预取并写入缓存）。
2. **复用**：先打开 `items/f0002.txt` 记下差异，切到别的条目再切回 `items/f0002.txt`，以及重复点击同一非预取条目。
   **预期**：同一修订对第二次打开立即命中缓存，不再出现加载态；缓存最多保留最近 16 条，超出后淘汰最久未使用的一条。

## 4.3 显示时序

1. 统一视图中点击任意更新结果条目：差异文本到达后立即解析显示（使用本地 BASE 对比时无需等待 `svn diff` 进程）。
2. 切换到并排视图再点击条目：并排视图仍一次性加载完整差异，不区分左右侧分别到达；这是当前 Diff 组件的能力边界，发布说明已如实写明。

---

## 预期结果速查

| 项目 | 预期 |
| --- | --- |
| 检出日志截断 | 保留 2000 条，显示「显示最近 2000 / 2059」，动作计数 `A 2058`，首条保留 `items/f0048.txt` |
| 更新日志计数 | `A 7`、`D 3`、`U 13`，共 25 行，阶段「完成」后耗时冻结 |
| 取消任务 | 阶段「已取消」，已输出条目保留 |
| 侧栏复制 URL | 得到 `file:///…/tasklog/repo/trunk` |
| 本地 BASE 对比 | 差异为更新前后基准，不含本地未提交修改 |
| 预取 / 缓存 | 首个可对比文件更新后直接可看；重复打开同一修订对不再加载 |
