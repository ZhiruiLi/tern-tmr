# tern-tmr

TMR multi-repo workspace panel for [Tern](https://tern.stencil.so). It is the
Tern counterpart of the `tmr` mod in [herdr-tmr](https://github.com/ZhiruiLi/herdr-tmr),
focused on TMR itself: files are opened and diffs are shown with Tern's native
features.

## Status (update / rebase, linked Git block)

- Tern block `tmr` (kind `tern-tmr.tmr`): finds the nearest `tmr.yml` upward
  from the launch directory and shows the repositories (TMR mode). Without a
  manifest it falls back to a single Git repository or a plain folder (Files
  mode).
- Palette command **Open TMR** (`plugin.tern-tmr.open`): opens the panel beside
  the focused pane. If a TMR panel for the same workspace is already open in
  the window, it is focused instead.
- Status scanning for Git and SVN checkouts: branch/revision, tracking,
  ahead/behind, changed files, line statistics, binary/property-only files,
  untracked files and per-repository errors.
- Three-pane native layout (repositories / files / diff) built with Tern's
  `split` element and `tern.ui.diff`:
  - **All changes** / **Branch changes** across repositories, or one repository.
  - Per-repository **Working tree** / **Branch** scope. Branch scope compares
    the branch against the configured `revision` (fetched remote-tracking
    ref) or its upstream, without fetching.
  - Selecting a file previews it in the right pane with mode buttons:
    **Inline** (unified diff), **Split** (side-by-side diff) and **Source**
    (highlighted original file). The preview mirrors Tern's native Git block
    diff: path/stats header, accent hunk headers, tinted rows and hatched
    missing sides. **Open file** (or double Enter) still opens the file in
    Tern's native file block, and **Close** returns the right pane to
    repository details. The preview scrolls inside its own pane. File paths in
    the list are selectable text, so clicking one previews its diff instead of
    leaving the panel. While a preview is open, keys `i` / `s` / `o` switch
    Inline / Split / Source and `x` closes it.
  - **Git block** / `open-git` / `close-git` / `toggle-git`: links Tern's native
    Git block to the TMR panel instead of opening independent panes. Clicking the
    button reuses or focuses the linked block, switches to **Close Git block**
    while it is open, and closes it on the next click. Selecting another
    repository retargets the same Git pane in place; TMR refreshes and
    update/rebase/branch operations refresh it, and closing the TMR block closes
    it too. An existing Git block for the same repository in the tab is adopted.
- Update, rebase and branch switching:
  - **Update** / **Update all** / **Update in scope**: Git fetch + fast-forward
    the current upstream, SVN update without externals, nested TMR checkout
    protection, per-repository progress and result report.
  - **Rebase** / **Rebase all** / **Rebase in scope**: same configured branch
    updates, other branches fetch the configured branch and rebase onto it
    (or onto their own upstream without a manifest), dirty/detached checkouts
    skipped, conflicts stop with continue/abort guidance.
  - Interactive history, branch switching and commit inspection are handled by
    the linked native **Git block** (graph, branches, commit details and diffs);
    the full-area TMR branch picker was removed because it duplicated that UI.
    `tmr branches` / `tmr switch` remain for scripts.
  - Results are shown in an in-panel report with each repository's state and
    detail.
- `tmr` CLI for scripted control through JSON request/response queues in the
  Tern plugin data directory.

Planned: interaction polish and edge cases.

## Install (development)

```sh
tern plugin link /path/to/tern-tmr
tern plugin list
```

The Tern plugin `tern-tmr` is linked from the package root.

## CLI

The CLI needs Node.js:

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

Every command prints one JSON object, like `tern ctl`. Options: `--window KEY`
(for `open`), `--timeout MS`, `--pane ID` (pick one TMR block when several are
open).

Examples:

```sh
node bin/tmr.mjs open /path/to/workspace
node bin/tmr.mjs wait
node bin/tmr.mjs state
node bin/tmr.mjs diff path/to/file.txt
node bin/tmr.mjs open-git my-repo
node bin/tmr.mjs update my-repo
node bin/tmr.mjs rebase my-repo
```

### How the CLI reaches Tern

Tern's built-in command families (`tern ctl git ...`) are not open to plugins,
so the CLI writes JSON request files under
`<state>/plugin-data/tern-tmr/cli/`:

- `open/` — polled by the plugin's **window half**, because opening a block in
  a tab needs a window `cx` (`cx:new_block`).
- `requests/` — polled by the plugin's **host half** (the session daemon
  worker, so it keeps working when the Tern window is in the background), for
  every other command.
- `responses/` — answers written by either half; the CLI reads and removes
  them.

Data directory resolution follows Tern's state directory: Windows
`%LOCALAPPDATA%\Tern`, macOS `~/Library/Application Support/Tern`, Linux
`$XDG_STATE_HOME/tern` (default `~/.local/state/tern`), or `TERN_CONFIG_DIR`
when set.
