-- Parsers and small helpers shared by the TMR status scan, branch scan and
-- diff preview. Ported from herdr-tmr's `mods/tmr/scan.js`.

local util = require("./util")
local xml = require("./xml")

local M = {}

local GIT_BASE = { "--literal-pathspecs", "-c", "core.fsmonitor=false" }
local GIT_READ = {
	"--no-optional-locks",
	"--literal-pathspecs",
	"-c",
	"core.fsmonitor=false",
	"-c",
	"diff.autoRefreshIndex=false",
}
local GIT_DIFF = {
	"--no-optional-locks",
	"--literal-pathspecs",
	"-c",
	"core.fsmonitor=false",
	"-c",
	"diff.autoRefreshIndex=false",
	"diff",
	"--no-ext-diff",
	"--no-textconv",
	"--no-color",
}

M.GIT_BASE = GIT_BASE
M.GIT_READ = GIT_READ
M.GIT_DIFF = GIT_DIFF

local SVN_CODES = {
	added = "A",
	conflicted = "C",
	deleted = "D",
	incomplete = "!",
	missing = "!",
	modified = "M",
	obstructed = "~",
	replaced = "R",
	unversioned = "?",
}

local FILE_STATUS_LABELS = {
	A = "Added",
	C = "Conflicted",
	D = "Deleted",
	M = "Modified",
	R = "Replaced",
	T = "Type change",
	U = "Unmerged",
	X = "Unknown",
	["?"] = "Untracked",
	["!"] = "Missing",
	["~"] = "Obstructed",
	S = "Switched",
}

function M.is_binary_text(text)
	if type(text) ~= "string" then
		return true
	end
	if string.find(text, "\0", 1, true) ~= nil then
		return true
	end
	if string.find(text, "\239\191\189", 1, true) ~= nil then
		return true
	end
	return false
end

function M.count_lines(text)
	if type(text) ~= "string" or text == "" then
		return 0
	end
	local count = 0
	local pos = 1
	while true do
		local found = string.find(text, "\n", pos, true)
		if not found then
			break
		end
		count = count + 1
		pos = found + 1
	end
	if string.byte(text, #text) ~= 10 then
		count = count + 1
	end
	return count
end

function M.split_nul(text)
	local out = {}
	if type(text) ~= "string" or text == "" then
		return out
	end
	local pos = 1
	local len = #text
	while pos <= len do
		local found = string.find(text, "\0", pos, true)
		if not found then
			table.insert(out, string.sub(text, pos))
			break
		end
		table.insert(out, string.sub(text, pos, found - 1))
		pos = found + 1
	end
	return out
end

local function split_keep_trailing(text)
	local lines = {}
	local start = 1
	local len = #text
	if len == 0 then
		return { "" }
	end
	while start <= len do
		local nl = string.find(text, "\n", start, true)
		if not nl then
			local line = string.sub(text, start)
			if string.sub(line, -1) == "\r" then
				line = string.sub(line, 1, -2)
			end
			table.insert(lines, line)
			break
		end
		local line = string.sub(text, start, nl - 1)
		if string.sub(line, -1) == "\r" then
			line = string.sub(line, 1, -2)
		end
		table.insert(lines, line)
		start = nl + 1
		if start > len then
			table.insert(lines, "")
			break
		end
	end
	return lines
end

function M.parse_git_status(text)
	local files = {}
	local branch = {}
	for _, record in ipairs(M.split_nul(text)) do
		if record ~= "" then
			if util.starts_with(record, "# branch.") then
				local key, value = string.match(record, "^# branch%.([^ ]+) (.*)$")
				if key then
					branch[key] = value
				end
			elseif string.sub(record, 1, 2) == "? " then
				table.insert(files, {
					path = string.sub(record, 3),
					code = "??",
					untracked = true,
				})
			elseif string.sub(record, 1, 2) == "1 " or string.sub(record, 1, 2) == "u " then
				local count = string.sub(record, 1, 1) == "1" and 8 or 10
				local pos = 1
				for _ = 1, count do
					local space = string.find(record, " ", pos, true)
					if not space then
						error("Invalid Git status record", 0)
					end
					pos = space + 1
				end
				table.insert(files, {
					path = string.sub(record, pos),
					code = string.sub(record, 3, 4),
					untracked = false,
				})
			end
		end
	end

	local head = branch["head"] or ""
	local oid = branch["oid"] or ""
	local detached = head == "(detached)"
	local revision
	if detached then
		local short = string.sub(oid, 1, 8)
		revision = short ~= "" and short or "Detached HEAD"
	else
		revision = head
	end
	local tracking = ""
	local ahead, behind = 0, 0
	local ab = branch["ab"]
	if ab then
		local plus, minus = string.match(ab, "^%+(%d+) %-(%d+)$")
		ahead = tonumber(plus) or 0
		behind = tonumber(minus) or 0
		local parts = {}
		if ahead ~= 0 then
			table.insert(parts, "+" .. ahead)
		end
		if behind ~= 0 then
			table.insert(parts, "-" .. behind)
		end
		tracking = table.concat(parts, " ")
	end

	return {
		revision = revision,
		branch_name = detached and nil or head,
		tracking = tracking,
		ahead = ahead,
		behind = behind,
		files = files,
	}
end

function M.add_stat(stats, path, added, removed)
	local previous = stats[path]
	if added == "-" or removed == "-" then
		stats[path] = { binary = true }
	elseif not (previous and previous.binary) then
		local prev_added = previous and previous.added or 0
		local prev_removed = previous and previous.removed or 0
		stats[path] = {
			added = prev_added + (tonumber(added) or 0),
			removed = prev_removed + (tonumber(removed) or 0),
		}
	end
end

function M.parse_numstat(text, stats)
	if type(text) ~= "string" or text == "" then
		return
	end
	for _, row in ipairs(M.split_nul(text)) do
		if row ~= "" then
			local added, removed, path = string.match(row, "^([^\t]+)\t([^\t]+)\t([^\n]+)$")
			if added and path and path ~= "" then
				M.add_stat(stats, path, added, removed)
			end
		end
	end
end

function M.is_conflict_code(code)
	if type(code) ~= "string" then
		return false
	end
	if code == "AA" or code == "DD" then
		return true
	end
	return string.find(code, "U", 1, true) ~= nil
end

function M.prune_conflict_stats(files, stats)
	for _, file in ipairs(files) do
		if file.untracked or not M.is_conflict_code(file.code) then
			-- keep
		else
			stats[file.path] = nil
		end
	end
end

function M.apply_stats(files, stats)
	for _, file in ipairs(files) do
		local s = stats[file.path]
		file.added = nil
		file.removed = nil
		file.binary = false
		if s then
			if s.binary then
				file.binary = true
			else
				file.added = s.added or 0
				file.removed = s.removed or 0
			end
		end
	end
end

function M.parse_svn_status(text)
	local root = xml.parse(text)
	local files = {}

	local function visit(node)
		if node.type ~= "element" then
			return
		end
		if node.name ~= "entry" then
			for _, child in ipairs(node.children) do
				visit(child)
			end
			return
		end
		local wc = xml.first_element(node, "wc-status")
		if not wc then
			return
		end
		local attrs = wc.attrs
		local code = attrs["tree-conflicted"] == "true" and "C" or SVN_CODES[attrs.item or ""]
		local property = SVN_CODES[attrs.props or ""]
		if code or property or attrs.switched == "true" then
			table.insert(files, {
				path = util.to_slash(node.attrs.path or ""),
				code = (code or ".") .. (property or (attrs.switched == "true" and "S" or ".")),
				untracked = attrs.item == "unversioned",
			})
		end
	end

	visit(root)
	return files
end

function M.parse_svn_info(text)
	local root = xml.parse(text)
	local entry = xml.first_element(root, "entry")
	if not entry then
		error("Invalid svn info output", 0)
	end
	local wc_info = xml.first_element(entry, "wc-info")
	local wcroot_node = wc_info and xml.first_element(wc_info, "wcroot-abspath") or nil
	return {
		revision = entry.attrs.revision or "",
		wcroot = wcroot_node and util.trim(xml.text(wcroot_node)) or "",
	}
end

function M.parse_svn_diff_stats(text)
	local stats = {}
	local path = nil
	for _, line in ipairs(util.lines(text or "")) do
		if util.starts_with(line, "Index: ") then
			path = util.to_slash(string.sub(line, 8))
			M.add_stat(stats, path, "0", "0")
		elseif path and util.starts_with(line, "@@ ") then
			local old, new = string.match(line, "^@@ %-%d+,?(%d*) %+%d+,?(%d*) @@")
			if old or new then
				local removed = old ~= "" and tonumber(old) or 1
				local added = new ~= "" and tonumber(new) or 1
				M.add_stat(stats, path, tostring(added), tostring(removed))
			end
		elseif path and util.starts_with(line, "svn:mime-type = ") then
			M.add_stat(stats, path, "-", "-")
		end
	end
	return stats
end

function M.ref_label(ref)
	if util.starts_with(ref, "refs/remotes/") then
		return string.sub(ref, 14)
	end
	if util.starts_with(ref, "refs/heads/") then
		return string.sub(ref, 12)
	end
	return ref
end

function M.short_status(file, kind)
	if file.untracked then
		return "?"
	end
	local code = file.code or ""
	if kind == "svn" then
		local first = string.sub(code, 1, 1)
		local second = string.sub(code, 2, 2)
		if first ~= "." and first ~= "" then
			return first
		end
		if second == "S" then
			return "S"
		end
		if second ~= "." and second ~= "" then
			return "P"
		end
		return ""
	end
	local trimmed = string.gsub(code, "%.", "")
	trimmed = string.gsub(trimmed, "%s", "")
	if trimmed == "" then
		return ""
	end
	return trimmed
end

function M.status_detail(file, kind)
	if file.untracked then
		return "Untracked"
	end
	local code = file.code or ""
	local labels = {}
	local seen = {}
	for i = 1, #code do
		local ch = string.sub(code, i, i)
		if ch ~= "." and ch ~= " " and not seen[ch] then
			seen[ch] = true
			table.insert(labels, FILE_STATUS_LABELS[ch] or ch)
		end
	end
	if #labels == 0 then
		return ""
	end
	return table.concat(labels, " / ")
end

function M.synthetic_patch(text)
	if M.is_binary_text(text) then
		return nil, "binary"
	end
	if string.sub(text, -2) == "\r\n" then
		text = string.sub(text, 1, -3)
	elseif string.sub(text, -1) == "\n" then
		text = string.sub(text, 1, -2)
	end
	if text == "" then
		return nil, "empty"
	end
	local lines = split_keep_trailing(text)
	if #lines == 0 then
		return nil, "empty"
	end
	local out = { "@@ -0,0 +1," .. tostring(#lines) .. " @@" }
	for _, line in ipairs(lines) do
		table.insert(out, "+" .. line)
	end
	return table.concat(out, "\n") .. "\n", nil
end

return M
