-- Reads a TMR workspace manifest (`tmr.yml`) into the project list used by
-- the TMR block. Ported from herdr-tmr's `mods/tmr/scan.js` manifest reader.

local util = require("./util")
local yaml = require("./yaml")

local M = {}

local LOCAL_REF = "refs/heads/"

local function manifest_branch(revision)
	if type(revision) ~= "string" then
		return nil
	end
	local ref = util.trim(revision)
	if string.sub(ref, 1, #LOCAL_REF) == LOCAL_REF then
		local branch = string.sub(ref, #LOCAL_REF + 1)
		if branch == "" then
			return nil
		end
		return branch
	end
	if ref == "" or ref == "HEAD" or string.sub(ref, 1, 5) == "refs/" then
		return nil
	end
	if #ref == 40 or #ref == 64 then
		if string.match(ref, "^[0-9a-fA-F]+$") then
			return nil
		end
	end
	return ref
end

function M.read_projects(directory, text)
	local manifest = yaml.parse(text)
	local roots = {}
	local repos = {}

	for _, project in ipairs(manifest.projects) do
		local project_path = project.path
		if type(project_path) ~= "string" or util.trim(project_path) == "" then
			error("Each TMR project must have a directory path", 0)
		end
		local relative = util.to_slash(util.trim(project_path))
		if util.is_absolute(relative) or string.match(relative, "(^|/)%.%.(/|$)") then
			error("Expected a path inside the TMR workspace: " .. project_path, 0)
		end
		local cleaned = {}
		for segment in string.gmatch(relative, "[^/]+") do
			if segment ~= "." then
				table.insert(cleaned, segment)
			end
		end
		local label = table.concat(cleaned, "/")
		if label ~= "" then
			local root = util.join(directory, label)
			local key = util.path_key(root)
			if roots[key] then
				error("Multiple TMR entries point to " .. label, 0)
			end
			roots[key] = true

			local kind = string.lower(util.trim(tostring(project.repoType or "git")))
			if kind == "" then
				kind = "git"
			end
			local name = project.name
			if type(name) ~= "string" or name == "" then
				name = label
			end
			local expected = nil
			if kind == "git" then
				expected = manifest_branch(project.revision)
			end
			table.insert(repos, {
				id = label,
				label = label,
				name = name,
				root = root,
				kind = kind,
				expected_branch = expected or "",
				revision = type(project.revision) == "string" and project.revision or "",
			})
		end
	end

	return repos, manifest
end

-- Walks up from `start` looking for the nearest `tmr.yml`.
-- Returns nil when none was found, else a table with `path`, `directory` and
-- either `repos`/`manifest` or `error`.
function M.find_manifest(start)
	local dir = util.normalize(start)
	if dir == "" then
		return nil
	end
	local visited = {}
	while dir ~= nil and dir ~= "" and not visited[util.path_key(dir)] do
		visited[util.path_key(dir)] = true
		local path = util.join(dir, "tmr.yml")
		local exists = false
		pcall(function()
			exists = tern.fs.exists(path)
		end)
		if exists then
			local ok, text = pcall(tern.fs.read, path, 4 * 1024 * 1024)
			if not ok then
				return {
					path = path,
					directory = dir,
					error = "cannot read " .. path .. ": " .. tostring(text),
				}
			end
			local parsed_ok, repos_or_err, manifest = pcall(M.read_projects, dir, text)
			if not parsed_ok then
				return {
					path = path,
					directory = dir,
					error = tostring(repos_or_err),
				}
			end
			return {
				path = path,
				directory = dir,
				repos = repos_or_err,
				manifest = manifest,
			}
		end
		dir = util.parent_path(dir)
	end
	return nil
end

M.manifest_branch = manifest_branch

return M
