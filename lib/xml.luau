-- Minimal XML reader for `svn status --xml` and `svn info --xml`.

local util = require("./util")

local M = {}

local function decode_entities(text)
	return (string.gsub(text, "&(#?[%w]+);", function(entity)
		if entity == "amp" then
			return "&"
		elseif entity == "lt" then
			return "<"
		elseif entity == "gt" then
			return ">"
		elseif entity == "quot" then
			return '"'
		elseif entity == "apos" then
			return "'"
		elseif string.sub(entity, 1, 1) == "#" then
			local number = string.sub(entity, 2)
			local code
			local first = string.sub(number, 1, 1)
			if first == "x" or first == "X" then
				code = tonumber(string.sub(number, 2), 16)
			else
				code = tonumber(number, 10)
			end
			if code and code > 0 and code < 128 then
				return string.char(code)
			end
			return ""
		end
		return "&" .. entity .. ";"
	end))
end

function M.parse(text)
	if type(text) ~= "string" then
		error("xml: expected a string", 0)
	end
	local root = nil
	local stack = {}
	local pos = 1
	local len = #text

	while pos <= len do
		local lt = string.find(text, "<", pos, true)
		if not lt then
			local rest = string.sub(text, pos)
			if rest ~= "" and #stack > 0 then
				table.insert(stack[#stack].children, { type = "text", text = decode_entities(rest) })
			end
			break
		end
		if lt > pos and #stack > 0 then
			local chunk = string.sub(text, pos, lt - 1)
			table.insert(stack[#stack].children, { type = "text", text = decode_entities(chunk) })
		end

		if string.sub(text, lt, lt + 3) == "<!--" then
			local close = string.find(text, "-->", lt + 4, true)
			if not close then
				error("xml: unterminated comment", 0)
			end
			pos = close + 3
		elseif string.sub(text, lt, lt + 1) == "<?" then
			local close = string.find(text, "?>", lt + 2, true)
			if not close then
				error("xml: unterminated declaration", 0)
			end
			pos = close + 2
		elseif string.sub(text, lt, lt + 8) == "<![CDATA[" then
			local close = string.find(text, "]]>", lt + 9, true)
			if not close then
				error("xml: unterminated CDATA", 0)
			end
			if #stack > 0 then
				table.insert(stack[#stack].children, { type = "text", text = string.sub(text, lt + 9, close - 1) })
			end
			pos = close + 3
		elseif string.sub(text, lt, lt + 1) == "</" then
			local close = string.find(text, ">", lt + 2, true)
			if not close then
				error("xml: unterminated end tag", 0)
			end
			local name = util.trim(string.sub(text, lt + 2, close - 1))
			local top = stack[#stack]
			if not top or top.name ~= name then
				error("xml: mismatched closing tag </" .. name .. ">", 0)
			end
			table.remove(stack)
			pos = close + 1
		else
			local i = lt + 1
			local quote = nil
			local gt = nil
			while i <= len do
				local ch = string.sub(text, i, i)
				if quote then
					if ch == quote then
						quote = nil
					end
				elseif ch == '"' or ch == "'" then
					quote = ch
				elseif ch == ">" then
					gt = i
					break
				end
				i = i + 1
			end
			if not gt then
				error("xml: unterminated tag", 0)
			end
			local inner = string.sub(text, lt + 1, gt - 1)
			local self_closing = false
			if string.sub(inner, -1) == "/" then
				self_closing = true
				inner = string.sub(inner, 1, -2)
			end
			local name, rest = string.match(inner, "^([%w_%-%.:]+)%s*(.-)$")
			if not name then
				error("xml: invalid tag", 0)
			end
			local attrs = {}
			while rest and #rest > 0 do
				local key, quote_char, start = string.match(rest, "^%s*([%w_%-%.:]+)%s*=%s*(['\"])()")
				if not key then
					break
				end
				local close_quote = string.find(rest, quote_char, start, true)
				if not close_quote then
					error("xml: unterminated attribute", 0)
				end
				attrs[key] = decode_entities(string.sub(rest, start, close_quote - 1))
				rest = string.sub(rest, close_quote + 1)
			end
			local node = { type = "element", name = name, attrs = attrs, children = {} }
			if #stack > 0 then
				table.insert(stack[#stack].children, node)
			else
				root = node
			end
			if not self_closing then
				table.insert(stack, node)
			end
			pos = gt + 1
		end
	end

	if #stack > 0 then
		error("xml: unclosed tag <" .. stack[#stack].name .. ">", 0)
	end
	if not root then
		error("xml: empty document", 0)
	end
	return root
end

function M.first_element(node, name)
	if type(node) ~= "table" or type(node.children) ~= "table" then
		return nil
	end
	for _, child in ipairs(node.children) do
		if child.type == "element" and child.name == name then
			return child
		end
	end
	return nil
end

function M.text(node)
	if type(node) ~= "table" or type(node.children) ~= "table" then
		return ""
	end
	local out = {}
	for _, child in ipairs(node.children) do
		if child.type == "text" then
			table.insert(out, child.text or "")
		end
	end
	return table.concat(out)
end

return M
