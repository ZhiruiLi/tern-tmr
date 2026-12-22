-- Window half of tern-tmr: registers the `Open TMR` command, opens the TMR
-- block beside the focused pane, and bridges `tmr` CLI requests to the host
-- half through the plugin data directory.

local util = require("./lib/util")

local PLUGIN_ID = "tern-tmr"
local VERSION = "0.1.0"
local BLOCK_KIND = "tern-tmr.tmr"

local BRIDGE_DIR = tern.plugin.data .. "/cli"
local REQUEST_DIR = BRIDGE_DIR .. "/open"
local RESPONSE_DIR = BRIDGE_DIR .. "/responses"
local POLL_MS = 120
local MAX_PER_TICK = 8
local MAX_REQUEST_BYTES = 64 * 1024
local ID_PATTERN = "^[%w_%-]+$"
local GIT_URL_PREFIX = "tern-tmr://git?"
local close_linked_for_detach
local check_linked_git

pcall(tern.fs.mkdir, REQUEST_DIR)
pcall(tern.fs.mkdir, RESPONSE_DIR)

local function focused_dir(cx)
	local pane = cx.session:focused()
	if pane then
		local info = cx.session:pane(pane)
		if info and type(info.cwd) == "string" and info.cwd ~= "" then
			return util.normalize(info.cwd)
		end
	end
	return ""
end

local function blocks_registry()
	local ok, value = pcall(tern.kv.get, "tmr_blocks")
	if ok and type(value) == "table" then
		return value
	end
	return {}
end

local function open_tmr(cx, dir)
	local target = util.normalize(dir or "")
	if target == "" then
		target = focused_dir(cx)
	end

	if target ~= "" then
		local registry = blocks_registry()
		local ok, panes = pcall(function()
			return cx.session:panes()
		end)
		if ok and type(panes) == "table" then
			for _, info in ipairs(panes) do
				if info.block == BLOCK_KIND and not info.parked then
					local entry = registry[tostring(info.pane)]
					local root = entry and type(entry.workspace_root) == "string" and entry.workspace_root or ""
					local matched = false
					if root ~= "" then
						if util.path_within(target, root) or util.path_within(root, target) then
							matched = true
						end
					end
					if matched then
						local focus_ok = pcall(function()
							cx.layout:focus(info.pane)
						end)
						if focus_ok then
							return info.pane, true, nil
						end
					end
				end
			end
		end
	end

	local pane = cx:new_block(BLOCK_KIND, { target }, "beside")
	if not pane then
		return nil, false, "TMR block is not available (is the plugin ready?)"
	end
	return pane, false, nil
end

local function write_response(id, payload)
	local encoded_ok, encoded = pcall(tern.json.encode, payload)
	if not encoded_ok then
		tern.log.warn("tern-tmr: could not encode CLI response: " .. tostring(encoded))
		return
	end
	local ok, err = pcall(tern.fs.write, RESPONSE_DIR .. "/" .. id .. ".json", encoded)
	if not ok then
		tern.log.warn("tern-tmr: could not write CLI response: " .. tostring(err))
	end
end

local function pick_tmr_pane(cx, wanted)
	if type(wanted) == "number" then
		local ok, info = pcall(function()
			return cx.session:pane(wanted)
		end)
		if ok and info and info.block == BLOCK_KIND and not info.parked then
			return wanted
		end
	end

	local focused = cx.session:focused()
	local focused_tab = nil
	if focused then
		local ok, info = pcall(function()
			return cx.session:pane(focused)
		end)
		if ok and info and info.block == BLOCK_KIND and not info.parked then
			return focused
		end
		local tab_ok, tab = pcall(function()
			return cx.session:tab_of(focused)
		end)
		if tab_ok then
			focused_tab = tab
		end
	end

	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok or type(panes) ~= "table" then
		return nil
	end
	local fallback = nil
	for _, info in ipairs(panes) do
		if info.block == BLOCK_KIND and not info.parked then
			if info.focused then
				return info.pane
			end
			if focused_tab ~= nil and info.tab == focused_tab then
				fallback = fallback or info.pane
			elseif fallback == nil then
				fallback = info.pane
			end
		end
	end
	return fallback
end

local function process_request(cx, name, path)
	local id = string.gsub(name, "%.json$", "")
	if not string.match(id, ID_PATTERN) then
		return
	end
	local ok_read, text = pcall(tern.fs.read, path, MAX_REQUEST_BYTES)
	if not ok_read then
		pcall(tern.fs.remove, path)
		write_response(id, { ok = false, error = "cannot read request: " .. tostring(text) })
		return
	end
	local ok_decode, request = pcall(tern.json.decode, text)
	if not ok_decode or type(request) ~= "table" then
		pcall(tern.fs.remove, path)
		write_response(id, { ok = false, error = "invalid request JSON" })
		return
	end

	local my_key = cx:window_key()
	local target_window = type(request.window) == "string" and request.window or ""
	if target_window ~= my_key then
		-- Belongs to another Tern window; leave it there.
		return
	end

	-- This window owns the request; remove it first so the next tick cannot
	-- process it twice while an answer is in flight.
	pcall(tern.fs.remove, path)

	local op = request.op
	if type(op) ~= "string" or op == "" then
		write_response(id, { ok = false, error = "missing request op" })
		return
	end
	local args = request.args
	if type(args) ~= "table" then
		args = {}
	end

	if op == "git-detach" then
		local tmr_pane = tonumber(args[1])
		if tmr_pane and close_linked_for_detach then
			close_linked_for_detach(cx, tmr_pane)
		end
		return
	elseif op == "ping" then
		write_response(id, {
			ok = true,
			plugin = PLUGIN_ID,
			version = VERSION,
			window = my_key,
		})
		return
	elseif op == "open" then
		local dir = type(args[1]) == "string" and args[1] or ""
		local pane, reused, err = open_tmr(cx, dir)
		if pane then
			write_response(id, { ok = true, pane = pane, reused = reused, window = my_key })
		else
			write_response(id, { ok = false, error = err or "could not open TMR block" })
		end
		return
	end

	write_response(id, { ok = false, error = "unsupported window request: " .. tostring(op) })
end

local function tick(cx)
	local ok, err = pcall(function()
		if cx == nil then
			return
		end
		local names = tern.fs.list(REQUEST_DIR)
		if type(names) ~= "table" then
			return
		end
		local handled = 0
		for _, name in ipairs(names) do
			if handled >= MAX_PER_TICK then
				break
			end
			if string.sub(name, -5) == ".json" then
				handled = handled + 1
				local path = REQUEST_DIR .. "/" .. name
				local req_ok, req_err = pcall(process_request, cx, name, path)
				if not req_ok then
					tern.log.warn("tern-tmr: CLI request failed: " .. tostring(req_err))
				end
			end
		end
	end)
	if cx and check_linked_git then
		pcall(check_linked_git, cx)
	end
	if not ok then
		tern.log.warn("tern-tmr: CLI poll failed: " .. tostring(err))
	end
	tern.timer(POLL_MS, tick)
end

tern.command({
	id = "open",
	title = "Open TMR",
	description = "Open the TMR multi-repo workspace panel beside the focused pane",
	icon = "branch",
	group = "TMR",
	run = function(cx)
		local pane, _reused, err = open_tmr(cx, "")
		if not pane then
			cx:toast("error", "TMR", err or "could not open TMR block")
		end
	end,
})

-- Linked native Git block integration ----------------------------------------

local linked_git = {} -- TMR pane id -> { pane = git pane id, root = canonical root }
local git_queues = {} -- TMR pane id -> { current = job | nil, pending = { job } }
local git_last_req = {} -- TMR pane id -> last request sequence

local function path_same(a, b)
	if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then
		return false
	end
	return util.path_key(a) == util.path_key(b)
end

local function pane_exists(cx, pane)
	if type(pane) ~= "number" then
		return false
	end
	local ok, info = pcall(function()
		return cx.session:pane(pane)
	end)
	return ok and info ~= nil
end

local function git_pane_root(cx, pane)
	if not pane_exists(cx, pane) then
		return nil
	end
	local ok, read = pcall(function()
		return cx.session:read(pane)
	end)
	if ok and type(read) == "table" and type(read.root) == "string" and read.root ~= "" then
		return util.normalize(read.root)
	end
	local info_ok, info = pcall(function()
		return cx.session:pane(pane)
	end)
	if info_ok and type(info) == "table" and type(info.path) == "string" and info.path ~= "" then
		return util.normalize(info.path)
	end
	return ""
end

local function linked_entry(cx, tmr_pane)
	local entry = linked_git[tmr_pane]
	if not entry then
		return nil
	end
	if not pane_exists(cx, entry.pane) then
		linked_git[tmr_pane] = nil
		return nil
	end
	local info_ok, info = pcall(function()
		return cx.session:pane(entry.pane)
	end)
	if not info_ok or type(info) ~= "table" or info.kind ~= "git" then
		linked_git[tmr_pane] = nil
		return nil
	end
	local root = git_pane_root(cx, entry.pane)
	if root and root ~= "" then
		entry.root = root
	end
	return entry
end

local function find_tab_git(cx, tmr_pane, wanted_root)
	if not pane_exists(cx, tmr_pane) then
		return nil
	end
	local tab_ok, tab = pcall(function()
		return cx.session:tab_of(tmr_pane)
	end)
	if not tab_ok or tab == nil then
		return nil
	end
	local panes_ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not panes_ok or type(panes) ~= "table" then
		return nil
	end
	for _, info in ipairs(panes) do
		if info.kind == "git" and info.tab == tab and not info.parked and info.pane ~= tmr_pane then
			local root = git_pane_root(cx, info.pane)
			if root and root ~= "" and path_same(root, wanted_root) then
				return info.pane, root
			end
		end
	end
	return nil
end

local function resolve_linked_git(cx, tmr_pane, wanted_root)
	local entry = linked_entry(cx, tmr_pane)
	if entry then
		local root = git_pane_root(cx, entry.pane) or entry.root or ""
		if root ~= "" then
			entry.root = root
		end
		return entry.pane, root
	end
	if wanted_root and wanted_root ~= "" then
		local pane, root = find_tab_git(cx, tmr_pane, wanted_root)
		if pane then
			linked_git[tmr_pane] = { pane = pane, root = root }
			return pane, root
		end
	end
	return nil, nil
end

local function forget_git_pane(git_pane)
	for tmr_pane, entry in pairs(linked_git) do
		if entry.pane == git_pane then
			linked_git[tmr_pane] = nil
		end
	end
end

local function report_git_state(cx, tmr_pane, req, is_open, git_pane, root)
	local data = {
		op = "git-state",
		pane = tmr_pane,
		req = type(req) == "number" and req or 0,
		open = is_open == true,
	}
	local ok_key, window_key = pcall(function()
		return cx:window_key()
	end)
	if ok_key and type(window_key) == "string" then
		data.window = window_key
	end
	if is_open then
		data.git_pane = git_pane
		data.root = root or ""
	end
	local ok, aw = pcall(function()
		return cx.hosts:send(nil, data)
	end)
	if ok and aw then
		pcall(function()
			aw:next(function() end)
		end)
	end
end

local function report_linked(cx, tmr_pane, req)
	local entry = linked_entry(cx, tmr_pane)
	if entry then
		local root = git_pane_root(cx, entry.pane) or entry.root or ""
		report_git_state(cx, tmr_pane, req, true, entry.pane, root)
	else
		report_git_state(cx, tmr_pane, req, false, nil, nil)
	end
end

local function refresh_git_pane(cx, git_pane, keep_focus, restore_to)
	local before = cx.session:focused()
	local ok, err = pcall(function()
		cx.layout:focus(git_pane)
		cx:action("git.refresh")
	end)
	if not ok then
		tern.log.warn("tern-tmr: Git block refresh failed: " .. tostring(err))
	end
	if not keep_focus then
		local target = restore_to
		if target == nil then
			target = before
		end
		if target and target ~= git_pane and pane_exists(cx, target) then
			pcall(function()
				cx.layout:focus(target)
			end)
		end
	end
	return ok, err
end

local function close_git_pane(cx, tmr_pane, git_pane)
	local prev = cx.session:focused()
	forget_git_pane(git_pane)
	pcall(function()
		cx.layout:close(git_pane)
	end)
	if prev == git_pane and pane_exists(cx, tmr_pane) then
		pcall(function()
			cx.layout:focus(tmr_pane)
		end)
	end
end

close_linked_for_detach = function(cx, tmr_pane)
	local entry = linked_git[tmr_pane]
	linked_git[tmr_pane] = nil
	git_queues[tmr_pane] = nil
	git_last_req[tmr_pane] = nil
	if entry and pane_exists(cx, entry.pane) then
		pcall(function()
			cx.layout:close(entry.pane)
		end)
	end
end

check_linked_git = function(cx)
	local gone = {}
	for tmr_pane, entry in pairs(linked_git) do
		local ok, info = pcall(function()
			return cx.session:pane(entry.pane)
		end)
		if not ok or type(info) ~= "table" or info.kind ~= "git" then
			table.insert(gone, tmr_pane)
		end
	end
	for _, tmr_pane in ipairs(gone) do
		linked_git[tmr_pane] = nil
		if pane_exists(cx, tmr_pane) then
			report_git_state(cx, tmr_pane, git_last_req[tmr_pane] or 0, false, nil, nil)
		end
	end
end

local function git_toast(cx, message)
	if cx then
		pcall(function()
			cx:toast("error", "TMR", message)
		end)
	end
end

local function open_git_for_root(cx, tmr_pane, root, want_focus, req, finish, restore_to)
	local ok_call, aw = pcall(function()
		return cx.git:repo(root)
	end)
	if not ok_call or not aw then
		git_toast(cx, "Cannot open Git block: " .. tostring(aw))
		report_linked(cx, tmr_pane, req)
		finish(cx)
		return
	end
	aw:next(function(repo, repo_err, cx2)
		if repo_err or not repo then
			if cx2 then
				git_toast(cx2, "Cannot open Git block: " .. tostring(repo_err or "unknown error"))
				report_linked(cx2, tmr_pane, req)
				finish(cx2)
			else
				finish()
			end
			return
		end
		if not cx2 or not pane_exists(cx2, tmr_pane) then
			finish(cx2)
			return
		end
		local previous = cx2.session:focused()
		pcall(function()
			cx2.layout:focus(tmr_pane)
		end)
		local open_ok, open_aw = pcall(function()
			return cx2.git:open(repo, { how = "default" })
		end)
		if not open_ok or not open_aw then
			local target = restore_to or previous
			if target and target ~= tmr_pane and pane_exists(cx2, target) then
				pcall(function()
					cx2.layout:focus(target)
				end)
			end
			git_toast(cx2, "Cannot open Git block: " .. tostring(open_aw))
			report_linked(cx2, tmr_pane, req)
			finish(cx2)
			return
		end
		open_aw:next(function(git_pane, open_err, cx3)
			if not cx3 then
				finish()
				return
			end
			if open_err or not git_pane then
				local target = restore_to or previous
				if target and target ~= tmr_pane and pane_exists(cx3, target) then
					pcall(function()
						cx3.layout:focus(target)
					end)
				end
				git_toast(cx3, "Cannot open Git block: " .. tostring(open_err or "unknown error"))
				report_linked(cx3, tmr_pane, req)
				finish(cx3)
				return
			end
			if not pane_exists(cx3, tmr_pane) then
				if pane_exists(cx3, git_pane) then
					pcall(function()
						cx3.layout:close(git_pane)
					end)
				end
				finish(cx3)
				return
			end
			local canonical = type(repo.root) == "string" and repo.root ~= "" and util.normalize(repo.root) or util.normalize(root)
			linked_git[tmr_pane] = { pane = git_pane, root = canonical }
			if not want_focus then
				local target = restore_to or previous
				if target == nil or target == git_pane then
					target = tmr_pane
				end
				if target ~= git_pane and pane_exists(cx3, target) then
					pcall(function()
						cx3.layout:focus(target)
					end)
				end
			end
			report_linked(cx3, tmr_pane, req)
			finish(cx3)
		end)
	end)
end

local function retarget_git(cx, tmr_pane, git_pane, root, want_focus, req, finish, restore_to)
	local ok_call, aw = pcall(function()
		return cx.git:repo(root)
	end)
	if not ok_call or not aw then
		git_toast(cx, "Cannot switch Git block: " .. tostring(aw))
		report_linked(cx, tmr_pane, req)
		finish(cx)
		return
	end
	aw:next(function(repo, repo_err, cx2)
		if repo_err or not repo then
			if cx2 then
				git_toast(cx2, "Cannot switch Git block: " .. tostring(repo_err or "unknown error"))
				report_linked(cx2, tmr_pane, req)
				finish(cx2)
			else
				finish()
			end
			return
		end
		if not cx2 or not pane_exists(cx2, tmr_pane) or not pane_exists(cx2, git_pane) then
			if cx2 then
				forget_git_pane(git_pane)
				if pane_exists(cx2, tmr_pane) then
					report_linked(cx2, tmr_pane, req)
				end
				finish(cx2)
			else
				finish()
			end
			return
		end
		local previous = restore_to or cx2.session:focused()
		pcall(function()
			cx2.layout:focus(git_pane)
		end)
		local open_ok, open_aw = pcall(function()
			return cx2.git:open(repo, { how = "replace" })
		end)
		if not open_ok or not open_aw then
			if previous and previous ~= git_pane and pane_exists(cx2, previous) then
				pcall(function()
					cx2.layout:focus(previous)
				end)
			end
			git_toast(cx2, "Cannot switch Git block: " .. tostring(open_aw))
			report_linked(cx2, tmr_pane, req)
			finish(cx2)
			return
		end
		open_aw:next(function(new_pane, open_err, cx3)
			if not cx3 then
				finish()
				return
			end
			if open_err or not new_pane then
				if previous and previous ~= git_pane and pane_exists(cx3, previous) then
					pcall(function()
						cx3.layout:focus(previous)
					end)
				end
				git_toast(cx3, "Cannot switch Git block: " .. tostring(open_err or "unknown error"))
				report_linked(cx3, tmr_pane, req)
				finish(cx3)
				return
			end
			if not pane_exists(cx3, tmr_pane) then
				if pane_exists(cx3, new_pane) then
					pcall(function()
						cx3.layout:close(new_pane)
					end)
				end
				finish(cx3)
				return
			end
			local canonical = type(repo.root) == "string" and repo.root ~= "" and util.normalize(repo.root) or util.normalize(root)
			linked_git[tmr_pane] = { pane = new_pane, root = canonical }
			refresh_git_pane(cx3, new_pane, want_focus == true, previous)
			report_linked(cx3, tmr_pane, req)
			finish(cx3)
		end)
	end)
end

local function execute_git_job(cx, tmr_pane, job, finish)
	if not pane_exists(cx, tmr_pane) then
		linked_git[tmr_pane] = nil
		finish(cx)
		return
	end
	local action = job.action or ""
	local root = job.root or ""
	local req = job.req or 0
	local restore_to = cx.session:focused()
	if action == "status" then
		resolve_linked_git(cx, tmr_pane, root ~= "" and root or nil)
		report_linked(cx, tmr_pane, req)
		finish(cx)
		return
	elseif action == "refresh" then
		local git_pane = resolve_linked_git(cx, tmr_pane, root ~= "" and root or nil)
		if not git_pane then
			report_git_state(cx, tmr_pane, req, false, nil, nil)
			finish(cx)
			return
		end
		refresh_git_pane(cx, git_pane, job.focus == true, restore_to)
		report_linked(cx, tmr_pane, req)
		finish(cx)
		return
	elseif action == "close" then
		local git_pane = resolve_linked_git(cx, tmr_pane, root ~= "" and root or nil)
		if git_pane then
			close_git_pane(cx, tmr_pane, git_pane)
		end
		report_git_state(cx, tmr_pane, req, false, nil, nil)
		finish(cx)
		return
	elseif action == "toggle" then
		local git_pane, pane_root = resolve_linked_git(cx, tmr_pane, root ~= "" and root or nil)
		if git_pane then
			if root == "" or path_same(pane_root, root) then
				close_git_pane(cx, tmr_pane, git_pane)
				report_git_state(cx, tmr_pane, req, false, nil, nil)
				finish(cx)
				return
			end
			retarget_git(cx, tmr_pane, git_pane, root, job.focus == true, req, finish, restore_to)
			return
		end
		if root == "" then
			report_git_state(cx, tmr_pane, req, false, nil, nil)
			finish(cx)
			return
		end
		open_git_for_root(cx, tmr_pane, root, job.focus == true, req, finish, restore_to)
		return
	elseif action == "open" then
		if root == "" then
			report_git_state(cx, tmr_pane, req, false, nil, nil)
			finish(cx)
			return
		end
		local git_pane, pane_root = resolve_linked_git(cx, tmr_pane, root)
		if git_pane then
			if not path_same(pane_root, root) then
				retarget_git(cx, tmr_pane, git_pane, root, job.focus == true, req, finish, restore_to)
				return
			end
			refresh_git_pane(cx, git_pane, job.focus == true, restore_to)
			report_linked(cx, tmr_pane, req)
			finish(cx)
			return
		end
		open_git_for_root(cx, tmr_pane, root, job.focus == true, req, finish, restore_to)
		return
	elseif action == "sync" then
		local git_pane, pane_root = resolve_linked_git(cx, tmr_pane, root ~= "" and root or nil)
		if not git_pane then
			report_git_state(cx, tmr_pane, req, false, nil, nil)
			finish(cx)
			return
		end
		if root ~= "" and not path_same(pane_root, root) then
			retarget_git(cx, tmr_pane, git_pane, root, false, req, finish, restore_to)
			return
		end
		refresh_git_pane(cx, git_pane, false, restore_to)
		report_linked(cx, tmr_pane, req)
		finish(cx)
		return
	end
	report_linked(cx, tmr_pane, req)
	finish(cx)
end

local pump_git_queue

local function finish_git_job(tmr_pane, job, finish_cx, fallback_cx)
	local q = git_queues[tmr_pane]
	if q and q.current == job then
		q.current = nil
	end
	if not q or #q.pending == 0 then
		return
	end
	local use_cx = finish_cx or fallback_cx
	if use_cx then
		local ok = pcall(function()
			pump_git_queue(tmr_pane, use_cx)
		end)
		if ok then
			return
		end
	end
	tern.timer(0, function(timer_cx)
		pump_git_queue(tmr_pane, timer_cx)
	end)
end

pump_git_queue = function(tmr_pane, cx)
	if cx == nil then
		return
	end
	local q = git_queues[tmr_pane]
	if not q or q.current then
		return
	end
	local job = table.remove(q.pending, 1)
	if not job then
		return
	end
	q.current = job
	local done = false
	local function finish(finish_cx)
		if done then
			return
		end
		done = true
		finish_git_job(tmr_pane, job, finish_cx, cx)
	end
	local ok, err = pcall(execute_git_job, cx, tmr_pane, job, finish)
	if not ok then
		tern.log.warn("tern-tmr: git job failed: " .. tostring(err))
		finish(cx)
	end
end

local function enqueue_git_job(cx, tmr_pane, job)
	git_last_req[tmr_pane] = job.req or git_last_req[tmr_pane] or 0
	local q = git_queues[tmr_pane]
	if not q then
		q = { current = nil, pending = {} }
		git_queues[tmr_pane] = q
	end
	if job.action == "sync" and #q.pending > 0 and q.pending[#q.pending].action == "sync" then
		q.pending[#q.pending] = job
	else
		table.insert(q.pending, job)
	end
	pump_git_queue(tmr_pane, cx)
end

local function parse_query(query)
	local out = {}
	for pair in string.gmatch(query or "", "([^&]+)") do
		local key, value = string.match(pair, "^([^=]+)=(.*)$")
		if key then
			out[key] = value
		end
	end
	return out
end

-- Control the native Git block linked to a TMR block. The window half owns the
-- pane (focus/close/replace/refresh are window-only) and reports its state back
-- to the host half so the TMR button reflects whether the block is open.
tern.route.link(function(link, cx)
	if type(link) ~= "table" or type(link.url) ~= "string" then
		return nil
	end
	if not util.starts_with(link.url, GIT_URL_PREFIX) then
		return nil
	end
	local query = string.sub(link.url, #GIT_URL_PREFIX + 1)
	local params = parse_query(query)
	local root = ""
	if params.root and params.root ~= "" then
		local ok, decoded = pcall(tern.base64.decode, params.root)
		if ok and type(decoded) == "string" then
			root = util.normalize(decoded)
		end
	end
	local tmr_pane = tonumber(params.pane) or (type(link.pane) == "number" and link.pane or nil)
	if type(tmr_pane) ~= "number" then
		pcall(function()
			cx:toast("error", "TMR", "Invalid Git block link")
		end)
		return { handled = true }
	end
	local job = {
		action = params.action or "open",
		root = root,
		req = tonumber(params.req) or 0,
		focus = params.focus == "1" or params.focus == "true",
	}
	if job.action == "detach" then
		close_linked_for_detach(cx, tmr_pane)
		return { handled = true }
	end
	enqueue_git_job(cx, tmr_pane, job)
	return { handled = true }
end)

tern.on("pane_closed", function(ev, cx)
	local pane = ev and ev.pane
	if type(pane) ~= "number" then
		return
	end
	local entry = linked_git[pane]
	if entry then
		-- The TMR block itself closed: take its linked Git block with it.
		linked_git[pane] = nil
		git_queues[pane] = nil
		git_last_req[pane] = nil
		local git_pane = entry.pane
		if pane_exists(cx, git_pane) then
			pcall(function()
				cx.layout:close(git_pane)
			end)
		end
		return
	end
	local owners = {}
	for tmr_pane, linked in pairs(linked_git) do
		if linked.pane == pane then
			table.insert(owners, tmr_pane)
			linked_git[tmr_pane] = nil
		end
	end
	for _, tmr_pane in ipairs(owners) do
		if pane_exists(cx, tmr_pane) then
			report_git_state(cx, tmr_pane, git_last_req[tmr_pane] or 0, false, nil, nil)
		end
	end
end)

tern.timer(POLL_MS, tick)

tern.log.info("tern-tmr window ready (" .. PLUGIN_ID .. " " .. VERSION .. ")")
