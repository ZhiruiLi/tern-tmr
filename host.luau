-- Host half of tern-tmr: defines the `tmr` block, discovers the TMR
-- workspace and serves commands from the window half and the `tmr` CLI.

local util = require("./lib/util")
local manifest = require("./lib/manifest")

local PLUGIN_ID = "tern-tmr"
local VERSION = "0.1.0"
local BLOCK_KIND = "tern-tmr.tmr"

-- pane id -> record:
-- { pane, state, cx, alive, initialized, generation, waiters }
local blocks = {}

local function mode_label(mode)
	if mode == "tmr" then
		return "TMR"
	elseif mode == "git" then
		return "Git"
	elseif mode == "files" then
		return "Files"
	elseif mode == "error" then
		return "Error"
	end
	return "Loading"
end

local function mode_tone(mode)
	if mode == "tmr" then
		return "accent"
	elseif mode == "git" then
		return "info"
	elseif mode == "error" then
		return "error"
	end
	return "muted"
end

local function find_repo(state, id)
	for _, repo in ipairs(state.repos) do
		if repo.id == id then
			return repo
		end
	end
	return nil
end

local function find_selected(state)
	return find_repo(state, state.selected)
end

local function make_snapshot(state)
	local repos = {}
	for _, repo in ipairs(state.repos) do
		table.insert(repos, {
			id = repo.id,
			name = repo.name,
			label = repo.label,
			root = repo.root,
			kind = repo.kind,
			expected_branch = repo.expected_branch or "",
		})
	end
	local selected = find_selected(state)
	local selected_info = nil
	if selected then
		selected_info = {
			id = selected.id,
			name = selected.name,
			label = selected.label,
			root = selected.root,
			kind = selected.kind,
			expected_branch = selected.expected_branch or "",
		}
	end
	return {
		ok = true,
		plugin = PLUGIN_ID,
		version = VERSION,
		pane = state.pane,
		workspace = state.workspace,
		workspace_root = state.workspace_root,
		mode = state.mode,
		manifest = state.manifest_path,
		manifest_name = state.manifest_name,
		scope = state.scope,
		selected = state.selected,
		selected_repo = selected_info,
		busy = state.busy,
		error = state.error,
		repos = tern.json.array(repos),
	}
end

local function sync_blocks_kv()
	local map = {}
	local count = 0
	for pane, rec in pairs(blocks) do
		if rec.alive and rec.state and rec.state.workspace_root ~= "" then
			map[tostring(pane)] = {
				workspace = rec.state.workspace,
				workspace_root = rec.state.workspace_root,
				mode = rec.state.mode,
			}
			count = count + 1
		end
	end
	pcall(tern.kv.set, "tmr_blocks", count > 0 and map or nil)
end

local function resolve_waiters(rec)
	local waiters = rec.waiters
	rec.waiters = {}
	local snap = make_snapshot(rec.state)
	for _, ev in ipairs(waiters) do
		local ok, err = pcall(function()
			ev:reply(snap)
		end)
		if not ok then
			tern.log.warn("tern-tmr: waiter reply failed: " .. tostring(err))
		end
	end
end

local function request_render(rec)
	if rec.alive and rec.initialized and rec.cx then
		local ok, err = pcall(function()
			rec.cx:render()
		end)
		if not ok then
			tern.log.warn("tern-tmr: render failed: " .. tostring(err))
		end
	end
end

local function scope_kv_key(state)
	local root = state.workspace_root ~= "" and state.workspace_root or state.workspace
	return "scope:" .. util.path_key(root)
end

local function finish_discovery(rec, result)
	local state = rec.state
	state.mode = result.mode or "error"
	state.workspace_root = result.workspace_root or state.workspace
	state.manifest_path = result.manifest_path or ""
	state.manifest_name = result.manifest_name or ""
	state.repos = result.repos or {}
	state.error = result.error or ""
	state.busy = false

	if not state.scope_explicit then
		local ok, stored = pcall(tern.kv.get, scope_kv_key(state))
		if ok and (stored == "all" or stored == "current") then
			state.scope = stored
		end
		state.scope_explicit = true
	end

	if state.selected == "" or find_repo(state, state.selected) == nil then
		if #state.repos > 0 then
			state.selected = state.repos[1].id
		else
			state.selected = ""
		end
	end

	sync_blocks_kv()
	request_render(rec)
	resolve_waiters(rec)
end

local function start_discovery(rec)
	rec.generation = rec.generation + 1
	local generation = rec.generation
	local state = rec.state
	state.busy = true
	local start = state.workspace
	if start == "" then
		finish_discovery(rec, {
			mode = "error",
			workspace_root = "",
			manifest_path = "",
			manifest_name = "",
			repos = {},
			error = "no working directory to inspect",
		})
		return
	end

	local found = manifest.find_manifest(start)
	if found ~= nil then
		if found.error then
			finish_discovery(rec, {
				mode = "error",
				workspace_root = found.directory or start,
				manifest_path = found.path or "",
				manifest_name = "",
				repos = {},
				error = found.error,
			})
		else
			finish_discovery(rec, {
				mode = "tmr",
				workspace_root = found.directory,
				manifest_path = found.path,
				manifest_name = (found.manifest and found.manifest.name) or "",
				repos = found.repos,
				error = "",
			})
		end
		return
	end

	-- No tmr.yml: fall back to a single Git repository, or a plain folder.
	local ok, err = pcall(tern.process.run, { "git", "rev-parse", "--show-toplevel" }, { cwd = start, timeout_ms = 15000 }, function(result)
		if not rec.alive or rec.generation ~= generation then
			return
		end
		if result and result.status == 0 then
			local root = util.normalize(util.trim(result.stdout or ""))
			if root ~= "" then
				local name = util.basename(root)
				finish_discovery(rec, {
					mode = "git",
					workspace_root = root,
					manifest_path = "",
					manifest_name = "",
					repos = {
						{
							id = name,
							label = ".",
							name = name,
							root = root,
							kind = "git",
							expected_branch = "",
							revision = "",
						},
					},
					error = "",
				})
				return
			end
		end
		finish_discovery(rec, {
			mode = "files",
			workspace_root = start,
			manifest_path = "",
			manifest_name = "",
			repos = {},
			error = "",
		})
	end)
	if not ok then
		tern.log.warn("tern-tmr: git discovery failed: " .. tostring(err))
		finish_discovery(rec, {
			mode = "files",
			workspace_root = start,
			manifest_path = "",
			manifest_name = "",
			repos = {},
			error = "",
		})
	end
end

local function select_repo(state, wanted)
	if type(wanted) ~= "string" or wanted == "" then
		return false, "missing repository"
	end
	for _, repo in ipairs(state.repos) do
		if repo.id == wanted or repo.label == wanted or repo.name == wanted then
			state.selected = repo.id
			return true
		end
	end
	local lowered = string.lower(wanted)
	for _, repo in ipairs(state.repos) do
		if string.lower(repo.name) == lowered or string.lower(repo.label) == lowered then
			state.selected = repo.id
			return true
		end
	end
	local index = tonumber(wanted)
	if index and index >= 1 and index <= #state.repos and math.floor(index) == index then
		state.selected = state.repos[index].id
		return true
	end
	return false, "unknown repository: " .. wanted
end

local function set_scope(rec, value)
	if value ~= "all" and value ~= "current" then
		return false, "scope must be 'all' or 'current'"
	end
	local state = rec.state
	state.scope = value
	state.scope_explicit = true
	local ok, err = pcall(tern.kv.set, scope_kv_key(state), value)
	if not ok then
		tern.log.warn("tern-tmr: could not persist scope: " .. tostring(err))
	end
	return true
end

local function move_selection(rec, delta)
	local state = rec.state
	if #state.repos == 0 then
		return false
	end
	local current = 0
	for i, repo in ipairs(state.repos) do
		if repo.id == state.selected then
			current = i
			break
		end
	end
	local target = current
	if target == 0 then
		target = delta > 0 and 1 or #state.repos
	else
		target = math.max(1, math.min(#state.repos, target + delta))
	end
	if target == current then
		return false
	end
	state.selected = state.repos[target].id
	return true
end

local function dispatch(rec, cmd, args, ev)
	local state = rec.state
	if cmd == "ping" then
		return { ok = true, plugin = PLUGIN_ID, version = VERSION }
	elseif cmd == "state" then
		return make_snapshot(state)
	elseif cmd == "wait" then
		if state.busy then
			table.insert(rec.waiters, ev)
			return nil
		end
		return make_snapshot(state)
	elseif cmd == "refresh" then
		table.insert(rec.waiters, ev)
		start_discovery(rec)
		return nil
	elseif cmd == "scope" then
		local ok, err = set_scope(rec, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state)
	elseif cmd == "select" then
		local ok, err = select_repo(state, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state)
	end
	return { ok = false, error = "unknown command: " .. tostring(cmd) }
end

local function build_repo_table(state)
	local ui = tern.ui
	local rows = {}
	for _, repo in ipairs(state.repos) do
		local branch = repo.expected_branch or ""
		if branch == "" then
			branch = repo.kind == "svn" and "svn" or "-"
		end
		local tone = repo.kind == "svn" and "warning" or (repo.kind == "git" and "info" or "muted")
		table.insert(rows, {
			id = repo.id,
			cells = {
				{ ui.span(repo.name, "strong") },
				{ ui.span(repo.label, "muted") },
				branch,
				{ badge = { text = repo.kind, tone = tone } },
			},
		})
	end
	local cols = {
		{ id = "name", head = "Repository", grow = 1, truncate = "end" },
		{ id = "path", head = "Path", grow = 1, priority = 1, truncate = "middle" },
		{ id = "branch", head = "Branch", priority = 2, truncate = "end" },
		{ id = "kind", head = "Type", priority = 3 },
	}
	return ui.table(cols, rows, {
		selectable = true,
		selected = state.selected,
		empty = "No repositories in this manifest.",
	})
end

local function build_repo_detail(state)
	local ui = tern.ui
	local repo = find_selected(state)
	if not repo then
		return ui.card("Repositories", {
			ui.text({ ui.span("Select a repository on the left to see its details.", "muted") }),
		})
	end
	local branch = repo.expected_branch or ""
	return ui.col({
		ui.card(ui.span(repo.name, "strong"), {
			ui.kv({
				{ "Path", ui.span(repo.root, "mono") },
				{ "Workspace path", ui.span(repo.label, "mono") },
				{ "Type", repo.kind },
				{ "Expected branch", branch ~= "" and branch or "-" },
			}),
		}, { meta = repo.label }),
		ui.card("Workspace", {
			ui.kv({
				{ "Root", ui.span(state.workspace_root, "mono") },
				{ "Manifest", state.manifest_path ~= "" and ui.span(state.manifest_path, "mono") or "-" },
				{ "Projects", tostring(#state.repos) },
			}),
		}),
	})
end

local function build_view(state, cx)
	local ui = tern.ui
	local children = {}

	local meta_text = state.workspace_root ~= "" and state.workspace_root or state.workspace
	if meta_text == "" then
		meta_text = "(no workspace directory)"
	end
	local head_left = ui.row({
		ui.text({ ui.span("TMR", "title"), ui.span("  " .. meta_text, "muted") }),
		ui.badge(mode_label(state.mode), mode_tone(state.mode)),
	})
	local head_right = ui.row({
		ui.button("All repositories", {
			size = "sm",
			on = state.scope == "all",
			actions = { click = "scope=all" },
		}),
		ui.button("Current directory", {
			size = "sm",
			on = state.scope == "current",
			actions = { click = "scope=current" },
		}),
		ui.button("Refresh", {
			size = "sm",
			busy = state.busy,
			actions = { click = "refresh" },
		}),
	})
	table.insert(children, ui.node("row", {
		key = "head",
		gap = "md",
		align = "center",
		justify = "between",
	}, { head_left, head_right }))

	if state.mode == "loading" then
		table.insert(children, ui.card("Workspace", {
			ui.text({ ui.span("Scanning ", "muted"), ui.span(meta_text, "mono") }),
			ui.progress(nil, "Scanning workspace"),
		}))
	elseif state.mode == "error" then
		table.insert(children, ui.card({ ui.span("Cannot read workspace", "error strong") }, {
			ui.text(state.error ~= "" and state.error or "unknown error"),
			ui.text({ ui.span(meta_text, "muted mono") }),
		}))
	elseif state.mode == "files" then
		table.insert(children, ui.card("Workspace", {
			ui.kv({
				{ "Folder", ui.span(meta_text, "mono") },
				{ "Mode", "Files" },
				{ "Note", "No tmr.yml found, and the folder is not inside a Git repository." },
			}),
		}))
	else
		local left_pane = ui.col({
			ui.row({
				ui.text({ ui.span(state.mode == "tmr" and "Repositories" or "Repository", "strong") }),
				ui.text({ ui.span("  " .. tostring(#state.repos), "muted") }),
			}),
			build_repo_table(state),
		})
		local right_pane = build_repo_detail(state)
		table.insert(children, ui.node("split", {
			key = "body",
			grow = 1,
			sizes = { 0.38, 0.62 },
			min = { "26ch", "30ch" },
		}, { left_pane, right_pane }))
	end

	local dock = ui.col({
		ui.row({
			ui.text({
				ui.span("j/k", "key"),
				" select   ",
				ui.span("r", "key"),
				" refresh",
			}),
		}),
	})
	return {
		main = ui.node("col", { gap = "md" }, children),
		dock = dock,
	}
end

tern.block.define("tmr", {
	init = function(cx, args, saved)
		local start = ""
		if args and type(args[1]) == "string" and util.trim(args[1]) ~= "" then
			start = args[1]
		elseif saved and type(saved.workspace) == "string" and saved.workspace ~= "" then
			start = saved.workspace
		elseif cx.cwd and cx.cwd ~= "" then
			start = cx.cwd
		end
		start = util.normalize(start)

		local state = {
			pane = cx.pane,
			workspace = start,
			workspace_root = "",
			mode = "loading",
			manifest_path = "",
			manifest_name = "",
			repos = {},
			scope = "all",
			scope_explicit = false,
			selected = "",
			busy = true,
			error = "",
		}
		if saved then
			if saved.scope == "all" or saved.scope == "current" then
				state.scope = saved.scope
				state.scope_explicit = true
			end
			if type(saved.selected) == "string" then
				state.selected = saved.selected
			end
		end

		local rec = {
			pane = cx.pane,
			state = state,
			cx = cx,
			alive = true,
			initialized = false,
			generation = 0,
			waiters = {},
		}
		blocks[cx.pane] = rec

		start_discovery(rec)
		rec.initialized = true
		sync_blocks_kv()
		return state
	end,

	view = function(state, cx)
		local rec = blocks[state.pane]
		if rec then
			rec.cx = cx
		end
		local ok, view = pcall(build_view, state, cx)
		if not ok then
			tern.log.error("tern-tmr: view failed: " .. tostring(view))
			local ui = tern.ui
			return {
				main = ui.col({
					ui.card({ ui.span("TMR view error", "error strong") }, {
						ui.text(tostring(view)),
					}),
				}),
			}
		end
		return view
	end,

	key = function(state, key, cx)
		local rec = blocks[state.pane]
		if not rec then
			return false
		end
		rec.cx = cx
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local name = key.name
		if name == "r" then
			start_discovery(rec)
			return true
		elseif name == "j" or name == "down" then
			return move_selection(rec, 1)
		elseif name == "k" or name == "up" then
			return move_selection(rec, -1)
		elseif name == "home" and #state.repos > 0 then
			if state.selected == state.repos[1].id then
				return false
			end
			state.selected = state.repos[1].id
			return true
		elseif name == "end" and #state.repos > 0 then
			local last = state.repos[#state.repos].id
			if state.selected == last then
				return false
			end
			state.selected = last
			return true
		end
		return false
	end,

	event = function(state, ev, cx)
		local rec = blocks[state.pane]
		if not rec then
			return
		end
		rec.cx = cx
		if ev.ev == "select" or ev.ev == "activate" then
			if ev.item then
				select_repo(state, ev.item)
			end
		elseif ev.ev == "action" then
			if ev.act == "scope" then
				set_scope(rec, tostring(ev.value or ""))
			elseif ev.act == "refresh" then
				start_discovery(rec)
			end
		end
	end,

	save = function(state)
		return {
			workspace = state.workspace,
			scope = state.scope,
			selected = state.selected,
		}
	end,

	unmount = function(state, cx)
		local rec = blocks[state.pane]
		if rec then
			rec.alive = false
			blocks[state.pane] = nil
			sync_blocks_kv()
		end
	end,

	title = function(state)
		return "TMR"
	end,

	font = "sans",
})

-- Commands forwarded by the window half (and its CLI request poller).
tern.on("message", function(ev, cx)
	local data = ev.data
	if type(data) ~= "table" then
		return { ok = false, error = "invalid message" }
	end
	if data.op == "ping" then
		return { ok = true, plugin = PLUGIN_ID, version = VERSION }
	end
	if data.op ~= "command" then
		return { ok = false, error = "unknown op: " .. tostring(data.op) }
	end
	local pane = tonumber(data.pane)
	local rec = pane and blocks[pane] or nil
	if not rec or not rec.alive then
		return { ok = false, error = "no TMR block open" }
	end
	local args = data.args
	if type(args) ~= "table" then
		args = {}
	end
	local ok, result = pcall(dispatch, rec, tostring(data.cmd or ""), args, ev)
	if not ok then
		return { ok = false, error = tostring(result) }
	end
	return result
end)

tern.log.info("tern-tmr host ready (plugin data: " .. tostring(tern.plugin.data) .. ")")
