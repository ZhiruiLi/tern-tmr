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
local GIT_URL_PREFIX = "tern-tmr://git?root="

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

	if op == "ping" then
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

-- Open a repository in Tern's native Git block when the TMR host half asks for
-- it through a tern-tmr://git?root=... link.
tern.route.link(function(link, cx)
	if type(link) ~= "table" or type(link.url) ~= "string" then
		return nil
	end
	if not util.starts_with(link.url, GIT_URL_PREFIX) then
		return nil
	end
	local encoded = string.sub(link.url, #GIT_URL_PREFIX + 1)
	local ok, root = pcall(tern.base64.decode, encoded)
	if not ok or type(root) ~= "string" or root == "" then
		pcall(function()
			cx:toast("error", "TMR", "Invalid Git block link")
		end)
		return { handled = true }
	end
	local started = pcall(function()
		cx.git:repo(root):next(function(repo, err, cx2)
			if err or not repo then
				if cx2 then
					pcall(function()
						cx2:toast("error", "TMR", "Cannot open Git block: " .. tostring(err or "unknown error"))
					end)
				end
				return
			end
			pcall(function()
				cx2.git:open(repo, { how = "beside" }):next(function(_pane, open_err, cx3)
					if open_err and cx3 then
						pcall(function()
							cx3:toast("error", "TMR", "Cannot open Git block: " .. tostring(open_err))
						end)
					end
				end)
			end)
		end)
	end)
	if not started then
		pcall(function()
			cx:toast("error", "TMR", "Cannot open Git block")
		end)
	end
	return { handled = true }
end)

tern.timer(POLL_MS, tick)

tern.log.info("tern-tmr window ready (" .. PLUGIN_ID .. " " .. VERSION .. ")")
