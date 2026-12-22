-- Host half of tern-tmr: defines the `tmr` block, discovers the TMR
-- workspace, scans Git/SVN status and branch changes, renders status, file
-- lists and native Tern diffs, and serves commands from the window half and
-- the `tmr` CLI.

local util = require("./lib/util")
local manifest = require("./lib/manifest")
local scan = require("./lib/scan")
local ops = require("./lib/ops")

local PLUGIN_ID = "tern-tmr"
local VERSION = "0.1.0"
local BLOCK_KIND = "tern-tmr.tmr"
local STATUS_WORKERS = 4
local FOLDER_FILE_LIMIT = 2000
local MAX_PREVIEW_BYTES = 2 * 1024 * 1024
local GIT_URL_PREFIX = "tern-tmr://git?"

-- pane id -> record:
-- { pane, state, cx, alive, initialized, generation, scan_job, branch_job,
--   diff_seq, waiters, diff_waiters }
local blocks = {}
local active_writes = {} -- write key -> pane id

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

-- Process helpers -----------------------------------------------------------

local function run_argv(argv, opts, cb)
	local done = false
	local function deliver(result)
		if done then
			return
		end
		done = true
		local ok, err = pcall(cb, result or { status = -1, stdout = "", stderr = "no process result" })
		if not ok then
			tern.log.warn("tern-tmr: process callback failed: " .. tostring(err))
		end
	end
	local ok, err = pcall(tern.process.run, argv, opts or {}, function(result)
		deliver(result)
	end)
	if not ok then
		deliver({ status = -1, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

-- Runs body(run_co) inside a coroutine. run_co(argv, opts) starts a Tern
-- process and yields until it exits, returning its ProcessResult so linear
-- command sequences read like ordinary synchronous code.
local function spawn_coroutine(body, on_error)
	local co
	local function resume(...)
		local ok, err = coroutine.resume(co, ...)
		if not ok then
			if on_error then
				pcall(on_error, tostring(err))
			else
				tern.log.warn("tern-tmr: coroutine failed: " .. tostring(err))
			end
		end
	end
	local function run_co(argv, opts)
		local result = nil
		local done = false
		local inside = true
		run_argv(argv, opts, function(r)
			if done then
				return
			end
			result = r
			done = true
			if not inside then
				resume(r)
			end
		end)
		inside = false
		if done then
			return result
		end
		return coroutine.yield()
	end
	co = coroutine.create(function()
		body(run_co)
	end)
	local ok, err = coroutine.resume(co)
	if not ok then
		if on_error then
			pcall(on_error, tostring(err))
		else
			tern.log.warn("tern-tmr: coroutine failed: " .. tostring(err))
		end
	end
end

local function write_key(state)
	if state.manifest_path ~= "" then
		return "tmr:" .. util.path_key(state.manifest_path)
	end
	local root = state.workspace_root ~= "" and state.workspace_root or state.workspace
	return tostring(state.mode or "git") .. ":" .. util.path_key(root)
end

local function git_argv(flags, extra)
	local argv = { "git" }
	for _, value in ipairs(flags) do
		table.insert(argv, value)
	end
	for _, value in ipairs(extra or {}) do
		table.insert(argv, value)
	end
	return argv
end

local function git_read(repo, args, timeout, cb)
	run_argv(git_argv(scan.GIT_READ, args), { cwd = repo.root, timeout_ms = timeout or 20000 }, cb)
end

local function git_diff(repo, args, timeout, cb)
	run_argv(git_argv(scan.GIT_DIFF, args), { cwd = repo.root, timeout_ms = timeout or 20000 }, cb)
end

local function svn_run(repo, args, timeout, cb)
	local argv = { "svn" }
	for _, value in ipairs(args) do
		table.insert(argv, value)
	end
	run_argv(argv, { cwd = repo.root, timeout_ms = timeout or 20000 }, cb)
end

local function proc_error(result, fallback)
	if result == nil then
		return fallback or "command failed"
	end
	local stderr = util.trim(result.stderr or "")
	if stderr ~= "" then
		return stderr
	end
	if result.timed_out then
		return "timed out"
	end
	return fallback or ("exited with status " .. tostring(result.status))
end

-- State helpers -------------------------------------------------------------

local function find_repo(state, id)
	for _, repo in ipairs(state.repos) do
		if repo.id == id then
			return repo
		end
	end
	return nil
end

local function find_selected_repo(state)
	if state.selected == "all-changes" or state.selected == "branch-changes" then
		return nil
	end
	return find_repo(state, state.selected)
end

local function visible_repos(state)
	if state.mode == "tmr" and state.scope == "current" then
		local out = {}
		for _, repo in ipairs(state.repos) do
			if util.path_within(repo.root, state.workspace) then
				table.insert(out, repo)
			end
		end
		return out
	end
	return state.repos
end

local function scope_kv_key(state)
	local root = state.workspace_root ~= "" and state.workspace_root or state.workspace
	return "scope:" .. util.path_key(root)
end

local function parse_file_row_id(row_id)
	if type(row_id) ~= "string" then
		return nil, nil
	end
	local repo_id, path = string.match(row_id, "^file:([^|]+)|(.*)$")
	return repo_id, path
end

local function displayed_entries(state)
	local entries = {}
	local visible = visible_repos(state)
	local scope = state.file_scope
	if state.selected == "all-changes" then
		scope = "working"
	elseif state.selected == "branch-changes" then
		scope = "branch"
	end

	local function add_repo(repo)
		local files = {}
		if scope == "branch" then
			if repo.kind == "git" and repo.branch and repo.branch.loaded and repo.branch.error == "" and repo.branch.point then
				files = repo.branch.files or {}
			end
		else
			files = repo.files or {}
		end
		for _, file in ipairs(files) do
			table.insert(entries, {
				row_id = "file:" .. repo.id .. "|" .. file.path,
				repo = repo,
				file = file,
				scope = scope,
			})
		end
	end

	if state.selected == "all-changes" or state.selected == "branch-changes" then
		for _, repo in ipairs(visible) do
			add_repo(repo)
		end
	else
		local repo = find_repo(state, state.selected)
		if repo then
			add_repo(repo)
		end
	end
	return entries
end

local function file_snapshot(entry)
	local file = entry.file
	local repo = entry.repo
	local label = scan.short_status(file, repo.kind)
	return {
		id = entry.row_id,
		repo = repo.id,
		repo_name = repo.name,
		path = file.path,
		code = file.code or "",
		status = label,
		status_detail = scan.status_detail(file, repo.kind),
		untracked = file.untracked == true,
		added = file.added,
		removed = file.removed,
		binary = file.binary == true,
	}
end

local function diff_meta(diff, with_patch)
	if not diff then
		return nil
	end
	local out = {
		loading = diff.loading == true,
		repo_id = diff.repo_id or "",
		repo_name = diff.repo_name or "",
		path = diff.path or "",
		scope = diff.scope or "",
		error = diff.error or "",
		note = diff.note or "",
		binary = diff.binary == true,
		source_error = diff.source_error or "",
		has_source = diff.source_error == "" and (diff.source or "") ~= "",
	}
	if with_patch then
		out.patch = diff.patch or ""
		out.source = diff.source or ""
	end
	return out
end

local function make_snapshot(state, with_patch)
	local visible = visible_repos(state)
	local repos = {}
	local visible_ids = {}
	for _, repo in ipairs(visible) do
		visible_ids[repo.id] = true
	end
	for _, repo in ipairs(state.repos) do
		local branch_info = nil
		if repo.branch then
			branch_info = {
				loaded = repo.branch.loaded == true,
				loading = repo.branch.loading == true,
				base = repo.branch.base or "",
				point = repo.branch.point or "",
				commits = repo.branch.commits or 0,
				behind = repo.branch.behind or 0,
				note = repo.branch.note or "",
				error = repo.branch.error or "",
				changed_count = repo.branch.files and #repo.branch.files or 0,
			}
		end
		table.insert(repos, {
			id = repo.id,
			name = repo.name,
			label = repo.label,
			root = repo.root,
			kind = repo.kind,
			expected_branch = repo.expected_branch or "",
			in_scope = visible_ids[repo.id] == true,
			error = repo.error or "",
			pending = repo.pending == true,
			revision = repo.revision_display or "",
			branch_name = repo.branch_name or "",
			tracking = repo.tracking or "",
			ahead = repo.ahead or 0,
			behind = repo.behind or 0,
			changed_count = repo.files and #repo.files or 0,
			branch = branch_info,
		})
	end

	local files = {}
	for _, entry in ipairs(displayed_entries(state)) do
		table.insert(files, file_snapshot(entry))
	end

	local report_info = nil
	if state.report then
		local report_rows = {}
		for _, row in ipairs(state.report.rows or {}) do
			table.insert(report_rows, {
				root = row.root or "",
				label = row.label or "",
				state = row.state or "",
				detail = row.detail or "",
			})
		end
		report_info = {
			kind = state.report.kind or "update",
			running = state.report.running == true,
			total = state.report.total or 0,
			error = state.report.error or "",
			rows = tern.json.array(report_rows),
		}
	end

	local picker_info = nil
	if state.branch_picker then
		local picker = state.branch_picker
		local selected_branch = nil
		for _, branch in ipairs(picker.branches or {}) do
			if branch.ref == picker.selected_ref then
				selected_branch = branch.name
				break
			end
		end
		picker_info = {
			repo_id = picker.repo_id or "",
			loading = picker.loading == true,
			error = picker.error or "",
			switching = picker.switching == true,
			switch_error = picker.switch_error or "",
			query = picker.query or "",
			selected = selected_branch,
			branch_count = picker.branches and #picker.branches or 0,
		}
	end

	local selected_repo = nil
	if state.selected ~= "all-changes" and state.selected ~= "branch-changes" then
		local repo = find_repo(state, state.selected)
		if repo then
			selected_repo = {
				id = repo.id,
				name = repo.name,
				label = repo.label,
				root = repo.root,
				kind = repo.kind,
				expected_branch = repo.expected_branch or "",
			}
		end
	end

	local git_info = {
		open = state.git_open == true,
		pane = state.git_open and state.git_pane or nil,
		root = state.git_open and (state.git_root or "") or "",
		pending = state.git_pending == true,
	}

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
		selected_repo = selected_repo,
		file_scope = state.file_scope,
		focus = state.focus,
		scanning = state.scanning == true,
		branch_loading = state.branch_loading == true,
		busy = state.scanning == true or state.branch_loading == true or state.operation_running == true,
		error = state.error or "",
		repos = tern.json.array(repos),
		files = tern.json.array(files),
		file_selected = state.file_selected,
		diff = diff_meta(state.diff, with_patch),
		diff_mode = state.diff_mode or "inline",
		operation_running = state.operation_running == true,
		show_report = state.show_report == true,
		report = report_info,
		branch_picker = picker_info,
		git = git_info,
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

local function resolve_waiters(rec)
	local state = rec.state
	if state.scanning or state.branch_loading or state.operation_running then
		return
	end
	local waiters = rec.waiters
	rec.waiters = {}
	if #waiters > 0 then
		local snap = make_snapshot(state, false)
		for _, ev in ipairs(waiters) do
			local ok, err = pcall(function()
				ev:reply(snap)
			end)
			if not ok then
				tern.log.warn("tern-tmr: waiter reply failed: " .. tostring(err))
			end
		end
	end
	local op_waiters = rec.op_waiters
	rec.op_waiters = {}
	if #op_waiters == 0 then
		return
	end
	local last_switch = rec.last_switch_result
	for _, waiter in ipairs(op_waiters) do
		local ok, err = pcall(function()
			if waiter.kind == "switch" then
				if last_switch and not last_switch.ok then
					waiter.ev:reply({ ok = false, error = last_switch.error or "branch switch failed" })
				else
					local snap = make_snapshot(state, false)
					snap.switched = true
					snap.branch = last_switch and last_switch.name or ""
					snap.repo_id = last_switch and last_switch.repo_id or ""
					waiter.ev:reply(snap)
				end
			else
				waiter.ev:reply(make_snapshot(state, false))
			end
		end)
		if not ok then
			tern.log.warn("tern-tmr: operation waiter reply failed: " .. tostring(err))
		end
	end
end

-- Forward declarations for mutually recursive helpers.
local start_scan
local start_branch_load
local ensure_branch_loaded
local select_file_entry
local sync_linked_git

local function sidebar_items(state)
	local items = {}
	if state.mode == "tmr" then
		table.insert(items, { id = "all-changes" })
		table.insert(items, { id = "branch-changes" })
	end
	for _, repo in ipairs(visible_repos(state)) do
		table.insert(items, { id = repo.id })
	end
	return items
end

local function normalize_selection(rec)
	local state = rec.state
	local visible = visible_repos(state)
	if state.selected == "all-changes" or state.selected == "branch-changes" then
		if state.mode == "tmr" then
			return
		end
	else
		for _, repo in ipairs(visible) do
			if repo.id == state.selected then
				return
			end
		end
	end
	local chosen = nil
	for _, repo in ipairs(visible) do
		if #(repo.files or {}) > 0 then
			chosen = repo.id
			break
		end
	end
	if not chosen and #visible > 0 then
		chosen = visible[1].id
	end
	if chosen then
		state.selected = chosen
		if state.mode == "files" then
			state.file_scope = "working"
		end
	elseif state.mode == "tmr" then
		state.selected = state.file_scope == "branch" and "branch-changes" or "all-changes"
	else
		state.selected = ""
	end
end

local function set_selected(rec, selection)
	local state = rec.state
	local target = selection
	if state.mode == "tmr" and (selection == "all-changes" or selection == "branch-changes") then
		-- summary row
	else
		local visible = visible_repos(state)
		local matched = nil
		for _, repo in ipairs(visible) do
			if repo.id == selection then
				matched = repo
				break
			end
		end
		if not matched then
			for _, repo in ipairs(visible) do
				if repo.name == selection or repo.label == selection then
					matched = repo
					break
				end
			end
		end
		if not matched then
			local lowered = string.lower(selection)
			for _, repo in ipairs(visible) do
				if string.lower(repo.name) == lowered or string.lower(repo.label) == lowered then
					matched = repo
					break
				end
			end
		end
		if not matched then
			local index = tonumber(selection)
			if index and index >= 1 and index <= #visible and math.floor(index) == index then
				matched = visible[index]
			end
		end
		if not matched then
			return false, "unknown selection: " .. tostring(selection)
		end
		target = matched.id
	end
	state.selected = target
	if target == "all-changes" then
		state.file_scope = "working"
	elseif target == "branch-changes" then
		state.file_scope = "branch"
	end
	state.file_selected = nil
	state.diff = nil
	rec.diff_seq = rec.diff_seq + 1
	if state.file_scope == "branch" and state.mode ~= "files" then
		ensure_branch_loaded(rec)
	end
	sync_linked_git(rec)
	return true
end

local function set_file_scope(rec, scope)
	local state = rec.state
	if state.mode == "files" then
		return false, "file scope is not available for plain folders"
	end
	if scope ~= "working" and scope ~= "branch" then
		return false, "file scope must be 'working' or 'branch'"
	end
	if state.selected == "all-changes" or state.selected == "branch-changes" then
		state.selected = scope == "branch" and "branch-changes" or "all-changes"
	else
		local repo = find_selected_repo(state)
		if scope == "branch" and (not repo or repo.kind ~= "git") then
			return false, "branch changes need a Git repository"
		end
	end
	state.file_scope = scope
	state.file_selected = nil
	state.diff = nil
	rec.diff_seq = rec.diff_seq + 1
	if scope == "branch" then
		ensure_branch_loaded(rec)
	end
	return true
end

local DIFF_MODES = {
	inline = true,
	split = true,
	source = true,
}

local function set_diff_mode(rec, mode)
	local value = tostring(mode or "")
	if not DIFF_MODES[value] then
		return false, "diff mode must be 'inline', 'split' or 'source'"
	end
	rec.state.diff_mode = value
	return true
end

local function set_scope(rec, value)
	if value ~= "all" and value ~= "current" then
		return false, "scope must be 'all' or 'current'"
	end
	local state = rec.state
	if state.mode ~= "tmr" then
		return false, "scope is only available for TMR workspaces"
	end
	if state.operation_running then
		return false, "workspace is busy"
	end
	if state.scope == value then
		return true
	end
	state.scope = value
	state.scope_explicit = true
	local ok, err = pcall(tern.kv.set, scope_kv_key(state), value)
	if not ok then
		tern.log.warn("tern-tmr: could not persist scope: " .. tostring(err))
	end
	if rec.branch_job then
		rec.branch_job = nil
		state.branch_loading = false
	end
	local previous = state.selected
	normalize_selection(rec)
	if state.selected ~= previous then
		state.file_selected = nil
		state.diff = nil
		rec.diff_seq = rec.diff_seq + 1
	end
	if state.file_scope == "branch" then
		ensure_branch_loaded(rec)
	end
	if state.file_selected and not find_entry_by_row(state, state.file_selected) then
		state.file_selected = nil
		state.diff = nil
		rec.diff_seq = rec.diff_seq + 1
	end
	sync_linked_git(rec)
	return true
end

local function find_entry_by_row(state, row_id)
	for _, entry in ipairs(displayed_entries(state)) do
		if entry.row_id == row_id then
			return entry
		end
	end
	return nil
end

local function find_entry_by_path(state, target)
	local normalized = util.to_slash(target or "")
	if normalized == "" then
		return nil
	end
	-- Search the current view first.
	for _, entry in ipairs(displayed_entries(state)) do
		if entry.file.path == normalized or util.path_key(util.join(entry.repo.root, entry.file.path)) == util.path_key(normalized) then
			return entry, false
		end
	end
	-- Any visible repository's working-tree files.
	for _, repo in ipairs(visible_repos(state)) do
		for _, file in ipairs(repo.files or {}) do
			if file.path == normalized or util.path_key(util.join(repo.root, file.path)) == util.path_key(normalized) then
				return {
					row_id = "file:" .. repo.id .. "|" .. file.path,
					repo = repo,
					file = file,
					scope = "working",
				}, true
			end
		end
	end
	-- Loaded branch files.
	for _, repo in ipairs(visible_repos(state)) do
		if repo.branch and repo.branch.loaded then
			for _, file in ipairs(repo.branch.files or {}) do
				if file.path == normalized or util.path_key(util.join(repo.root, file.path)) == util.path_key(normalized) then
					return {
						row_id = "file:" .. repo.id .. "|" .. file.path,
						repo = repo,
						file = file,
						scope = "branch",
					}, true
				end
			end
		end
	end
	return nil
end

-- Status scanning -----------------------------------------------------------

local function untracked_stats(repo, files, stats)
	for _, file in ipairs(files) do
		if file.untracked then
			local abs = util.join(repo.root, util.to_slash(file.path))
			local ok, text = pcall(tern.fs.read, abs, MAX_PREVIEW_BYTES)
			if ok and type(text) == "string" then
				if scan.is_binary_text(text) then
					scan.add_stat(stats, file.path, "-", "-")
				else
					scan.add_stat(stats, file.path, tostring(scan.count_lines(text)), "0")
				end
			end
		end
	end
end

local function compute_git_line_stats(repo, files, cb)
	local stats = {}
	local has_staged, has_unstaged = false, false
	for _, file in ipairs(files) do
		if not file.untracked then
			local code = file.code or ""
			if string.sub(code, 1, 1) ~= "." then
				has_staged = true
			end
			if string.sub(code, 2, 2) ~= "." then
				has_unstaged = true
			end
		end
	end

	local pending = 0
	local launching = true
	local finished = false
	local function maybe_done()
		if launching or pending > 0 or finished then
			return
		end
		finished = true
		scan.prune_conflict_stats(files, stats)
		untracked_stats(repo, files, stats)
		cb(stats)
	end
	local function launch(extra)
		pending = pending + 1
		git_diff(repo, extra, 20000, function(result)
			if result.status == 0 then
				local ok, err = pcall(scan.parse_numstat, result.stdout or "", stats)
				if not ok then
					tern.log.warn("tern-tmr: bad numstat: " .. tostring(err))
				end
			end
			pending = pending - 1
			maybe_done()
		end)
	end
	if has_staged then
		launch({ "--no-renames", "--numstat", "-z", "--cached", "--" })
	end
	if has_unstaged then
		launch({ "--no-renames", "--numstat", "-z", "--" })
	end
	launching = false
	if pending == 0 then
		maybe_done()
	end
end

local function compute_svn_line_stats(repo, files, cb)
	local stats = {}
	local need = false
	for _, file in ipairs(files) do
		if not file.untracked and string.sub(file.code or "", 1, 1) ~= "." then
			need = true
			break
		end
	end
	if not need then
		untracked_stats(repo, files, stats)
		return cb(stats)
	end
	svn_run(repo, {
		"diff",
		"--internal-diff",
		"--ignore-properties",
		"--extensions",
		"-U0",
		"--non-interactive",
		"--",
		".",
	}, 60000, function(result)
		if result.status == 0 then
			local ok, parsed = pcall(scan.parse_svn_diff_stats, result.stdout or "")
			if ok then
				stats = parsed
			end
		end
		untracked_stats(repo, files, stats)
		cb(stats)
	end)
end

local function clear_repo_status(repo, message)
	repo.error = tostring(message)
	repo.files = {}
	repo.revision_display = ""
	repo.branch_name = nil
	repo.tracking = ""
	repo.ahead = 0
	repo.behind = 0
	repo.pending = false
	repo.branch = nil
end

local function scan_git_repo(rec, repo, job, on_done)
	local function stale()
		return (not rec.alive) or rec.scan_job ~= job
	end
	local function fail(message)
		clear_repo_status(repo, message)
		on_done()
	end
	git_read(repo, { "rev-parse", "--show-toplevel" }, 20000, function(result)
		if stale() then
			return
		end
		if result.status ~= 0 then
			return fail(proc_error(result, "Cannot read Git repository."))
		end
		local top = util.normalize(util.trim(result.stdout or ""))
		if util.path_key(top) ~= util.path_key(repo.root) then
			return fail("This directory has no independent Git checkout")
		end
		git_read(repo, {
			"status",
			"--porcelain=v2",
			"--branch",
			"--no-renames",
			"--untracked-files=all",
			"-z",
		}, 20000, function(status_result)
			if stale() then
				return
			end
			if status_result.status ~= 0 then
				return fail(proc_error(status_result, "Cannot read Git status."))
			end
			local text = status_result.stdout or ""
			if text ~= "" and string.sub(text, -1) ~= "\0" then
				return fail("Incomplete Git status output")
			end
			local ok, parsed = pcall(scan.parse_git_status, text)
			if not ok then
				return fail(parsed)
			end
			repo.error = ""
			repo.revision_display = parsed.revision or ""
			repo.branch_name = parsed.branch_name
			repo.tracking = parsed.tracking or ""
			repo.ahead = parsed.ahead or 0
			repo.behind = parsed.behind or 0
			repo.files = parsed.files
			repo.pending = false
			compute_git_line_stats(repo, repo.files, function(stats)
				if stale() then
					return
				end
				scan.apply_stats(repo.files, stats)
				on_done()
			end)
		end)
	end)
end

local function scan_svn_repo(rec, repo, job, on_done)
	local function stale()
		return (not rec.alive) or rec.scan_job ~= job
	end
	local function fail(message)
		clear_repo_status(repo, message)
		on_done()
	end
	svn_run(repo, { "info", "--xml", "--non-interactive", "--", "." }, 20000, function(info)
		if stale() then
			return
		end
		if info.status ~= 0 then
			return fail(proc_error(info, "Cannot read SVN info."))
		end
		local ok, parsed = pcall(scan.parse_svn_info, info.stdout or "")
		if not ok then
			return fail(parsed)
		end
		if parsed.revision == "" or util.path_key(parsed.wcroot) ~= util.path_key(repo.root) then
			return fail("This directory has no independent SVN checkout")
		end
		svn_run(repo, {
			"status",
			"--xml",
			"--ignore-externals",
			"--non-interactive",
			"--",
			".",
		}, 30000, function(status_result)
			if stale() then
				return
			end
			if status_result.status ~= 0 then
				return fail(proc_error(status_result, "Cannot read SVN status."))
			end
			local parsed_ok, files = pcall(scan.parse_svn_status, status_result.stdout or "")
			if not parsed_ok then
				return fail(files)
			end
			repo.error = ""
			repo.revision_display = "r" .. parsed.revision
			repo.branch_name = nil
			repo.tracking = ""
			repo.ahead = 0
			repo.behind = 0
			repo.files = files
			repo.pending = false
			compute_svn_line_stats(repo, files, function(stats)
				if stale() then
					return
				end
				scan.apply_stats(files, stats)
				on_done()
			end)
		end)
	end)
end

local function scan_files_repo(rec, repo, job, on_done)
	local function stale()
		return (not rec.alive) or rec.scan_job ~= job
	end
	local function finish(result)
		if stale() then
			return
		end
		if result.status ~= 0 and (result.stdout or "") == "" then
			clear_repo_status(repo, proc_error(result, "Cannot list the folder."))
			return on_done()
		end
		local files = {}
		for _, line in ipairs(util.lines(result.stdout or "")) do
			local path = line
			if util.starts_with(path, "./") then
				path = string.sub(path, 3)
			end
			if path ~= "" then
				table.insert(files, { path = util.to_slash(path), code = "", untracked = false })
				if #files >= FOLDER_FILE_LIMIT then
					break
				end
			end
		end
		repo.error = ""
		repo.revision_display = ""
		repo.branch_name = nil
		repo.tracking = ""
		repo.ahead = 0
		repo.behind = 0
		repo.files = files
		repo.pending = false
		on_done()
	end

	if tern.runtime.os == "windows" then
		local script = [[
$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = (Get-Item -LiteralPath '.').FullName.TrimEnd('\', '/')
$stack = New-Object System.Collections.Stack
$stack.Push($root)
$count = 0
while ($stack.Count -gt 0 -and $count -lt 2000) {
  $folder = $stack.Pop()
  foreach ($item in Get-ChildItem -LiteralPath $folder -Force) {
    if ($item.Name -eq '.git') { continue }
    if ([System.IO.Directory]::Exists($item.FullName)) { $stack.Push($item.FullName); continue }
    $count++
    [Console]::Out.WriteLine($item.FullName.Substring($root.Length + 1).Replace('\', '/'))
    if ($count -ge 2000) { break }
  }
}
]]
		local utf16 = {}
		for i = 1, #script do
			local byte = string.byte(script, i)
			table.insert(utf16, string.char(byte, 0))
		end
		local encoded = tern.base64.encode(table.concat(utf16))
		run_argv({ "powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded }, { cwd = repo.root, timeout_ms = 120000 }, finish)
	else
		run_argv({ "find", ".", "-type", "f", "-not", "-path", "./.git/*" }, { cwd = repo.root, timeout_ms = 120000 }, finish)
	end
end

local function scan_repo(rec, repo, job, on_done)
	if repo.kind == "git" then
		scan_git_repo(rec, repo, job, on_done)
	elseif repo.kind == "svn" then
		scan_svn_repo(rec, repo, job, on_done)
	elseif repo.kind == "files" then
		scan_files_repo(rec, repo, job, on_done)
	else
		clear_repo_status(repo, "Unsupported repository type: " .. tostring(repo.kind))
		on_done()
	end
end

-- Branch change scanning ----------------------------------------------------

local REF_FORMAT = "%(refname)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)%00%(upstream)"

local function split_nul_fields(line)
	local out = {}
	local pos = 1
	while true do
		local found = string.find(line, "\0", pos, true)
		if not found then
			table.insert(out, string.sub(line, pos))
			break
		end
		table.insert(out, string.sub(line, pos, found - 1))
		pos = found + 1
		if pos > #line then
			table.insert(out, "")
			break
		end
	end
	return out
end

local function load_branch_for_repo(rec, repo, job, done)
	local function stale()
		return (not rec.alive) or rec.branch_job ~= job
	end
	local finished = false
	local function finish(result)
		if finished then
			return
		end
		finished = true
		if stale() then
			return
		end
		repo.branch = result
		done()
	end
	local function fail(message)
		finish({
			loaded = true,
			loading = false,
			base = nil,
			point = nil,
			note = tostring(message),
			error = tostring(message),
			files = {},
			commits = 0,
			behind = 0,
		})
	end

	local function load_files(start)
		local files = {}
		local stats = {}
		local launching = true
		local pending = 0
		local parse_finished = false
		local first_error = nil

		local function maybe_finish()
			if launching or pending > 0 or parse_finished then
				return
			end
			parse_finished = true
			if stale() then
				return
			end
			if first_error then
				return fail(first_error)
			end
			scan.prune_conflict_stats(files, stats)
			scan.apply_stats(files, stats)
			for _, file in ipairs(repo.files or {}) do
				if file.untracked then
					table.insert(files, {
						path = file.path,
						code = "??",
						untracked = true,
						added = file.added,
						removed = file.removed,
						binary = file.binary == true,
					})
				end
			end
			finish({
				loaded = true,
				loading = false,
				base = start.base,
				point = start.point,
				behind = start.behind or 0,
				commits = start.commits or 0,
				note = "",
				error = "",
				files = files,
			})
		end

		local function launch(args, on_stdout)
			pending = pending + 1
			git_diff(repo, args, 20000, function(result)
				if stale() then
					return
				end
				if result.status ~= 0 then
					first_error = first_error or proc_error(result, "Cannot read branch changes.")
				else
					local ok, err = pcall(on_stdout, result.stdout or "")
					if not ok then
						first_error = first_error or tostring(err)
					end
				end
				pending = pending - 1
				maybe_finish()
			end)
		end

		launch({ "--no-renames", "--name-status", "-z", start.point }, function(text)
			if text ~= "" and string.sub(text, -1) ~= "\0" then
				error("Incomplete Git diff output", 0)
			end
			local entries = {}
			for _, record in ipairs(scan.split_nul(text)) do
				if record ~= "" then
					table.insert(entries, record)
				end
			end
			local index = 1
			while index < #entries do
				table.insert(files, {
					path = entries[index + 1],
					code = entries[index],
					untracked = false,
				})
				index = index + 2
			end
		end)
		launch({ "--no-renames", "--numstat", "-z", start.point }, function(text)
			if text ~= "" and string.sub(text, -1) ~= "\0" then
				error("Incomplete Git diff output", 0)
			end
			scan.parse_numstat(text, stats)
		end)

		launching = false
		if pending == 0 then
			maybe_finish()
		end
	end

	git_read(repo, { "symbolic-ref", "--quiet", "HEAD" }, 20000, function(head)
		if stale() then
			return
		end
		if head.status == 1 then
			return finish({
				loaded = true,
				loading = false,
				base = nil,
				point = nil,
				note = "Check out a branch to see what it changed.",
				error = "",
				files = {},
				commits = 0,
				behind = 0,
			})
		end
		if head.status ~= 0 then
			return fail(proc_error(head, "Cannot read the current Git branch."))
		end
		local branch = util.trim(head.stdout or "")
		local expected = repo.expected_branch ~= "" and repo.expected_branch or nil
		local ref_args = { "for-each-ref", "--format=" .. REF_FORMAT, branch }
		if expected then
			table.insert(ref_args, "refs/heads/" .. expected)
		end
		git_read(repo, ref_args, 20000, function(refs_result)
			if stale() then
				return
			end
			if refs_result.status ~= 0 then
				return fail(proc_error(refs_result, "Cannot read Git refs."))
			end
			local fields = {}
			for _, line in ipairs(util.lines(refs_result.stdout or "")) do
				if line ~= "" then
					local parts = split_nul_fields(line)
					if parts[1] and parts[1] ~= "" then
						fields[parts[1]] = parts
					end
				end
			end
			local current = fields[branch]
			local configured = expected and fields["refs/heads/" .. expected] or nil
			local candidates = {}
			local seen = {}
			local function add(candidate)
				if candidate and candidate ~= "" and not seen[candidate] then
					seen[candidate] = true
					table.insert(candidates, candidate)
				end
			end
			if expected then
				if configured and configured[3] == "." and configured[4] and configured[4] ~= "" then
					add(configured[4])
				elseif configured and configured[5] and util.starts_with(configured[5], "refs/remotes/") then
					add(configured[5])
				else
					local fallback = nil
					if configured and configured[3] and configured[3] ~= "" then
						fallback = configured[3]
					end
					if not fallback or fallback == "." then
						if current and current[3] and current[3] ~= "." and current[3] ~= "" then
							fallback = current[3]
						end
					end
					if not fallback or fallback == "" or fallback == "." then
						fallback = "origin"
					end
					add("refs/remotes/" .. fallback .. "/" .. expected)
					if fallback ~= "origin" then
						add("refs/remotes/origin/" .. expected)
					end
				end
				if configured then
					add("refs/heads/" .. expected)
				end
			elseif current then
				if current[3] == "." and current[4] and current[4] ~= "" then
					add(current[4])
				elseif current[5] and util.starts_with(current[5], "refs/remotes/") then
					add(current[5])
				end
			end

			local function find_base(base)
				git_read(repo, { "merge-base", "HEAD", base }, 20000, function(merge)
					if stale() then
						return
					end
					local label = scan.ref_label(base)
					if merge.status ~= 0 then
						return finish({
							loaded = true,
							loading = false,
							base = label,
							point = nil,
							note = "No common history with " .. label .. ".",
							error = "",
							files = {},
							commits = 0,
							behind = 0,
						})
					end
					local point = util.trim(merge.stdout or "")
					git_read(repo, { "rev-list", "--left-right", "--count", base .. "...HEAD" }, 20000, function(counts)
						if stale() then
							return
						end
						local behind, commits = 0, 0
						if counts.status == 0 then
							local left, right = string.match(util.trim(counts.stdout or ""), "^(%d+)%s+(%d+)$")
							behind = tonumber(left) or 0
							commits = tonumber(right) or 0
						end
						load_files({
							base = label,
							point = point,
							commits = commits,
							behind = behind,
						})
					end)
				end)
			end

			local candidate_index = 0
			local function try_next()
				if stale() then
					return
				end
				candidate_index = candidate_index + 1
				local candidate = candidates[candidate_index]
				if not candidate then
					local note
					if expected then
						note = "The configured branch " .. expected .. " is not in this checkout."
					else
						note = "This branch has no upstream to compare with."
					end
					return finish({
						loaded = true,
						loading = false,
						base = nil,
						point = nil,
						note = note,
						error = "",
						files = {},
						commits = 0,
						behind = 0,
					})
				end
				git_read(repo, { "rev-parse", "--verify", "--quiet", candidate .. "^{commit}" }, 20000, function(verify)
					if stale() then
						return
					end
					if verify.status == 0 then
						find_base(candidate)
					else
						try_next()
					end
				end)
			end
			try_next()
		end)
	end)
end

start_branch_load = function(rec)
	local state = rec.state
	if state.mode == "files" or state.scanning then
		return
	end
	local visible = visible_repos(state)
	local job = { repos = {} }
	rec.branch_job = job
	local git_repos = {}
	for _, repo in ipairs(visible) do
		if repo.kind ~= "git" then
			repo.branch = {
				loaded = true,
				loading = false,
				files = {},
				note = "Branch changes need a Git checkout.",
				commits = 0,
				behind = 0,
			}
		elseif repo.error ~= "" then
			repo.branch = {
				loaded = true,
				loading = false,
				files = {},
				note = repo.error,
				commits = 0,
				behind = 0,
			}
		else
			repo.branch = {
				loaded = false,
				loading = true,
				files = {},
				commits = 0,
				behind = 0,
				note = "",
			}
			table.insert(job.repos, repo)
			table.insert(git_repos, repo)
		end
	end

	if #git_repos == 0 then
		rec.branch_job = nil
		state.branch_loading = false
		resolve_waiters(rec)
		request_render(rec)
		return
	end

	state.branch_loading = true
	local index, active, done_count = 0, 0, 0
	local finished = false
	local function finish_job()
		if finished then
			return
		end
		finished = true
		if not rec.alive or rec.branch_job ~= job then
			return
		end
		rec.branch_job = nil
		state.branch_loading = false
		resolve_waiters(rec)
		request_render(rec)
	end
	local launch_next
	local function on_repo_done()
		active = active - 1
		done_count = done_count + 1
		request_render(rec)
		if done_count >= #git_repos then
			finish_job()
		else
			launch_next()
		end
	end
	launch_next = function()
		if not rec.alive or rec.branch_job ~= job or finished then
			return
		end
		if active >= STATUS_WORKERS or index >= #git_repos then
			return
		end
		index = index + 1
		local repo = git_repos[index]
		active = active + 1
		load_branch_for_repo(rec, repo, job, on_repo_done)
	end
	for _ = 1, math.min(STATUS_WORKERS, #git_repos) do
		launch_next()
	end
end

ensure_branch_loaded = function(rec)
	local state = rec.state
	if state.mode == "files" or state.file_scope ~= "branch" or state.scanning then
		return
	end
	if rec.branch_job then
		return
	end
	local missing = false
	for _, repo in ipairs(visible_repos(state)) do
		if repo.kind == "git" and repo.error == "" then
			if not repo.branch or not repo.branch.loaded then
				missing = true
				break
			end
		end
	end
	if missing then
		start_branch_load(rec)
	end
end

-- Diff loading --------------------------------------------------------------

local function untracked_patch(repo, file)
	local abs = util.join(repo.root, util.to_slash(file.path))
	local ok, text = pcall(tern.fs.read, abs, MAX_PREVIEW_BYTES)
	if not ok or type(text) ~= "string" then
		return nil, "No text preview for this file."
	end
	if scan.is_binary_text(text) then
		return nil, "Binary file."
	end
	local patch, reason = scan.synthetic_patch(text)
	if not patch then
		if reason == "empty" then
			return nil, "Empty file."
		end
		return nil, "No text preview for this file."
	end
	return patch, nil
end

local function compute_diff_for_entry(rec, entry, cb)
	local repo = entry.repo
	local file = entry.file
	local scope = entry.scope

	if repo.kind == "files" or file.untracked then
		local patch, note = untracked_patch(repo, file)
		cb({ patch = patch or "", note = note or "", error = "", binary = false })
		return
	end

	if repo.kind == "git" then
		if scope == "branch" and repo.branch and repo.branch.point then
			git_diff(repo, { repo.branch.point, "--", file.path }, 30000, function(result)
				if result.status ~= 0 then
					cb({ patch = "", note = "", error = proc_error(result, "Cannot read diff."), binary = false })
				else
					cb({ patch = result.stdout or "", note = "", error = "", binary = false })
				end
			end)
			return
		end

		local code = file.code or ""
		local want_staged = string.sub(code, 1, 1) ~= "."
		local want_unstaged = string.sub(code, 2, 2) ~= "."
		if not want_staged and not want_unstaged then
			cb({ patch = "", note = "No changes.", error = "", binary = false })
			return
		end
		local sections = { "", "" }
		local pending = 0
		local launching = true
		local finished = false
		local first_error = nil
		local function maybe_finish()
			if launching or pending > 0 or finished then
				return
			end
			finished = true
			if first_error then
				cb({ patch = "", note = "", error = first_error, binary = false })
				return
			end
			local parts = {}
			for _, section in ipairs(sections) do
				if section ~= "" then
					table.insert(parts, section)
				end
			end
			local patch = table.concat(parts, "\n")
			cb({ patch = patch, note = patch == "" and "No changes." or "", error = "", binary = false })
		end
		local function launch(index, extra)
			pending = pending + 1
			git_diff(repo, extra, 30000, function(result)
				if result.status ~= 0 then
					first_error = first_error or proc_error(result, "Cannot read diff.")
				else
					sections[index] = result.stdout or ""
				end
				pending = pending - 1
				maybe_finish()
			end)
		end
		if want_staged then
			launch(1, { "--cached", "--", file.path })
		end
		if want_unstaged then
			launch(2, { "--", file.path })
		end
		launching = false
		if pending == 0 then
			maybe_finish()
		end
		return
	end

	if repo.kind == "svn" then
		local path = util.to_slash(file.path)
		if string.find(path, "@", 1, true) then
			path = path .. "@"
		end
		svn_run(repo, {
			"diff",
			"--internal-diff",
			"--depth",
			"empty",
			"--non-interactive",
			"--",
			path,
		}, 30000, function(result)
			if result.status ~= 0 then
				cb({ patch = "", note = "", error = proc_error(result, "Cannot read diff."), binary = false })
			else
				local patch = result.stdout or ""
				cb({ patch = patch, note = patch == "" and "No changes." or "", error = "", binary = false })
			end
		end)
		return
	end

	cb({ patch = "", note = "", error = "Unsupported repository type: " .. tostring(repo.kind), binary = false })
end

local function read_source_for_entry(entry)
	local abs = util.join(entry.repo.root, util.to_slash(entry.file.path))
	local exists = false
	pcall(function()
		exists = tern.fs.exists(abs)
	end)
	if not exists then
		return nil, "File does not exist in the working tree."
	end
	local ok, text = pcall(tern.fs.read, abs, MAX_PREVIEW_BYTES)
	if not ok or type(text) ~= "string" then
		return nil, "Cannot read the file."
	end
	if scan.is_binary_text(text) then
		return nil, "Binary file."
	end
	return text, ""
end

local function finish_diff(rec, seq, result)
	if not rec.alive or rec.diff_seq ~= seq then
		return
	end
	local state = rec.state
	local meta = state.diff or {}
	state.diff = {
		loading = false,
		repo_id = meta.repo_id or "",
		repo_name = meta.repo_name or "",
		path = meta.path or "",
		scope = meta.scope or "",
		error = result.error or "",
		note = result.note or "",
		binary = result.binary == true,
		patch = result.patch or "",
		source = meta.source or "",
		source_error = meta.source_error or "",
	}
	local waiters = rec.diff_waiters
	rec.diff_waiters = {}
	if #waiters > 0 then
		local snap = make_snapshot(state, true)
		for _, waiter in ipairs(waiters) do
			if waiter.seq == seq then
				local ok, err = pcall(function()
					waiter.ev:reply(snap)
				end)
				if not ok then
					tern.log.warn("tern-tmr: diff waiter reply failed: " .. tostring(err))
				end
			else
				table.insert(rec.diff_waiters, waiter)
			end
		end
	end
	request_render(rec)
end

select_file_entry = function(rec, entry, ev)
	local state = rec.state
	local source, source_error = read_source_for_entry(entry)
	state.file_selected = entry.row_id
	state.diff = {
		loading = true,
		repo_id = entry.repo.id,
		repo_name = entry.repo.name,
		path = entry.file.path,
		scope = entry.scope,
		error = "",
		note = "",
		binary = entry.file.binary == true,
		patch = "",
		source = source or "",
		source_error = source_error or "",
	}
	rec.diff_seq = rec.diff_seq + 1
	local seq = rec.diff_seq
	if ev then
		table.insert(rec.diff_waiters, { ev = ev, seq = seq })
	end
	request_render(rec)
	if entry.file.binary then
		finish_diff(rec, seq, { patch = "", note = "Binary file.", error = "", binary = true })
		return true
	end
	local completed = false
	compute_diff_for_entry(rec, entry, function(result)
		if not rec.alive or rec.diff_seq ~= seq then
			return
		end
		finish_diff(rec, seq, result)
		completed = true
	end)
	return completed
end

local function open_entry_file(rec, entry)
	if not entry then
		return false
	end
	local abs = util.join(entry.repo.root, entry.file.path)
	local ok = pcall(function()
		rec.cx:open(abs)
	end)
	if not ok then
		pcall(function()
			rec.cx:toast("warning", "TMR", "Cannot open file: " .. tostring(entry.file.path))
		end)
	end
	return ok
end

local function resolve_diff_entry(rec, target)
	local state = rec.state
	local entry, needs_selection = find_entry_by_path(state, target)
	if not entry then
		return nil
	end
	if needs_selection or entry.scope ~= state.file_scope then
		state.selected = entry.repo.id
		state.file_scope = entry.scope
		state.file_selected = nil
		state.diff = nil
		if entry.scope == "branch" and (not entry.repo.branch or not entry.repo.branch.loaded) then
			ensure_branch_loaded(rec)
		end
	end
	return entry
end

local function resolve_open_path(rec, target)
	local state = rec.state
	local normalized = util.to_slash(target or "")
	if normalized == "" then
		return nil, "missing file path"
	end
	if util.is_absolute(normalized) then
		return util.normalize(normalized)
	end
	local selected_repo = find_selected_repo(state)
	if selected_repo then
		local candidate = util.join(selected_repo.root, normalized)
		local exists = false
		pcall(function()
			exists = tern.fs.exists(candidate)
		end)
		if exists then
			return candidate
		end
	end
	local entry = find_entry_by_path(state, normalized)
	if entry then
		return util.join(entry.repo.root, entry.file.path)
	end
	local base = state.workspace_root ~= "" and state.workspace_root or state.workspace
	if base ~= "" then
		local candidate = util.join(base, normalized)
		local exists = false
		pcall(function()
			exists = tern.fs.exists(candidate)
		end)
		if exists then
			return candidate
		end
	end
	return nil, "file not found: " .. tostring(target)
end

local function resolve_repo_by_target(state, target)
	if target ~= nil and target ~= "" then
		for _, repo in ipairs(state.repos) do
			if repo.id == target or repo.label == target or repo.name == target or util.path_key(repo.root) == util.path_key(target) then
				return repo
			end
		end
		local lowered = string.lower(target)
		for _, repo in ipairs(state.repos) do
			if string.lower(repo.name) == lowered or string.lower(repo.label) == lowered then
				return repo
			end
		end
		local index = tonumber(target)
		if index and index >= 1 and index <= #state.repos and math.floor(index) == index then
			return state.repos[index]
		end
		return nil, "unknown repository: " .. tostring(target)
	end
	local repo = find_selected_repo(state)
	if not repo then
		return nil, "select a repository first"
	end
	return repo
end

local function selected_git_repo(state)
	local repo = find_selected_repo(state)
	if repo and repo.kind == "git" and (repo.error == nil or repo.error == "") then
		return repo
	end
	return nil
end

local function request_git(rec, action, root, focus, ev, pending)
	local state = rec.state
	rec.git_seq = (rec.git_seq or 0) + 1
	local seq = rec.git_seq
	local params = {
		"action=" .. tostring(action),
		"pane=" .. tostring(state.pane),
		"req=" .. tostring(seq),
	}
	if type(root) == "string" and root ~= "" then
		table.insert(params, "root=" .. tern.base64.encode(root, { url = true }))
	end
	if focus then
		table.insert(params, "focus=1")
	end
	local uri = GIT_URL_PREFIX .. table.concat(params, "&")
	if pending == nil then
		pending = action == "toggle" or action == "open" or action == "close"
	end
	if ev then
		table.insert(rec.git_waiters, { ev = ev, req = seq, action = action })
	end
	if pending then
		state.git_pending = true
		rec.git_pending_req = seq
	end
	local ok, err = pcall(function()
		rec.cx:open(uri)
	end)
	if not ok then
		if pending then
			state.git_pending = false
			rec.git_pending_req = nil
		end
		if ev then
			for i = #rec.git_waiters, 1, -1 do
				if rec.git_waiters[i].ev == ev then
					table.remove(rec.git_waiters, i)
				end
			end
		end
		return false, "could not open Git block: " .. tostring(err)
	end
	request_render(rec)
	return true, nil, seq
end

local function refresh_linked_git(rec)
	local state = rec.state
	if not state.git_open then
		return false
	end
	return request_git(rec, "refresh", "", false, nil, false) == true
end

sync_linked_git = function(rec)
	local state = rec.state
	if not state.git_open then
		return false
	end
	local repo = selected_git_repo(state)
	if not repo then
		return false
	end
	if util.path_key(repo.root) == util.path_key(state.git_root or "") then
		return false
	end
	return request_git(rec, "sync", repo.root, false, nil, false) == true
end

local function toggle_git_block(rec)
	local state = rec.state
	if state.git_pending then
		return false, "Git block is busy"
	end
	local repo = find_selected_repo(state)
	if not repo then
		return false, "Select a Git repository first."
	end
	if repo.kind ~= "git" then
		return false, "Git block needs a Git checkout"
	end
	if repo.error and repo.error ~= "" then
		return false, repo.error
	end
	local active = state.git_open == true and util.path_key(state.git_root or "") == util.path_key(repo.root)
	if active then
		return request_git(rec, "close", repo.root, false, nil, true)
	end
	return request_git(rec, "open", repo.root, false, nil, true)
end

local function open_git_block(rec, target_repo, ev)
	local state = rec.state
	if state.git_pending then
		return false, "Git block is busy"
	end
	local repo, err = resolve_repo_by_target(state, target_repo)
	if not repo then
		return false, err
	end
	if repo.kind ~= "git" then
		return false, "repository is not a Git checkout: " .. repo.name
	end
	if repo.error and repo.error ~= "" then
		return false, repo.error
	end
	return request_git(rec, "open", repo.root, true, ev, true)
end

-- Scan job orchestration ----------------------------------------------------

start_scan = function(rec)
	rec.generation = rec.generation + 1
	local job = { generation = rec.generation }
	rec.scan_job = job
	rec.branch_job = nil
	local state = rec.state
	state.scanning = true
	state.branch_loading = false
	state.error = ""
	for _, repo in ipairs(state.repos) do
		repo.pending = true
		repo.branch = nil
	end

	local repos = state.repos
	if #repos == 0 then
		state.scanning = false
		normalize_selection(rec)
		resolve_waiters(rec)
		request_render(rec)
		return
	end

	local index, active, done_count = 0, 0, 0
	local finished = false
	local function finish_job()
		if finished then
			return
		end
		finished = true
		if not rec.alive or rec.scan_job ~= job then
			return
		end
		rec.scan_job = nil
		state.scanning = false
		normalize_selection(rec)
		if state.file_selected then
			local entry = find_entry_by_row(state, state.file_selected)
			if entry then
				select_file_entry(rec, entry, nil)
			else
				state.file_selected = nil
				state.diff = nil
				rec.diff_seq = rec.diff_seq + 1
			end
		end
		if state.file_scope == "branch" and state.mode ~= "files" then
			start_branch_load(rec)
		end
		local status_repo = selected_git_repo(state)
		request_git(rec, "status", status_repo and status_repo.root or "", false, nil, false)
		if not sync_linked_git(rec) then
			refresh_linked_git(rec)
		end
		sync_blocks_kv()
		resolve_waiters(rec)
		request_render(rec)
	end
	local launch_next
	local function on_repo_done()
		active = active - 1
		done_count = done_count + 1
		request_render(rec)
		if done_count >= #repos then
			finish_job()
		else
			launch_next()
		end
	end
	launch_next = function()
		if not rec.alive or rec.scan_job ~= job or finished then
			return
		end
		if active >= STATUS_WORKERS or index >= #repos then
			return
		end
		index = index + 1
		local repo = repos[index]
		active = active + 1
		scan_repo(rec, repo, job, on_repo_done)
	end
	for _ = 1, math.min(STATUS_WORKERS, #repos) do
		launch_next()
	end
end

-- Workspace discovery -------------------------------------------------------

local function finish_workspace_discovery(rec, result)
	local state = rec.state
	state.mode = result.mode or "error"
	state.workspace_root = result.workspace_root or state.workspace
	state.manifest_path = result.manifest_path or ""
	state.manifest_name = result.manifest_name or ""
	state.repos = result.repos or {}
	for _, repo in ipairs(state.repos) do
		repo.error = repo.error or ""
		repo.files = repo.files or {}
		repo.pending = true
		repo.revision_display = repo.revision_display or ""
		repo.branch_name = repo.branch_name
		repo.tracking = repo.tracking or ""
		repo.ahead = repo.ahead or 0
		repo.behind = repo.behind or 0
	end
	state.error = result.error or ""

	if not state.scope_explicit then
		local ok, stored = pcall(tern.kv.get, scope_kv_key(state))
		if ok and (stored == "all" or stored == "current") then
			state.scope = stored
		end
		state.scope_explicit = true
	end

	if state.mode == "files" then
		state.file_scope = "working"
	end
	sync_blocks_kv()
	if state.mode == "error" then
		state.scanning = false
		state.branch_loading = false
		resolve_waiters(rec)
		request_render(rec)
		return
	end
	start_scan(rec)
end

local function start_discovery(rec)
	rec.discovery_seq = (rec.discovery_seq or 0) + 1
	local discovery_seq = rec.discovery_seq
	local state = rec.state
	state.scanning = true
	state.branch_loading = false
	local start = state.workspace
	if start == "" then
		finish_workspace_discovery(rec, {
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
			finish_workspace_discovery(rec, {
				mode = "error",
				workspace_root = found.directory or start,
				manifest_path = found.path or "",
				manifest_name = "",
				repos = {},
				error = found.error,
			})
		else
			finish_workspace_discovery(rec, {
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

	run_argv({ "git", "--no-optional-locks", "rev-parse", "--show-toplevel" }, { cwd = start, timeout_ms = 15000 }, function(result)
		if not rec.alive or rec.discovery_seq ~= discovery_seq then
			return
		end
		if result.status == 0 then
			local root = util.normalize(util.trim(result.stdout or ""))
			if root ~= "" then
				local name = util.basename(root)
				finish_workspace_discovery(rec, {
					mode = "git",
					workspace_root = root,
					manifest_path = "",
					manifest_name = "",
					repos = {
						{
							id = name,
							label = name,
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
		local name = util.basename(start)
		finish_workspace_discovery(rec, {
			mode = "files",
			workspace_root = start,
			manifest_path = "",
			manifest_name = "",
			repos = {
				{
					id = name,
					label = name,
					name = name,
					root = start,
					kind = "files",
					expected_branch = "",
					revision = "",
				},
			},
			error = "",
		})
	end)
end

-- Write operations (update / rebase / branches) -----------------------------

local function prepare_write_repos(rec)
	local state = rec.state
	if state.mode == "tmr" then
		local path = state.manifest_path
		if path == "" then
			error("The TMR manifest is missing.", 0)
		end
		local ok, text = pcall(tern.fs.read, path, 4 * 1024 * 1024)
		if not ok then
			error("The TMR manifest is missing.", 0)
		end
		local directory = state.workspace_root ~= "" and state.workspace_root or util.parent_path(path) or ""
		local repos = manifest.read_projects(directory, text)
		return repos, true
	end
	local repos = {}
	for _, repo in ipairs(state.repos) do
		table.insert(repos, {
			id = repo.id,
			label = repo.label,
			name = repo.name,
			root = repo.root,
			kind = repo.kind,
			expected_branch = repo.expected_branch or "",
			revision = "",
		})
	end
	return repos, false
end

local function repos_in_directory(repos, directory)
	local out = {}
	for _, repo in ipairs(repos) do
		if util.path_within(repo.root, directory) then
			table.insert(out, repo)
		end
	end
	return out
end

local function resolve_write_targets(state, repos, is_tmr, target)
	local wanted = type(target) == "string" and util.trim(target) or ""
	if wanted == "" or wanted == "scope" then
		if is_tmr and state.scope == "current" then
			return repos_in_directory(repos, state.workspace)
		end
		return repos
	end
	if wanted == "all" then
		return repos
	end
	local matched = nil
	for _, repo in ipairs(repos) do
		if repo.id == wanted or repo.label == wanted or repo.name == wanted then
			matched = repo
			break
		end
	end
	if not matched then
		local lowered = string.lower(wanted)
		for _, repo in ipairs(repos) do
			if string.lower(repo.name) == lowered or string.lower(repo.label) == lowered or util.path_key(repo.root) == util.path_key(wanted) then
				matched = repo
				break
			end
		end
	end
	if not matched then
		local index = tonumber(wanted)
		if index and index >= 1 and index <= #repos and math.floor(index) == index then
			matched = repos[index]
		end
	end
	if not matched then
		error("unknown repository: " .. wanted, 0)
	end
	return { matched }
end

local function start_operation(rec, kind, target, ev)
	local state = rec.state
	if state.mode == "files" or state.mode == "loading" or state.mode == "error" then
		return false, "Updates need a TMR or Git workspace"
	end
	if state.scanning then
		return false, "workspace is still loading"
	end
	if state.operation_running then
		return false, "workspace is busy"
	end
	local key = write_key(state)
	if active_writes[key] ~= nil then
		return false, "workspace is busy"
	end
	local ok_prepare, repos_or_err, is_tmr = pcall(prepare_write_repos, rec)
	if not ok_prepare then
		return false, tostring(repos_or_err)
	end
	local repos = repos_or_err
	local ok_targets, targets_or_err = pcall(resolve_write_targets, state, repos, is_tmr, target)
	if not ok_targets then
		return false, tostring(targets_or_err)
	end
	local targets = targets_or_err
	if #targets == 0 then
		if is_tmr and state.scope == "current" then
			return false, "No TMR repositories in the current directory."
		end
		return false, "No repositories in tmr.yml."
	end

	local report = {
		kind = kind,
		running = true,
		rows = {},
		total = #targets,
		error = "",
	}
	state.report = report
	state.show_report = true
	state.branch_picker = nil
	state.operation_running = true
	active_writes[key] = rec.pane
	if ev then
		table.insert(rec.op_waiters, { ev = ev, kind = kind })
	end
	request_render(rec)

	spawn_coroutine(function(run_co)
		local running_label = kind == "update" and "Updating..." or "Rebasing..."
		for _, target_repo in ipairs(targets) do
			if not rec.alive then
				return
			end
			local row = {
				root = target_repo.root,
				label = target_repo.label or target_repo.name or target_repo.root,
				state = running_label,
				detail = "",
			}
			table.insert(report.rows, row)
			request_render(rec)
			local ok_run, outcome = pcall(function()
				if kind == "update" then
					return ops.update_repository(run_co, target_repo, repos)
				end
				return ops.rebase_repository(run_co, target_repo, repos)
			end)
			if not rec.alive then
				return
			end
			if ok_run and type(outcome) == "table" then
				row.state = outcome.state or "Completed"
				row.detail = outcome.detail or ""
			else
				row.state = "Failed"
				row.detail = tostring(outcome)
			end
			request_render(rec)
		end
		if not rec.alive then
			return
		end
		report.running = false
		state.operation_running = false
		if active_writes[key] == rec.pane then
			active_writes[key] = nil
		end
		request_render(rec)
		start_scan(rec)
	end, function(err)
		if not rec.alive then
			return
		end
		report.error = tostring(err)
		report.running = false
		state.operation_running = false
		if active_writes[key] == rec.pane then
			active_writes[key] = nil
		end
		request_render(rec)
		resolve_waiters(rec)
	end)
	return true
end

local function picker_matches(picker)
	local query = string.lower(util.trim(picker.query or ""))
	local out = {}
	for _, branch in ipairs(picker.branches or {}) do
		if query == "" or string.find(string.lower(branch.name or ""), query, 1, true) then
			table.insert(out, branch)
		end
	end
	return out
end

local function picker_selected_branch(picker)
	for _, branch in ipairs(picker.branches or {}) do
		if branch.ref == picker.selected_ref then
			return branch
		end
	end
	return nil
end

local function ensure_picker_selection(picker)
	if picker.selected_ref and picker_selected_branch(picker) then
		local matches = picker_matches(picker)
		for _, branch in ipairs(matches) do
			if branch.ref == picker.selected_ref then
				return
			end
		end
	end
	picker.selected_ref = nil
	for _, branch in ipairs(picker_matches(picker)) do
		if not branch.current then
			picker.selected_ref = branch.ref
			return
		end
	end
end

local function move_branch_selection(picker, delta)
	local matches = picker_matches(picker)
	if #matches == 0 then
		return false
	end
	local current = 0
	for i, branch in ipairs(matches) do
		if branch.ref == picker.selected_ref then
			current = i
			break
		end
	end
	local step = delta > 0 and 1 or -1
	local index = current
	while true do
		if index == 0 then
			index = delta > 0 and 1 or #matches
		else
			index = index + step
		end
		if index < 1 or index > #matches then
			return false
		end
		if not matches[index].current then
			break
		end
	end
	if matches[index].ref == picker.selected_ref then
		return false
	end
	picker.selected_ref = matches[index].ref
	return true
end

local function fetch_branches_async(rec, repo, cb)
	spawn_coroutine(function(run_co)
		local ok, result = pcall(ops.git_branches, run_co, repo)
		if not rec.alive then
			return
		end
		cb(ok, result)
	end, function(err)
		if rec.alive then
			cb(false, tostring(err))
		end
	end)
end

local function open_branch_picker(rec, repo_id)
	local state = rec.state
	if state.scanning then
		return false, "workspace is still loading"
	end
	if state.operation_running then
		return false, "workspace is busy"
	end
	local repo = find_repo(state, repo_id)
	if not repo then
		return false, "unknown repository: " .. tostring(repo_id)
	end
	if repo.kind ~= "git" then
		return false, "Branches need a Git checkout"
	end
	if repo.error and repo.error ~= "" then
		return false, repo.error
	end
	local picker = {
		repo_id = repo.id,
		loading = true,
		error = "",
		branches = {},
		query = "",
		selected_ref = nil,
		switching = false,
		switch_error = "",
	}
	state.branch_picker = picker
	state.show_report = false
	request_render(rec)
	fetch_branches_async(rec, repo, function(ok, result)
		if not rec.alive or state.branch_picker ~= picker then
			return
		end
		picker.loading = false
		if ok then
			picker.branches = result or {}
			ensure_picker_selection(picker)
		else
			picker.error = tostring(result)
		end
		request_render(rec)
	end)
	return true
end

local function perform_switch(rec, repo, branch, ev)
	local state = rec.state
	if state.scanning then
		return false, "workspace is still loading"
	end
	if state.operation_running then
		return false, "workspace is busy"
	end
	if repo.kind ~= "git" then
		return false, "Branch switching requires a Git checkout"
	end
	local key = write_key(state)
	if active_writes[key] ~= nil then
		return false, "workspace is busy"
	end
	state.operation_running = true
	active_writes[key] = rec.pane
	rec.last_switch_result = nil
	local picker = state.branch_picker
	if picker and picker.repo_id == repo.id then
		picker.switching = true
		picker.switch_error = ""
	end
	if ev then
		table.insert(rec.op_waiters, { ev = ev, kind = "switch" })
	end
	request_render(rec)

	local protection_repos = state.repos
	local display_name = branch.name or ""
	if branch.remote then
		display_name = string.match(display_name, "^[^/]+/(.+)$") or display_name
	end
	spawn_coroutine(function(run_co)
		local ok, result = pcall(ops.switch_git_branch, run_co, repo, branch, protection_repos)
		if not rec.alive then
			return
		end
		state.operation_running = false
		if active_writes[key] == rec.pane then
			active_writes[key] = nil
		end
		rec.last_switch_result = {
			ok = ok,
			error = ok and "" or tostring(result),
			repo_id = repo.id,
			name = display_name,
			ref = branch.ref or "",
		}
		if ok then
			state.branch_picker = nil
			state.selected = repo.id
			state.file_selected = nil
			state.diff = nil
			rec.diff_seq = rec.diff_seq + 1
			request_render(rec)
			start_scan(rec)
		else
			local error_text = tostring(result)
			if picker and state.branch_picker == picker then
				picker.switching = false
				picker.switch_error = error_text
			end
			request_render(rec)
			resolve_waiters(rec)
		end
	end, function(err)
		if not rec.alive then
			return
		end
		state.operation_running = false
		if active_writes[key] == rec.pane then
			active_writes[key] = nil
		end
		rec.last_switch_result = {
			ok = false,
			error = tostring(err),
			repo_id = repo.id,
			name = display_name,
			ref = branch.ref or "",
		}
		if picker and state.branch_picker == picker then
			picker.switching = false
			picker.switch_error = tostring(err)
		end
		request_render(rec)
		resolve_waiters(rec)
	end)
	return true
end

local function switch_selected_branch(rec)
	local state = rec.state
	local picker = state.branch_picker
	if not picker then
		return false
	end
	if picker.loading or picker.switching then
		return false
	end
	local branch = picker_selected_branch(picker)
	if not branch then
		picker.switch_error = "Select a branch first."
		request_render(rec)
		return false
	end
	if branch.current then
		return false
	end
	local repo = find_repo(state, picker.repo_id)
	if not repo then
		picker.switch_error = "The repository is gone."
		request_render(rec)
		return false
	end
	if repo.error and repo.error ~= "" then
		picker.switch_error = repo.error
		request_render(rec)
		return false
	end
	local ok, err = perform_switch(rec, repo, branch, nil)
	if not ok then
		picker.switch_error = err or "could not switch branch"
		request_render(rec)
	end
	return ok == true
end

local function find_branch_in_list(branches, wanted)
	if type(wanted) ~= "string" or wanted == "" then
		return nil
	end
	for _, branch in ipairs(branches) do
		if not branch.remote and (branch.name == wanted or branch.ref == wanted) then
			return branch
		end
	end
	for _, branch in ipairs(branches) do
		if branch.name == wanted or branch.ref == wanted then
			return branch
		end
	end
	local lowered = string.lower(wanted)
	for _, branch in ipairs(branches) do
		if string.lower(branch.name) == lowered or string.lower(branch.ref) == lowered then
			return branch
		end
	end
	for _, branch in ipairs(branches) do
		if branch.remote then
			local short = string.match(branch.name or "", "^[^/]+/(.+)$")
			if short and (short == wanted or string.lower(short) == lowered) then
				return branch
			end
		end
	end
	return nil
end

-- Commands ------------------------------------------------------------------

local function dispatch(rec, cmd, args, ev)
	local state = rec.state
	if cmd == "ping" then
		return { ok = true, plugin = PLUGIN_ID, version = VERSION }
	elseif cmd == "state" then
		return make_snapshot(state, false)
	elseif cmd == "wait" then
		if state.scanning or state.branch_loading or state.operation_running then
			table.insert(rec.waiters, ev)
			return nil
		end
		return make_snapshot(state, false)
	elseif cmd == "refresh" then
		if state.operation_running then
			return { ok = false, error = "workspace is busy" }
		end
		table.insert(rec.waiters, ev)
		start_discovery(rec)
		return nil
	elseif cmd == "scope" then
		local ok, err = set_scope(rec, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state, false)
	elseif cmd == "changes" then
		local ok, err = set_file_scope(rec, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state, false)
	elseif cmd == "mode" then
		local ok, err = set_diff_mode(rec, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state, false)
	elseif cmd == "close-preview" then
		state.file_selected = nil
		state.diff = nil
		rec.diff_seq = rec.diff_seq + 1
		request_render(rec)
		return make_snapshot(state, false)
	elseif cmd == "select" then
		local ok, err = set_selected(rec, tostring(args[1] or ""))
		if not ok then
			return { ok = false, error = err }
		end
		request_render(rec)
		return make_snapshot(state, false)
	elseif cmd == "diff" then
		local entry = resolve_diff_entry(rec, tostring(args[1] or ""))
		if not entry then
			return { ok = false, error = "file not found: " .. tostring(args[1] or "") }
		end
		local sync_done = select_file_entry(rec, entry, nil)
		if sync_done then
			return make_snapshot(state, true)
		end
		table.insert(rec.diff_waiters, { ev = ev, seq = rec.diff_seq })
		return nil
	elseif cmd == "open-file" then
		local path, err = resolve_open_path(rec, tostring(args[1] or ""))
		if not path then
			return { ok = false, error = err or "file not found" }
		end
		local ok, open_err = pcall(function()
			rec.cx:open(path)
		end)
		if not ok then
			return { ok = false, error = "could not open file: " .. tostring(open_err) }
		end
		local snap = make_snapshot(state, false)
		snap.opened = path
		return snap
	elseif cmd == "open-git" then
		local ok, err = open_git_block(rec, args[1] ~= nil and tostring(args[1]) or nil, ev)
		if not ok then
			return { ok = false, error = err or "cannot open Git block" }
		end
		return nil
	elseif cmd == "close-git" then
		if state.git_pending then
			return { ok = false, error = "Git block is busy" }
		end
		local root = ""
		if args[1] ~= nil and tostring(args[1]) ~= "" then
			local repo, err = resolve_repo_by_target(state, tostring(args[1]))
			if not repo then
				return { ok = false, error = err or "unknown repository" }
			end
			if repo.kind ~= "git" then
				return { ok = false, error = "Git block needs a Git checkout" }
			end
			root = repo.root
		else
			local repo = selected_git_repo(state)
			if repo then
				root = repo.root
			end
		end
		local ok, err = request_git(rec, "close", root, false, ev, true)
		if not ok then
			return { ok = false, error = err or "cannot close Git block" }
		end
		return nil
	elseif cmd == "toggle-git" then
		if state.git_pending then
			return { ok = false, error = "Git block is busy" }
		end
		local repo, err = resolve_repo_by_target(state, args[1] ~= nil and tostring(args[1]) or nil)
		if not repo then
			return { ok = false, error = err or "no repository" }
		end
		if repo.kind ~= "git" then
			return { ok = false, error = "Git block needs a Git checkout" }
		end
		if repo.error and repo.error ~= "" then
			return { ok = false, error = repo.error }
		end
		local ok, start_err = request_git(rec, "toggle", repo.root, false, ev, true)
		if not ok then
			return { ok = false, error = start_err or "cannot toggle Git block" }
		end
		return nil
	elseif cmd == "update" or cmd == "rebase" then
		local started, start_err = start_operation(rec, cmd, args[1] ~= nil and tostring(args[1]) or nil, ev)
		if not started then
			return { ok = false, error = start_err or "cannot start operation" }
		end
		return nil
	elseif cmd == "branches" then
		local repo, err = resolve_repo_by_target(state, args[1] ~= nil and tostring(args[1]) or nil)
		if not repo then
			return { ok = false, error = err or "no repository" }
		end
		if repo.kind ~= "git" then
			return { ok = false, error = "branches need a Git checkout" }
		end
		fetch_branches_async(rec, repo, function(ok, branches)
			local payload
			if not ok then
				payload = { ok = false, error = tostring(branches) }
			else
				local list = {}
				for _, branch in ipairs(branches or {}) do
					table.insert(list, {
						name = branch.name or "",
						ref = branch.ref or "",
						remote = branch.remote == true,
						current = branch.current == true,
					})
				end
				payload = { ok = true, repo = repo.id, branches = tern.json.array(list) }
			end
			local reply_ok, reply_err = pcall(function()
				ev:reply(payload)
			end)
			if not reply_ok then
				tern.log.warn("tern-tmr: branches reply failed: " .. tostring(reply_err))
			end
		end)
		return nil
	elseif cmd == "switch" then
		local wanted = tostring(args[1] or "")
		if wanted == "" then
			return { ok = false, error = "switch expects a branch name" }
		end
		local repo, err = resolve_repo_by_target(state, args[2] ~= nil and tostring(args[2]) or nil)
		if not repo then
			return { ok = false, error = err or "no repository" }
		end
		if repo.kind ~= "git" then
			return { ok = false, error = "Branch switching requires a Git checkout" }
		end
		if state.scanning then
			return { ok = false, error = "workspace is still loading" }
		end
		if state.operation_running then
			return { ok = false, error = "workspace is busy" }
		end
		fetch_branches_async(rec, repo, function(ok, branches)
			if not ok then
				pcall(function()
					ev:reply({ ok = false, error = tostring(branches) })
				end)
				return
			end
			local branch = find_branch_in_list(branches or {}, wanted)
			if not branch then
				pcall(function()
					ev:reply({ ok = false, error = "unknown branch: " .. wanted })
				end)
				return
			end
			if branch.current then
				pcall(function()
					ev:reply({ ok = false, error = "branch is already current: " .. tostring(branch.name) })
				end)
				return
			end
			local started, start_err = perform_switch(rec, repo, branch, ev)
			if not started then
				pcall(function()
					ev:reply({ ok = false, error = start_err or "could not switch branch" })
				end)
			end
		end)
		return nil
	end
	return { ok = false, error = "unknown command: " .. tostring(cmd) }
end

-- View builders -------------------------------------------------------------

local function build_sidebar(state, ui)
	local visible = visible_repos(state)
	local rows = {}
	if state.mode == "tmr" then
		local working_total = 0
		for _, repo in ipairs(visible) do
			working_total = working_total + #(repo.files or {})
		end
		table.insert(rows, {
			id = "all-changes",
			cells = {
				{ ui.span("All changes", "strong") },
				tostring(working_total),
			},
		})

		local branch_total = nil
		local all_loaded = true
		for _, repo in ipairs(visible) do
			if repo.kind == "git" and repo.error == "" then
				if not (repo.branch and repo.branch.loaded) then
					all_loaded = false
					break
				end
			end
		end
		if all_loaded then
			branch_total = 0
			for _, repo in ipairs(visible) do
				if repo.kind == "git" and repo.error == "" and repo.branch and repo.branch.loaded then
					branch_total = branch_total + #(repo.branch.files or {})
				end
			end
		end
		local branch_text
		if branch_total ~= nil then
			branch_text = tostring(branch_total)
		elseif state.branch_loading then
			branch_text = "..."
		else
			branch_text = "-"
		end
		table.insert(rows, {
			id = "branch-changes",
			cells = {
				{ ui.span("Branch changes", "strong") },
				{ ui.span(branch_text, "muted") },
			},
		})
	end

	for _, repo in ipairs(visible) do
		local count_cell
		if repo.error ~= "" then
			count_cell = { text = "error", tone = "error" }
		elseif repo.kind == "git" and state.file_scope == "branch" then
			if repo.branch and repo.branch.loaded then
				count_cell = tostring(#(repo.branch.files or {}))
			else
				count_cell = { ui.span("...", "muted") }
			end
		elseif state.mode ~= "files" and state.file_scope == "branch" and repo.kind ~= "git" then
			count_cell = { ui.span("-", "muted") }
		else
			count_cell = tostring(#(repo.files or {}))
		end
		local name_cell
		if repo.error ~= "" then
			name_cell = { text = { ui.span(repo.name, "strong") }, dot = "error" }
		else
			name_cell = { ui.span(repo.name, "strong") }
		end
		local title = repo.root
		if repo.kind == "git" and repo.branch_name and repo.branch_name ~= "" then
			title = repo.branch_name
			if repo.tracking and repo.tracking ~= "" then
				title = title .. "  " .. repo.tracking
			end
		end
		if repo.pending then
			title = title .. "  (reading)"
		end
		table.insert(rows, {
			id = "repo:" .. repo.id,
			cells = { name_cell, count_cell },
			title = title,
		})
	end

	local selected_id = nil
	if state.selected == "all-changes" or state.selected == "branch-changes" then
		selected_id = state.selected
	elseif state.selected ~= "" then
		selected_id = "repo:" .. state.selected
	end
	local table_node = ui.table({
		{ id = "name", head = "Workspace", grow = 1, truncate = "end" },
		{ id = "count", head = "", align = "end", mono = true },
	}, rows, {
		selectable = true,
		selected = selected_id,
		empty = "No repositories in this workspace.",
	})
	return ui.node("col", { key = "sidebar", gap = "sm" }, {
		ui.text({
			ui.span(state.mode == "tmr" and "Repositories" or (state.mode == "git" and "Repository" or "Folder"), "strong"),
			ui.span("  " .. tostring(#visible), "muted"),
		}),
		table_node,
	})
end

local function file_status_tone(file, repo_kind)
	if scan.is_conflict_code(file.code) then
		return "error"
	end
	if file.untracked then
		return "info"
	end
	if repo_kind == "svn" and file.code == "" then
		return "muted"
	end
	return "warning"
end

local function build_file_stats_cell(ui, repo, file)
	if file.binary then
		return { ui.span("Binary", "muted") }
	end
	if file.added ~= nil or file.removed ~= nil then
		local spans = {}
		if file.added ~= nil then
			table.insert(spans, ui.span("+" .. tostring(file.added), "success"))
		end
		if file.removed ~= nil then
			if #spans > 0 then
				table.insert(spans, " ")
			end
			table.insert(spans, ui.span("-" .. tostring(file.removed), "error"))
		end
		return spans
	end
	if repo.kind == "svn" then
		local code = file.code or ""
		if string.sub(code, 1, 1) == "." and string.sub(code, 2, 2) ~= "." and string.sub(code, 2, 2) ~= "S" then
			return { ui.span("Properties", "muted") }
		end
	end
	return { ui.span("-", "muted") }
end

local function build_files_pane(state, ui, entries)
	local selected = state.selected
	local repo = find_selected_repo(state)
	local title = "Files"
	local subtitle = ""
	local buttons = {}
	local empty_message = ""

	if state.mode == "tmr" and (selected == "all-changes" or selected == "branch-changes") then
		local branch = selected == "branch-changes"
		title = branch and "Branch changes" or "All changes"
		subtitle = tostring(#entries) .. (#entries == 1 and " file" or " files")
		buttons = {
			ui.button("Working tree", {
				size = "sm",
				on = not branch,
				actions = { click = "file-scope=working" },
			}),
			ui.button("Branch", {
				size = "sm",
				on = branch,
				actions = { click = "file-scope=branch" },
			}),
		}
		if branch and state.branch_loading then
			empty_message = "Reading branch changes..."
		elseif state.scanning and #entries == 0 then
			empty_message = "Reading repository status..."
		elseif #entries == 0 then
			empty_message = branch and "No branch changes." or "No local changes."
		end
	elseif repo then
		title = repo.name
		if repo.kind == "git" then
			local label = repo.revision_display or ""
			if repo.tracking and repo.tracking ~= "" then
				label = label .. " " .. repo.tracking
			end
			subtitle = label
			buttons = {
				ui.button("Working tree", {
					size = "sm",
					on = state.file_scope ~= "branch",
					actions = { click = "file-scope=working" },
				}),
				ui.button("Branch", {
					size = "sm",
					on = state.file_scope == "branch",
					actions = { click = "file-scope=branch" },
				}),
				ui.button("Branches...", {
					size = "sm",
					disabled = state.scanning == true or state.operation_running == true,
					actions = { click = "branches-open" },
				}),
			}
		else
			subtitle = repo.revision_display or ""
		end
		if repo.error ~= "" then
			empty_message = repo.error
		elseif state.file_scope == "branch" and repo.kind == "git" then
			if not repo.branch or repo.branch.loading then
				empty_message = "Reading the branch..."
			elseif repo.branch.note and repo.branch.note ~= "" then
				empty_message = repo.branch.note
			elseif repo.branch.error and repo.branch.error ~= "" then
				empty_message = repo.branch.error
			elseif #entries == 0 then
				empty_message = "No changes since the branch point."
			end
		elseif repo.pending and #entries == 0 then
			empty_message = state.mode == "files" and "Reading the folder..." or "Reading repository status..."
		elseif state.mode == "files" and #entries == 0 then
			empty_message = "This folder has no files."
		elseif #entries == 0 then
			empty_message = "No local changes."
		end
	else
		empty_message = "Select a workspace entry."
	end

	local aggregate = state.mode == "tmr" and (selected == "all-changes" or selected == "branch-changes")
	local cols = {
		{ id = "status", head = "", priority = 3, mono = true },
	}
	if aggregate then
		table.insert(cols, { id = "repo", head = "Repository", priority = 1, truncate = "end" })
	end
	table.insert(cols, { id = "path", head = "File", grow = 1, truncate = "middle" })
	table.insert(cols, { id = "stats", head = "+/-", align = "end", priority = 2, mono = true })

	local rows = {}
	for _, entry in ipairs(entries) do
		local file = entry.file
		local repo_for_file = entry.repo
		local label = scan.short_status(file, repo_for_file.kind)
		local detail = scan.status_detail(file, repo_for_file.kind)
		local cells = {}
		if label == "" then
			table.insert(cells, "")
		else
			table.insert(cells, { badge = { text = label, tone = file_status_tone(file, repo_for_file.kind) } })
		end
		if aggregate then
			table.insert(cells, { ui.span(repo_for_file.name, "muted") })
		end
		local path_cell = { text = { ui.span(file.path, "path") }, title = detail ~= "" and (detail .. " - " .. file.path) or file.path }
		table.insert(cells, path_cell)
		table.insert(cells, build_file_stats_cell(ui, repo_for_file, file))
		table.insert(rows, {
			id = entry.row_id,
			cells = cells,
			title = detail ~= "" and (detail .. " - " .. file.path) or file.path,
		})
	end

	local table_node = ui.table(cols, rows, {
		selectable = true,
		selected = state.file_selected,
		empty = empty_message,
	})

	local head_left = ui.row({
		ui.text({ ui.span(title, "strong") }),
		ui.text({ ui.span(subtitle, "muted") }),
	})
	local header = ui.node("row", {
		key = "files-head",
		gap = "sm",
		align = "center",
		justify = "between",
	}, { head_left, ui.row(buttons) })
	return ui.node("col", { key = "files-pane", gap = "sm" }, { header, table_node })
end

local function build_repo_detail_card(state, repo, ui)
	if not repo then
		return ui.card("Workspace", {
			ui.text({ ui.span("Select a workspace entry on the left to see its details.", "muted") }),
		})
	end
	local branch_text = repo.expected_branch or ""
	if branch_text == "" then
		branch_text = "-"
	end
	local current_branch = repo.revision_display or ""
	if repo.kind == "git" and repo.branch_name and repo.branch_name ~= "" then
		current_branch = repo.branch_name
		if repo.tracking and repo.tracking ~= "" then
			current_branch = current_branch .. "  " .. repo.tracking
		end
	end
	local children = {
		ui.kv({
			{ "Path", ui.span(repo.root, "mono") },
			{ "Workspace path", ui.span(repo.label, "mono") },
			{ "Type", repo.kind },
			{ "Branch", current_branch ~= "" and current_branch or "-" },
			{ "Expected branch", branch_text },
		}),
	}
	if repo.error and repo.error ~= "" then
		table.insert(children, ui.text({ ui.span(repo.error, "error") }))
	end
	if repo.branch and repo.branch.loaded and repo.branch.point then
		local count_text = tostring(repo.branch.commits or 0) .. " commit" .. ((repo.branch.commits or 0) == 1 and "" or "s")
		table.insert(children, ui.text({
			ui.span("Branch scope: ", "muted"),
			ui.span("vs " .. (repo.branch.base or "") .. " · " .. count_text, "muted"),
		}))
	end
	table.insert(children, ui.text({ ui.span("Select a file to preview its diff or source; Open file opens it in Tern.", "muted") }))
	local busy = state.scanning == true or state.operation_running == true
	if repo.kind == "git" then
		local git_active = state.git_open == true and util.path_key(state.git_root or "") == util.path_key(repo.root)
		local git_label = git_active and "Close Git block" or "Git block"
		table.insert(children, ui.row({
			ui.button(git_label, {
				size = "sm",
				on = git_active,
				busy = state.git_pending == true,
				disabled = state.git_pending == true,
				actions = { click = "open-git" },
			}),
			ui.button("Branches...", {
				size = "sm",
				disabled = busy or (repo.error and repo.error ~= "" and true or false),
				actions = { click = "branches-open" },
			}),
			ui.button("Update", {
				size = "sm",
				busy = state.report and state.report.running and state.report.kind == "update" or false,
				disabled = busy,
				actions = { click = "repo-update" },
			}),
			ui.button("Rebase", {
				size = "sm",
				busy = state.report and state.report.running and state.report.kind == "rebase" or false,
				disabled = busy,
				actions = { click = "repo-rebase" },
			}),
		}))
	elseif repo.kind == "svn" then
		table.insert(children, ui.row({
			ui.button("Update", {
				size = "sm",
				busy = state.report and state.report.running and state.report.kind == "update" or false,
				disabled = busy,
				actions = { click = "repo-update" },
			}),
		}))
	end
	return ui.card(ui.span(repo.name, "strong"), children, { meta = repo.label })
end

local function build_diff_pane(state, ui)
	local diff = state.diff
	local mode = state.diff_mode or "inline"
	if state.file_selected and diff then
		local repo = find_repo(state, diff.repo_id or "")
		local rel = diff.path or ""
		local head_spans = { ui.span(rel, "strong") }
		local meta_parts = {}
		if repo then
			table.insert(meta_parts, repo.name)
		end
		if diff.scope == "branch" then
			table.insert(meta_parts, "branch")
		end
		local body = {
			ui.node("row", { key = "diff-controls", gap = "sm", align = "center" }, {
				ui.button("Inline", {
					size = "sm",
					on = mode == "inline",
					actions = { click = "diff-mode=inline" },
				}),
				ui.button("Split", {
					size = "sm",
					on = mode == "split",
					actions = { click = "diff-mode=split" },
				}),
				ui.button("Source", {
					size = "sm",
					on = mode == "source",
					actions = { click = "diff-mode=source" },
				}),
				ui.button("Open file", {
					size = "sm",
					actions = { click = "open-file" },
				}),
				ui.button("Close", {
					size = "sm",
					title = "Close preview",
					actions = { click = "diff-close" },
				}),
			}),
		}
		if mode == "source" then
			if diff.loading then
				table.insert(body, ui.text({ ui.span("Reading file...", "muted") }))
			elseif diff.source_error and diff.source_error ~= "" then
				table.insert(body, ui.text({ ui.span(diff.source_error, "muted") }))
			elseif diff.source and diff.source ~= "" then
				local lang = string.match(rel, "%.([%w_]+)$")
				table.insert(body, ui.node("code", {
					key = "diff-source",
					text = diff.source,
					lang = lang,
					numbers = true,
				}))
			else
				table.insert(body, ui.text({ ui.span("No source available.", "muted") }))
			end
		elseif diff.loading then
			table.insert(body, ui.text({ ui.span("Reading diff...", "muted") }))
		elseif diff.error and diff.error ~= "" then
			table.insert(body, ui.text({ ui.span(diff.error, "error") }))
		elseif diff.patch and diff.patch ~= "" then
			table.insert(body, ui.node("diff", {
				key = "diff-preview",
				text = diff.patch,
				path = rel,
				mode = mode == "split" and "split" or "unified",
			}))
		else
			table.insert(body, ui.text({ ui.span(diff.note ~= "" and diff.note or "No changes.", "muted") }))
		end
		local scroll = ui.node("scroll", {
			key = "diff-scroll",
			role = "tmr.preview-scroll",
			grow = 1,
			min = { h = 0 },
			variant = "bar",
			bar = "auto",
		}, body)
		local card = ui.card(head_spans, { scroll }, {
			meta = table.concat(meta_parts, " / "),
			role = "tmr.preview-card",
		})
		return ui.node("col", {
			key = "diff-pane",
			role = "tmr.preview-pane",
			grow = 1,
			min = { h = 0 },
			gap = "sm",
		}, { card })
	end

	if state.mode == "tmr" and (state.selected == "all-changes" or state.selected == "branch-changes") then
		local branch = state.selected == "branch-changes"
		return ui.col({
			ui.card(branch and "Branch changes" or "All changes", {
				ui.text({ ui.span("Select a file on the left to preview its diff or source.", "muted") }),
			}),
		})
	end

	local repo = find_selected_repo(state)
	if repo then
		local workspace_card = ui.card("Workspace", {
			ui.kv({
				{ "Root", ui.span(state.workspace_root ~= "" and state.workspace_root or state.workspace, "mono") },
				{ "Manifest", state.manifest_path ~= "" and ui.span(state.manifest_path, "mono") or "-" },
				{ "Projects", tostring(#state.repos) },
			}),
		})
		return ui.col({ build_repo_detail_card(state, repo, ui), workspace_card })
	end
	return ui.col({
		ui.card("Workspace", {
			ui.text({ ui.span("Select a workspace entry on the left.", "muted") }),
		}),
	})
end

local function build_report_pane(state, ui)
	local report = state.report
	local run_label = report.kind == "rebase" and "Rebase" or "Update"
	local finished = 0
	local issues = 0
	for _, row in ipairs(report.rows or {}) do
		local row_state = row.state or ""
		if row_state ~= "Updating..." and row_state ~= "Rebasing..." then
			finished = finished + 1
			if row_state == "Failed" or row_state == "Conflicts" or row_state == "Skipped" then
				issues = issues + 1
			end
		end
	end
	local summary
	if report.running then
		summary = (report.kind == "rebase" and "Rebasing repositories" or "Updating repositories")
			.. " - " .. tostring(finished) .. " / " .. tostring(report.total or 0)
	else
		summary = run_label .. " results - " .. tostring(finished) .. " processed"
		if issues > 0 then
			summary = summary .. " - " .. tostring(issues) .. " need attention"
		end
	end

	local header = ui.node("row", {
		key = "report-head",
		gap = "sm",
		align = "center",
		justify = "between",
	}, {
		ui.text({ ui.span(summary, "strong") }),
		ui.button("Close", {
			size = "sm",
			disabled = report.running == true,
			actions = { click = "report-close" },
		}),
	})

	local children = { header }
	if report.running then
		local fraction = (report.total or 0) > 0 and finished / report.total or nil
		table.insert(children, ui.progress(fraction, summary))
	end
	if report.error and report.error ~= "" then
		table.insert(children, ui.text({ ui.span(report.error, "error") }))
	end

	local cards = {}
	for _, row in ipairs(report.rows or {}) do
		local row_state = row.state or ""
		local token = "success"
		if row_state == "Failed" or row_state == "Conflicts" then
			token = "error"
		elseif row_state == "Skipped" then
			token = "muted"
		elseif row_state == "Updating..." or row_state == "Rebasing..." then
			token = "warning"
		end
		local card_children = {}
		local detail = row.detail or ""
		if detail ~= "" then
			for _, line in ipairs(util.lines(detail)) do
				table.insert(card_children, ui.text(line ~= "" and line or " "))
			end
		end
		table.insert(cards, ui.card({
			ui.span(row.label or row.root or "", "strong"),
			ui.span("  " .. row_state, token),
		}, card_children))
	end
	local scroll = ui.node("scroll", { key = "report-scroll", grow = 1, gap = "sm" }, cards)
	table.insert(children, scroll)
	return ui.node("col", { key = "report-pane", grow = 1, gap = "sm" }, children)
end

local function build_branch_picker_pane(state, ui)
	local picker = state.branch_picker
	local repo = find_repo(state, picker.repo_id or "")
	local repo_name = repo and repo.name or tostring(picker.repo_id or "")
	local matches = picker_matches(picker)
	local header = ui.node("row", {
		key = "branches-head",
		gap = "sm",
		align = "center",
		justify = "between",
	}, {
		ui.text({ ui.span("Branches", "strong"), ui.span("  " .. repo_name, "muted") }),
		ui.button("Close", {
			size = "sm",
			disabled = picker.switching == true,
			actions = { click = "branch-close" },
		}),
	})

	local filter_text
	if picker.query and picker.query ~= "" then
		filter_text = ui.text({ ui.span("Filter: ", "muted"), ui.span(picker.query, "mono") })
	else
		filter_text = ui.text({ ui.span("Type to filter; Up/Down select; Enter switches; Esc closes.", "muted") })
	end

	local rows = {}
	for _, branch in ipairs(matches) do
		local kind_label = branch.current and "Current" or (branch.remote and "Remote-tracking" or "Local")
		local tone = branch.current and "accent" or "muted"
		local name_cell = branch.current and { ui.span(branch.name, "strong") } or branch.name
		table.insert(rows, {
			id = "branch:" .. tostring(branch.ref or branch.name),
			cells = {
				name_cell,
				{ ui.span(kind_label, tone) },
			},
			disabled = picker.switching == true,
			title = branch.ref or branch.name,
		})
	end
	local selected_row = picker.selected_ref and ("branch:" .. picker.selected_ref) or nil
	local table_node = ui.table({
		{ id = "name", head = "Branch", grow = 1, truncate = "middle" },
		{ id = "kind", head = "Kind", priority = 1 },
	}, rows, {
		selectable = true,
		selected = selected_row,
		empty = picker.loading and "Reading branches..."
			or ((picker.error and picker.error ~= "") and picker.error or "No matching branches."),
	})

	local selected_branch = picker_selected_branch(picker)
	local footer_left = selected_branch
		and ui.text({ ui.span(selected_branch.name, "mono") })
		or ui.text({ ui.span("Select a branch", "muted") })
	local switch_label = picker.switching and "Switching..."
		or (selected_branch and selected_branch.remote and "Track and switch" or "Switch")
	local switch_disabled = picker.loading == true
		or picker.switching == true
		or not selected_branch
		or selected_branch.current == true
		or state.scanning == true
		or state.operation_running == true
	local footer = ui.node("row", {
		key = "branches-foot",
		gap = "sm",
		align = "center",
		justify = "between",
	}, {
		footer_left,
		ui.button(switch_label, {
			size = "sm",
			busy = picker.switching == true,
			disabled = switch_disabled,
			actions = { click = "branch-switch" },
		}),
	})

	local children = { header, filter_text }
	if picker.error and picker.error ~= "" then
		table.insert(children, ui.text({ ui.span(picker.error, "error") }))
	end
	local scroll = ui.node("scroll", { key = "branches-scroll", grow = 1 }, { table_node })
	table.insert(children, scroll)
	if picker.switch_error and picker.switch_error ~= "" then
		table.insert(children, ui.text({ ui.span(picker.switch_error, "error") }))
	end
	table.insert(children, footer)
	return ui.node("col", { key = "branch-picker", grow = 1, gap = "sm" }, children)
end

local function handle_branch_picker_key(rec, key)
	local state = rec.state
	local picker = state.branch_picker
	if not picker then
		return false
	end
	local name = key.name
	if name == "escape" then
		if picker.switching then
			return false
		end
		state.branch_picker = nil
		return true
	elseif name == "up" then
		if picker.switching then
			return false
		end
		if move_branch_selection(picker, -1) then
			picker.switch_error = ""
			return true
		end
		return false
	elseif name == "down" then
		if picker.switching then
			return false
		end
		if move_branch_selection(picker, 1) then
			picker.switch_error = ""
			return true
		end
		return false
	elseif name == "enter" then
		return switch_selected_branch(rec)
	elseif name == "backspace" then
		if picker.switching then
			return false
		end
		local query = picker.query or ""
		if query == "" then
			return false
		end
		local index = #query
		while index > 1 do
			local byte = string.byte(query, index)
			if byte and byte >= 128 and byte < 192 then
				index = index - 1
			else
				break
			end
		end
		picker.query = string.sub(query, 1, index - 1)
		picker.switch_error = ""
		ensure_picker_selection(picker)
		return true
	elseif key.text and #key.text > 0 and not key.ctrl and not key.alt and not key.meta then
		if picker.switching then
			return false
		end
		picker.query = (picker.query or "") .. key.text
		picker.switch_error = ""
		ensure_picker_selection(picker)
		return true
	end
	return false
end

local function build_view(state, cx)
	local ui = tern.ui
	local children = {}
	local mode_title = state.mode == "git" and "Git" or (state.mode == "files" and "Files" or "TMR")
	local meta_text = state.workspace_root ~= "" and state.workspace_root or state.workspace
	if meta_text == "" then
		meta_text = "(no workspace directory)"
	end

	local head_left = ui.row({
		ui.text({ ui.span(mode_title, "title"), ui.span("  " .. meta_text, "muted") }),
		ui.badge(mode_label(state.mode), mode_tone(state.mode)),
	})
	local right_children = {}
	local write_busy = state.scanning == true or state.operation_running == true
	if state.mode == "tmr" then
		table.insert(right_children, ui.button("All repositories", {
			size = "sm",
			on = state.scope ~= "current",
			disabled = write_busy,
			actions = { click = "scope=all" },
		}))
		table.insert(right_children, ui.button("Current directory", {
			size = "sm",
			on = state.scope == "current",
			disabled = write_busy,
			actions = { click = "scope=current" },
		}))
	end
	table.insert(right_children, ui.button("Refresh", {
		size = "sm",
		busy = state.scanning == true or state.branch_loading == true,
		disabled = state.operation_running == true,
		actions = { click = "refresh" },
	}))
	if state.mode == "tmr" or state.mode == "git" then
		local updating = state.report and state.report.running and state.report.kind == "update"
		local rebasing = state.report and state.report.running and state.report.kind == "rebase"
		local update_label = "Update"
		local rebase_label = "Rebase"
		if state.mode == "tmr" then
			if state.scope == "current" then
				update_label = "Update in scope"
				rebase_label = "Rebase in scope"
			else
				update_label = "Update all"
				rebase_label = "Rebase all"
			end
		end
		if updating then
			update_label = "Updating..."
		end
		if rebasing then
			rebase_label = "Rebasing..."
		end
		table.insert(right_children, ui.button(update_label, {
			size = "sm",
			busy = updating == true,
			disabled = write_busy,
			actions = { click = "op=update" },
		}))
		table.insert(right_children, ui.button(rebase_label, {
			size = "sm",
			busy = rebasing == true,
			disabled = write_busy,
			actions = { click = "op=rebase" },
		}))
	end
	table.insert(children, ui.node("row", {
		key = "head",
		gap = "md",
		align = "center",
		justify = "between",
	}, { head_left, ui.row(right_children) }))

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
	elseif state.show_report and state.report then
		table.insert(children, build_report_pane(state, ui))
	elseif state.branch_picker then
		table.insert(children, build_branch_picker_pane(state, ui))
	else
		local entries = displayed_entries(state)
		local sidebar = build_sidebar(state, ui)
		local files_pane = build_files_pane(state, ui, entries)
		local diff_pane = build_diff_pane(state, ui)
		table.insert(children, ui.node("split", {
			key = "body",
			role = "tmr.body",
			grow = 1,
			sizes = { 0.24, 0.36, 0.40 },
			min = { "18ch", "24ch", "28ch" },
		}, {
			ui.col({ sidebar }),
			ui.col({ files_pane }),
			ui.col({ diff_pane }),
		}))
	end

	local legend
	if state.branch_picker then
		legend = ui.row({
			ui.text({
				ui.span("type", "key"),
				" filter   ",
				ui.span("up/down", "key"),
				" select   ",
				ui.span("enter", "key"),
				" switch   ",
				ui.span("esc", "key"),
				" close",
			}),
		})
	elseif state.show_report and state.report then
		legend = ui.row({
			ui.text({
				ui.span("esc", "key"),
				" close report",
			}),
		})
	else
		legend = ui.row({
			ui.text({
				ui.span("j/k", "key"),
				" select   ",
				ui.span("tab", "key"),
				" files   ",
				ui.span("w", "key"),
				" working   ",
				ui.span("b", "key"),
				" branch   ",
				ui.span("enter", "key"),
				" open   ",
				ui.span("r", "key"),
				" refresh",
			}),
		})
	end
	local dock = ui.col({ legend })
	return {
		main = ui.node("col", { gap = "md" }, children),
		dock = dock,
	}
end

local function select_sidebar_item(rec, item_id)
	local ok = set_selected(rec, item_id)
	if ok then
		rec.state.focus = "repos"
	end
	return ok
end

local function move_selection(rec, delta)
	local state = rec.state
	if state.focus == "files" then
		local entries = displayed_entries(state)
		if #entries == 0 then
			return false
		end
		local current = 0
		for i, entry in ipairs(entries) do
			if entry.row_id == state.file_selected then
				current = i
				break
			end
		end
		local target = current
		if target == 0 then
			target = delta > 0 and 1 or #entries
		else
			target = math.max(1, math.min(#entries, target + delta))
		end
		if target == current then
			return false
		end
		select_file_entry(rec, entries[target], nil)
		return true
	end

	local items = sidebar_items(state)
	if #items == 0 then
		return false
	end
	local current = 0
	for i, item in ipairs(items) do
		if item.id == state.selected then
			current = i
			break
		end
	end
	local target = current
	if target == 0 then
		target = delta > 0 and 1 or #items
	else
		target = math.max(1, math.min(#items, target + delta))
	end
	if target == current then
		return false
	end
	if set_selected(rec, items[target].id) then
		return true
	end
	return false
end

-- Block definition ----------------------------------------------------------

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
			file_scope = "working",
			focus = "repos",
			file_selected = nil,
			diff = nil,
			scanning = true,
			branch_loading = false,
			error = "",
			report = nil,
			show_report = false,
			branch_picker = nil,
			operation_running = false,
			git_open = false,
			git_pane = nil,
			git_root = "",
			git_pending = false,
			diff_mode = "inline",
		}
		if saved then
			if saved.scope == "all" or saved.scope == "current" then
				state.scope = saved.scope
				state.scope_explicit = true
			end
			if type(saved.selected) == "string" then
				state.selected = saved.selected
			end
			if saved.file_scope == "working" or saved.file_scope == "branch" then
				state.file_scope = saved.file_scope
			end
			if DIFF_MODES[saved.diff_mode or ""] then
				state.diff_mode = saved.diff_mode
			end
		end

		local rec = {
			pane = cx.pane,
			state = state,
			cx = cx,
			alive = true,
			initialized = false,
			generation = 0,
			discovery_seq = 0,
			scan_job = nil,
			branch_job = nil,
			diff_seq = 0,
			waiters = {},
			diff_waiters = {},
			op_waiters = {},
			git_waiters = {},
			git_seq = 0,
			git_ack = 0,
			git_pending_req = nil,
			window_key = "",
			last_switch_result = nil,
			last_active = tern.now(),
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
		rec.last_active = tern.now()
		if key.ctrl or key.alt or key.meta then
			return false
		end
		if state.branch_picker then
			return handle_branch_picker_key(rec, key)
		end
		local name = key.name
		if state.show_report and state.report then
			if name == "escape" and not state.report.running then
				state.show_report = false
				return true
			end
			return false
		end
		if name == "r" then
			if state.operation_running then
				return false
			end
			start_discovery(rec)
			return true
		elseif name == "w" then
			local ok = set_file_scope(rec, "working")
			return ok == true
		elseif name == "b" then
			local ok = set_file_scope(rec, "branch")
			return ok == true
		elseif name == "tab" or name == "right" then
			if state.focus ~= "files" then
				state.focus = "files"
				return true
			end
			return false
		elseif name == "left" or name == "escape" then
			if state.focus == "files" then
				state.focus = "repos"
				return true
			end
			return false
		elseif name == "enter" then
			if state.focus ~= "files" then
				state.focus = "files"
				return true
			end
			local entry = state.file_selected and find_entry_by_row(state, state.file_selected) or nil
			if not entry then
				local entries = displayed_entries(state)
				if #entries > 0 then
					select_file_entry(rec, entries[1], nil)
					return true
				end
				return false
			end
			return open_entry_file(rec, entry)
		elseif name == "j" or name == "down" then
			return move_selection(rec, 1)
		elseif name == "k" or name == "up" then
			return move_selection(rec, -1)
		elseif name == "home" then
			if state.focus == "repos" then
				local ok = select_sidebar_item(rec, sidebar_items(state)[1] and sidebar_items(state)[1].id or "")
				return ok == true
			end
			return false
		elseif name == "end" then
			if state.focus == "repos" then
				local items = sidebar_items(state)
				local ok = items[#items] and select_sidebar_item(rec, items[#items].id)
				return ok == true
			end
			return false
		end
		return false
	end,

	event = function(state, ev, cx)
		local rec = blocks[state.pane]
		if not rec then
			return
		end
		rec.cx = cx
		rec.last_active = tern.now()
		if ev.ev == "select" or ev.ev == "activate" then
			local item = ev.item
			if type(item) ~= "string" then
				return
			end
			if state.branch_picker then
				if util.starts_with(item, "branch:") then
					local ref = string.sub(item, 8)
					state.branch_picker.selected_ref = ref
					state.branch_picker.switch_error = ""
					if ev.ev == "activate" then
						switch_selected_branch(rec)
					end
				end
				return
			end
			if item == "all-changes" or item == "branch-changes" then
				state.focus = "repos"
				set_selected(rec, item)
			elseif util.starts_with(item, "repo:") then
				state.focus = "repos"
				set_selected(rec, string.sub(item, 6))
			elseif util.starts_with(item, "file:") then
				state.focus = "files"
				local entry = find_entry_by_row(state, item)
				if entry then
					select_file_entry(rec, entry, nil)
				end
			end
		elseif ev.ev == "action" then
			if ev.act == "scope" then
				set_scope(rec, tostring(ev.value or ""))
			elseif ev.act == "refresh" then
				if not state.operation_running then
					start_discovery(rec)
				end
			elseif ev.act == "file-scope" then
				set_file_scope(rec, tostring(ev.value or ""))
			elseif ev.act == "diff-mode" then
				local mode = tostring(ev.value or "")
				if DIFF_MODES[mode] then
					state.diff_mode = mode
				end
			elseif ev.act == "diff-close" then
				state.file_selected = nil
				state.diff = nil
				rec.diff_seq = rec.diff_seq + 1
			elseif ev.act == "open-file" then
				local entry = state.file_selected and find_entry_by_row(state, state.file_selected) or nil
				if entry then
					open_entry_file(rec, entry)
				end
			elseif ev.act == "open-git" then
				local ok, err = toggle_git_block(rec)
				if not ok then
					pcall(function()
						rec.cx:toast("warning", "TMR", tostring(err or "Select a Git repository first."))
					end)
				end
			elseif ev.act == "op" then
				local kind = tostring(ev.value or "")
				if kind == "update" or kind == "rebase" then
					local started, err = start_operation(rec, kind, nil, nil)
					if not started then
						pcall(function()
							rec.cx:toast("warning", "TMR", tostring(err or "cannot start operation"))
						end)
					end
				end
			elseif ev.act == "repo-update" or ev.act == "repo-rebase" then
				local repo = find_selected_repo(state)
				if repo then
					local kind = ev.act == "repo-update" and "update" or "rebase"
					local started, err = start_operation(rec, kind, repo.id, nil)
					if not started then
						pcall(function()
							rec.cx:toast("warning", "TMR", tostring(err or "cannot start operation"))
						end)
					end
				end
			elseif ev.act == "branches-open" then
				local repo = find_selected_repo(state)
				if repo then
					local opened, err = open_branch_picker(rec, repo.id)
					if not opened then
						pcall(function()
							rec.cx:toast("warning", "TMR", tostring(err or "cannot open branches"))
						end)
					end
				end
			elseif ev.act == "branch-close" then
				if state.branch_picker and not state.branch_picker.switching then
					state.branch_picker = nil
				end
			elseif ev.act == "branch-switch" then
				switch_selected_branch(rec)
			elseif ev.act == "report-close" then
				if state.report and not state.report.running then
					state.show_report = false
				end
			end
		end
	end,

	save = function(state)
		return {
			workspace = state.workspace,
			scope = state.scope,
			selected = state.selected,
			file_scope = state.file_scope,
			diff_mode = state.diff_mode,
		}
	end,

	unmount = function(state, cx)
		local rec = blocks[state.pane]
		if rec then
			local open_dir = tern.plugin.data .. "/cli/open"
			pcall(tern.fs.mkdir, open_dir)
			local id = "detach-" .. tostring(state.pane) .. "-" .. tostring(math.floor(tern.now()))
			local payload = {
				id = id,
				op = "git-detach",
				args = { tostring(state.pane) },
				window = rec.window_key or "",
			}
			local ok_enc, text = pcall(tern.json.encode, payload)
			if ok_enc then
				local ok_write, write_err = pcall(tern.fs.write, open_dir .. "/" .. id .. ".json", text)
				if not ok_write then
					tern.log.warn("tern-tmr: could not write detach request: " .. tostring(write_err))
				end
			end
			rec.alive = false
			blocks[state.pane] = nil
			local key = write_key(state)
			if active_writes[key] == rec.pane then
				active_writes[key] = nil
			end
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
	if data.op == "git-state" then
		local pane = tonumber(data.pane)
		local rec = pane and blocks[pane] or nil
		if not rec or not rec.alive then
			return { ok = false, error = "no TMR block open" }
		end
		local state = rec.state
		local req = tonumber(data.req) or 0
		if req > 0 and req < (rec.git_ack or 0) then
			return { ok = true }
		end
		if req > (rec.git_ack or 0) then
			rec.git_ack = req
		end
		if type(data.window) == "string" then
			rec.window_key = data.window
		end
		state.git_open = data.open == true
		if state.git_open then
			state.git_pane = tonumber(data.git_pane)
			state.git_root = type(data.root) == "string" and data.root or ""
		else
			state.git_pane = nil
			state.git_root = ""
		end
		if state.git_pending and (req == 0 or req >= (rec.git_pending_req or 0)) then
			state.git_pending = false
			rec.git_pending_req = nil
		end
		if #rec.git_waiters > 0 then
			local remaining = {}
			local snap = nil
			for _, waiter in ipairs(rec.git_waiters) do
				if waiter.req <= req then
					snap = snap or make_snapshot(state, false)
					local payload = snap
					if waiter.action == "open" then
						payload = {}
						for k, v in pairs(snap) do
							payload[k] = v
						end
						payload.opened_git = state.git_open == true
					end
					if waiter.action == "close" or waiter.action == "toggle" then
						payload = {}
						for k, v in pairs(snap) do
							payload[k] = v
						end
						payload.closed_git = state.git_open ~= true
					end
					local ok, err = pcall(function()
						waiter.ev:reply(payload)
					end)
					if not ok then
						tern.log.warn("tern-tmr: git waiter reply failed: " .. tostring(err))
					end
				else
					table.insert(remaining, waiter)
				end
			end
			rec.git_waiters = remaining
		end
		request_render(rec)
		return { ok = true }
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

-- CLI request queue --------------------------------------------------------

local CLI_REQUEST_DIR = tern.plugin.data .. "/cli/requests"
local CLI_RESPONSE_DIR = tern.plugin.data .. "/cli/responses"
local CLI_POLL_MS = 100
local CLI_MAX_PER_TICK = 8
local CLI_ID_PATTERN = "^[%w_%-]+$"

pcall(tern.fs.mkdir, CLI_REQUEST_DIR)
pcall(tern.fs.mkdir, CLI_RESPONSE_DIR)

local function cli_write_response(id, payload)
	local ok, encoded = pcall(tern.json.encode, payload)
	if not ok then
		tern.log.warn("tern-tmr: could not encode CLI response: " .. tostring(encoded))
		return
	end
	local write_ok, write_err = pcall(tern.fs.write, CLI_RESPONSE_DIR .. "/" .. id .. ".json", encoded)
	if not write_ok then
		tern.log.warn("tern-tmr: could not write CLI response: " .. tostring(write_err))
	end
end

local function pick_cli_block(wanted_pane)
	if wanted_pane then
		local rec = blocks[wanted_pane]
		if rec and rec.alive then
			return rec
		end
	end
	local best = nil
	for _, rec in pairs(blocks) do
		if rec.alive and (not best or (rec.last_active or 0) > (best.last_active or 0)) then
			best = rec
		end
	end
	return best
end

local function process_cli_file(name, path)
	local id = string.gsub(name, "%.json$", "")
	if not string.match(id, CLI_ID_PATTERN) then
		return
	end
	local read_ok, text = pcall(tern.fs.read, path, 64 * 1024)
	if not read_ok then
		pcall(tern.fs.remove, path)
		cli_write_response(id, { ok = false, error = "cannot read request: " .. tostring(text) })
		return
	end
	local decode_ok, request = pcall(tern.json.decode, text)
	if not decode_ok or type(request) ~= "table" then
		pcall(tern.fs.remove, path)
		cli_write_response(id, { ok = false, error = "invalid request JSON" })
		return
	end
	pcall(tern.fs.remove, path)
	local op = request.op
	if type(op) ~= "string" or op == "" then
		cli_write_response(id, { ok = false, error = "missing request op" })
		return
	end
	if op == "open" then
		cli_write_response(id, { ok = false, error = "open is handled by a Tern window" })
		return
	end
	if op == "ping" then
		cli_write_response(id, { ok = true, plugin = PLUGIN_ID, version = VERSION })
		return
	end
	local rec = pick_cli_block(type(request.pane) == "number" and request.pane or nil)
	if not rec then
		cli_write_response(id, { ok = false, error = "no TMR block open (run `tmr open` first)" })
		return
	end
	local args = request.args
	if type(args) ~= "table" then
		args = {}
	end
	local ev = {
		reply = function(self, payload)
			cli_write_response(id, payload)
		end,
	}
	local ok, result = pcall(dispatch, rec, op, args, ev)
	if not ok then
		cli_write_response(id, { ok = false, error = tostring(result) })
	elseif type(result) == "table" then
		cli_write_response(id, result)
	end
	-- nil means the command answers asynchronously through ev:reply.
end

local function cli_tick()
	local ok, err = pcall(function()
		local names = tern.fs.list(CLI_REQUEST_DIR)
		if type(names) ~= "table" then
			return
		end
		local handled = 0
		for _, name in ipairs(names) do
			if handled >= CLI_MAX_PER_TICK then
				break
			end
			if string.sub(name, -5) == ".json" then
				handled = handled + 1
				local file_ok, file_err = pcall(process_cli_file, name, CLI_REQUEST_DIR .. "/" .. name)
				if not file_ok then
					tern.log.warn("tern-tmr: CLI request failed: " .. tostring(file_err))
				end
			end
		end
	end)
	if not ok then
		tern.log.warn("tern-tmr: CLI poll failed: " .. tostring(err))
	end
	tern.timer(CLI_POLL_MS, cli_tick)
end

tern.timer(CLI_POLL_MS, cli_tick)

tern.log.info("tern-tmr host ready (plugin data: " .. tostring(tern.plugin.data) .. ")")
