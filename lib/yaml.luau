-- Narrow YAML reader for Tern TMR `tmr.yml` manifests.
--
-- tmr.yml is a regular YAML document, but TMR only reads the top-level `name`
-- and the `projects` list, whose entries are flat mappings of scalars. This
-- reader supports that subset (single/double quoted scalars, plain scalars and
-- `[]` empty flow lists) and reports an error instead of guessing on anything
-- else it does not understand.

local util = require("./util")

local M = {}

local function strip_comment(raw)
	local pos = nil
	for i = 2, #raw do
		if string.byte(raw, i) == 35 and string.match(string.sub(raw, i - 1, i - 1), "%s") then
			pos = i
			break
		end
	end
	if pos then
		return util.trim(string.sub(raw, 1, pos - 1))
	end
	return raw
end

local function parse_scalar(raw, line_no)
	local v = util.trim(raw)
	if v == "" then
		return ""
	end
	local first = string.sub(v, 1, 1)
	if first == "'" then
		if #v < 2 or string.sub(v, -1) ~= "'" then
			error(string.format("tmr.yml line %d: unterminated single-quoted string", line_no), 0)
		end
		local inner = string.sub(v, 2, -2)
		inner = string.gsub(inner, "''", "'")
		return inner
	elseif first == '"' then
		if #v < 2 or string.sub(v, -1) ~= '"' then
			error(string.format("tmr.yml line %d: unterminated double-quoted string", line_no), 0)
		end
		local inner = string.sub(v, 2, -2)
		local out = {}
		local i = 1
		while i <= #inner do
			local ch = string.sub(inner, i, i)
			if ch == "\\" then
				local nxt = string.sub(inner, i + 1, i + 1)
				if nxt == "n" then
					table.insert(out, "\n")
				elseif nxt == "t" then
					table.insert(out, "\t")
				elseif nxt == "r" then
					table.insert(out, "\r")
				elseif nxt == "\\" then
					table.insert(out, "\\")
				elseif nxt == '"' then
					table.insert(out, '"')
				else
					table.insert(out, nxt)
				end
				i = i + 2
			else
				table.insert(out, ch)
				i = i + 1
			end
		end
		return table.concat(out)
	end
	return strip_comment(v)
end

local function parse_key_value(content, line_no)
	local key, rest = string.match(content, "^([%w_%-%.]+)%s*:%s*(.-)$")
	if not key then
		error(string.format("tmr.yml line %d: expected key: value", line_no), 0)
	end
	return key, parse_scalar(rest, line_no)
end

function M.parse(text)
	local projects = {}
	local has_projects = false
	local top = {}
	local current = nil
	local in_projects = false
	local line_no = 0

	for _, raw_line in ipairs(util.lines(text)) do
		line_no = line_no + 1
		local line = raw_line
		if line_no == 1 and string.sub(line, 1, 3) == "\239\187\191" then
			line = string.sub(line, 4)
		end
		local trimmed = util.trim(line)
		if trimmed ~= "" and string.sub(trimmed, 1, 1) ~= "#" then
			local indent = #(string.match(line, "^(%s*)") or "")
			if indent > 0 and string.sub(line, indent, indent) == "\t" then
				error(string.format("tmr.yml line %d: tabs are not supported for indentation", line_no), 0)
			end
			local content = trimmed

			if in_projects then
				if indent == 0 and string.sub(content, 1, 1) ~= "-" then
					in_projects = false
					current = nil
				elseif string.sub(content, 1, 1) == "-" then
					current = {}
					table.insert(projects, current)
					local rest = util.trim(string.sub(content, 2))
					if rest ~= "" then
						local key, value = parse_key_value(rest, line_no)
						current[key] = value
					end
				else
					if current == nil then
						error(string.format("tmr.yml line %d: project field outside an item", line_no), 0)
					end
					local key, value = parse_key_value(content, line_no)
					current[key] = value
				end
			end

			if not in_projects and indent == 0 then
				local key, rest = string.match(content, "^([%w_%-%.]+)%s*:%s*(.-)$")
				if not key then
					error(string.format("tmr.yml line %d: expected key: value", line_no), 0)
				end
				if key == "projects" then
					has_projects = true
					current = nil
					local rest_trim = util.trim(rest)
					if rest_trim == "" then
						in_projects = true
					elseif rest_trim == "[]" then
						in_projects = false
					else
						error(string.format("tmr.yml line %d: unsupported projects value %q", line_no, rest_trim), 0)
					end
				else
					top[key] = parse_scalar(rest, line_no)
				end
			end
		end
	end

	if not has_projects then
		error("tmr.yml must contain a projects list", 0)
	end
	return {
		name = top.name or "",
		projects = projects,
	}
end

return M
