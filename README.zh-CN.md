# tern-tmr

[English](README.md) | 简体中文

TMR 多仓工作区面板插件，面向 [Tern](https://tern.stencil.so)，专注于 TMR 本身：文件打开和 diff 展示都使用 Tern 的原生能力。

## 状态（update / rebase、链接 Git block）

- Tern 块 `tmr`（kind 为 `tern-tmr.tmr`）：从启动目录向上查找最近的 `tmr.yml` 并展示其中的仓库（TMR 模式）。没有 manifest 时退化为单个 Git 仓库或普通目录（Files 模式）。
- 命令面板命令 **Open TMR**（`plugin.tern-tmr.open`）：在聚焦 pane 旁打开面板。如果窗口中已经打开同一工作区的 TMR 面板，则聚焦已有面板。
- 扫描 Git 和 SVN checkout 状态：分支/版本、tracking、ahead/behind、变更文件、行数统计、二进制或仅属性变更的文件、未跟踪文件以及各仓库的错误。
- 基于 Tern 的 `split` 元素和 `tern.ui.diff` 构建原生三栏布局（仓库 / 文件 / diff）：
  - 跨仓库或单个仓库的 **All changes** / **Branch changes**。
  - 按仓库切换 **Working tree** / **Branch** 范围。Branch 范围会把分支与配置的 `revision`（已 fetch 的远程跟踪引用）或其 upstream 比较，不会执行 fetch。
  - 选中文件后会在右侧 pane 预览，界面样式仿照 Tern 原生 Git block diff：文件图标、路径和 `+N -M` 统计、**Diff** / **Source** 标签、inline/split 视图切换、强调色 `@@` hunk 头、着色行以及缺失侧的斜线填充。**Open file**（或回车）会在 Tern 原生 file block 中打开文件，关闭按钮让右侧 pane 回到仓库详情。预览只在自己的 pane 内滚动。列表里的文件路径是可选中文本，点击路径会预览其 diff 而不是离开面板。预览打开时，`i` / `s` / `o` 分别切换 Inline / Split / Source，`x` 关闭预览。
  - **Git block** / `open-git` / `close-git` / `toggle-git`：把 Tern 原生 Git block 链接到 TMR 面板，而不是打开独立 pane。点击按钮会复用或聚焦这个链接的 block；它打开时按钮变为 **Close Git block**，再次点击会关闭它。选择另一个仓库会在原地重定向同一个 Git pane；TMR 刷新以及 update/rebase/branch 操作也会刷新它，关闭 TMR block 时会一并关闭它。tab 中已存在同一仓库的 Git block 时会被接管。
- update、rebase 和分支切换：
  - **Update** / **Update all** / **Update in scope**：Git fetch + fast-forward 当前 upstream；SVN update（不含 externals）；嵌套 TMR checkout 保护；逐仓库进度和结果报告。
  - **Rebase** / **Rebase all** / **Rebase in scope**：同一配置分支做 update；其他分支会 fetch 配置分支并 rebase 到它（没有 manifest 时 rebase 到自身 upstream）；跳过 dirty/detached checkout；冲突时停止并给出 continue/abort 提示。
  - 交互式历史、分支切换和提交查看由链接的原生 **Git block** 负责（graph、branches、commit details 和 diffs）；原来占满区域的分支选择器已移除，因为它重复了这套 UI。`tmr branches` / `tmr switch` 仍保留给脚本使用。
  - 结果会显示在面板内的报告中，包含各仓库的状态和详情。
- `tmr` CLI 通过 Tern 插件数据目录里的 JSON 请求/响应队列提供脚本化控制。

计划：交互细节打磨和边界情况处理。

## 安装（开发）

```sh
tern plugin link /path/to/tern-tmr
tern plugin list
```

Tern 插件 `tern-tmr` 从包根目录链接。

## CLI

CLI 需要 Node.js：

```sh
tmr open [<dir>]          # open or focus the TMR panel beside the focused pane
tmr state                 # JSON snapshot: repos, files, selection, diff, report, git block
tmr refresh               # re-read workspace + repository status
tmr wait                  # wait for scans, branch loads or operations to finish
tmr scope all|current     # repository scope (TMR mode)
tmr select <target>       # all-changes, branch-changes, or a repo (name/path/index)
tmr changes working|branch
                          # switch file list between working tree and branch changes
tmr mode inline|split|source
                          # switch the file preview mode (diff / split / source)
tmr close-preview         # close the preview and show repository details
tmr diff <path>           # select a file and return its native diff patch
tmr open-file <path>      # open a file in Tern's default file block
tmr open-git [<repo>]     # open or focus the TMR panel's linked native Git block
tmr close-git [<repo>]    # close the TMR panel's linked Git block
tmr toggle-git [<repo>]   # open or close the linked Git block
tmr update [<repo>|all|scope]
                          # update Git/SVN checkouts (no target = current scope)
tmr rebase [<repo>|all|scope]
                          # rebase Git checkouts (no target = current scope)
tmr branches [<repo>]     # list local and remote-tracking branches
tmr switch <branch> [<repo>]
                          # switch to a local branch or track a remote one
tmr ping                  # check that the host half is listening
```

每个命令都会打印一个 JSON 对象，类似 `tern ctl`。选项：`--window KEY`（用于 `open`）、`--timeout MS`、`--pane ID`（打开多个 TMR block 时指定一个）。

示例：

```sh
node bin/tmr.mjs open /path/to/workspace
node bin/tmr.mjs wait
node bin/tmr.mjs state
node bin/tmr.mjs diff path/to/file.txt
node bin/tmr.mjs open-git my-repo
node bin/tmr.mjs update my-repo
node bin/tmr.mjs rebase my-repo
```

### CLI 如何访问 Tern

Tern 内置命令族（`tern ctl git ...`）不对插件开放，所以 CLI 在 `<state>/plugin-data/tern-tmr/cli/` 下写入 JSON 请求文件：

- `open/`：由插件的 **window half** 轮询，因为在一个 tab 中打开 block 需要窗口 `cx`（`cx:new_block`）。
- `requests/`：除 `open` 外的其他所有命令使用，由插件的 **host half** 轮询（运行在 session daemon worker 中，Tern 窗口在后台时也能继续工作）。
- `responses/`：由任一半写入回答；CLI 读取并删除。

数据目录解析与 Tern 的 state 目录一致：Windows 为 `%LOCALAPPDATA%\Tern`，macOS 为 `~/Library/Application Support/Tern`，Linux 为 `$XDG_STATE_HOME/tern`（默认 `~/.local/state/tern`），或者设置 `TERN_CONFIG_DIR` 时的对应目录。
