# tern-tmr

TMR multi-repo workspace panel for [Tern](https://tern.stencil.so). It is the
Tern counterpart of the `tmr` mod in [herdr-tmr](https://github.com/ZhiruiLi/herdr-tmr),
focused on TMR itself: files are opened and diffs are shown with Tern's native
features.

## Status (M1 read-only workspace)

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
  - Selecting a file loads its patch into Tern's native diff node; clicking a
    file path opens it in Tern's default file block.
  - **Git block** button / `open-git`: opens the selected Git repository in
    Tern's native Git block (graph, staged diffs, commit forms, etc.).
- `tmr` CLI for scripted control through JSON request/response queues in the
  Tern plugin data directory.

Planned: update, rebase, branch switching, history handoff/polish, and
optional shell integration for the CLI.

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
tmr state                 # JSON snapshot: repos, current files, selection, diff meta
tmr refresh               # re-read workspace + repository status
tmr wait                  # wait for the current scan/branch load to finish
tmr scope all|current     # repository scope (TMR mode)
tmr select <target>       # all-changes, branch-changes, or a repo (name/path/index)
tmr changes working|branch
                          # switch file list between working tree and branch changes
tmr diff <path>           # select a file and return its native diff patch
tmr open-file <path>      # open a file in Tern's default file block
tmr open-git [<repo>]     # open a repository in Tern's native Git block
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
