-- Shared path and string helpers for both plugin halves.

local M = {}

function M.trim(s)
	if type(s) ~= "string" then
		return ""
	end
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

function M.is_windows()
	return tern.runtime.os == "windows"
end

function M.to_slash(path)
	if type(path) ~= "string" then
		return ""
	end
	return (string.gsub(path, "\\", "/"))
end

function M.normalize(path)
	if type(path) ~= "string" then
		return ""
	end
	local s = M.trim(path)
	s = string.gsub(s, "\\", "/")
	if s == "" then
		return ""
	end
	local lead = ""
	if string.sub(s, 1, 2) == "//" then
		lead = "//"
		s = string.sub(s, 3)
	end
	s = string.gsub(s, "/+", "/")
	s = lead .. s
	while #s > 1 and string.sub(s, -1) == "/" do
		local without = string.sub(s, 1, -2)
		if without == "" or string.match(without, "^%a:$") or without == "/" or without == ":" then
			break
		end
		s = without
	end
	if string.match(s, "^%a:") then
		s = string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
		if #s == 2 then
			s = s .. "/"
		end
	end
	return s
end

function M.path_key(path)
	local s = M.normalize(path)
	if M.is_windows() then
		return string.lower(s)
	end
	return s
end

function M.join(parent, child)
	local p = M.normalize(parent)
	local c = M.to_slash(M.trim(child))
	if c == "" then
		return p
	end
	if string.match(c, "^/") or string.match(c, "^%a:") then
		return M.normalize(c)
	end
	if p == "" then
		return M.normalize(c)
	end
	if string.sub(p, -1) == "/" then
		return M.normalize(p .. c)
	end
	return M.normalize(p .. "/" .. c)
end

function M.parent_path(path)
	local p = M.normalize(path)
	if p == "" or p == "/" then
		return nil
	end
	if string.match(p, "^%a:/?$") then
		return nil
	end
	if string.match(p, "^//[^/]+/[^/]+$") then
		return nil
	end
	local cut = string.find(p, "/[^/]*$")
	if not cut then
		return nil
	end
	if cut == 1 then
		return "/"
	end
	if cut == 3 and string.match(p, "^%a:/") then
		return string.sub(p, 1, 3)
	end
	return string.sub(p, 1, cut - 1)
end

function M.basename(path)
	local p = M.normalize(path)
	if p == "" then
		return ""
	end
	if p == "/" then
		return "/"
	end
	if string.match(p, "^%a:/?$") then
		return p
	end
	local name = string.match(p, "([^/]+)$")
	return name or p
end

function M.is_absolute(path)
	if type(path) ~= "string" then
		return false
	end
	local s = M.to_slash(path)
	return string.match(s, "^/") ~= nil or string.match(s, "^%a:") ~= nil
end

function M.starts_with(s, prefix)
	return string.sub(s, 1, #prefix) == prefix
end

function M.path_within(path, dir)
	local pk = M.path_key(path)
	local dk = M.path_key(dir)
	if pk == "" or dk == "" then
		return false
	end
	if pk == dk then
		return true
	end
	if string.sub(dk, -1) ~= "/" then
		dk = dk .. "/"
	end
	return string.sub(pk, 1, #dk) == dk
end

function M.lines(text)
	local out = {}
	if type(text) ~= "string" then
		return out
	end
	local start = 1
	local len = #text
	for i = 1, len do
		if string.byte(text, i) == 10 then
			local line = string.sub(text, start, i - 1)
			if string.sub(line, -1) == "\r" then
				line = string.sub(line, 1, -2)
			end
			table.insert(out, line)
			start = i + 1
		end
	end
	if start <= len then
		local line = string.sub(text, start)
		if string.sub(line, -1) == "\r" then
			line = string.sub(line, 1, -2)
		end
		table.insert(out, line)
	end
	return out
end

return M
