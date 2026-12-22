# tern-tmr

TMR multi-repo workspace panel for [Tern](https://tern.stencil.so). It is the
Tern counterpart of the `tmr` mod in [herdr-tmr](https://github.com/ZhiruiLi/herdr-tmr),
focused on TMR itself: files are opened and diffs are shown with Tern's native
features.

## Status (M0 skeleton)

- Tern block `tmr` (kind `tern-tmr.tmr`): finds the nearest `tmr.yml` upward
  from the launch directory, parses its `projects` list, and shows the
  repositories (TMR mode). Without a manifest it falls back to a single Git
  repository (`git rev-parse --show-toplevel`) or a plain folder.
- Palette command **Open TMR** (`plugin.tern-tmr.open`): opens the panel beside
  the focused pane. If a TMR panel for the same workspace is already open in
  the window, it is focused instead.
- `tmr` CLI for scripted control through a JSON request/response queue in the
  Tern plugin data directory.

Planned: status scans, working-tree/branch file lists, native `ui.diff`,
update/rebase/branch switching, history, and integration with Tern's native
Git capabilities.

## Install (development)

```sh
tern plugin link /path/to/tern-tmr
tern plugin list
```

The Tern plugin `tern-tmr` is linked from the package root.

## CLI

The CLI needs Node.js and talks to the window half of the plugin:

```sh
tmr open [<dir>]          # open or focus the TMR panel beside the focused pane
tmr state                 # JSON snapshot of the panel state
tmr refresh               # rescan the workspace
tmr wait                  # wait for the current scan to finish
tmr scope all|current     # switch repository scope
tmr select <repo>         # select a repository (name, path or 1-based index)
tmr ping                  # check that the plugin window half is listening
```

Every command prints one JSON object, like `tern ctl`. Options: `--window KEY`
(default `$TERN_WINDOW_KEY`, else the first window), `--timeout MS`, `--pane ID`.

Example:

```sh
node bin/tmr.mjs open /path/to/workspace
node bin/tmr.mjs state
```

### How the CLI reaches Tern

Tern's built-in command families (`tern ctl git ...`) are not open to plugins,
so the CLI writes a request JSON file under
`<state>/plugin-data/tern-tmr/cli/requests/` and waits for a response under
`responses/`. The plugin's window half polls that queue and either opens the
TMR block (`open`) or forwards the command to the host half through
`cx.hosts:send`.

Data directory resolution follows Tern's state directory: Windows
`%LOCALAPPDATA%\Tern`, macOS `~/Library/Application Support/Tern`, Linux
`$XDG_STATE_HOME/tern` (default `~/.local/state/tern`), or `TERN_CONFIG_DIR`
when set.
