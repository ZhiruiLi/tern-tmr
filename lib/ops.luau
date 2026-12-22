-- Write operations for TMR repositories: update, rebase, branch listing and
-- branch switching. Ported from herdr-tmr's `mods/tmr/scan.js`.
--
-- Every function takes `run(argv, opts)`: a synchronous-looking helper backed
-- by a coroutine that starts a Tern process and yields until it exits.

local util = require("./util")
local scan = require("./scan")

local M = {}

local GIT_TIMEOUT = 20000
local UPDATE_TIMEOUT = 600000
local LOCAL_REF = "refs/heads/"
local REMOTE_REF = "refs/remotes/"
local REF_FORMAT = "%(refname)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)%00%(upstream)"

local function result_error(result, fallback)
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

local function git_argv(flags, args)
	local argv = { "git" }
	for _, value in ipairs(flags) do
		table.insert(argv, value)
	end
	for _, value in ipairs(args) do
		table.insert(argv, value)
	end
	return argv
end

local function run_git(run, repo, flags, args, timeout)
	return run(git_argv(flags, args), { cwd = repo.root, timeout_ms = timeout or GIT_TIMEOUT })
end

local function git_read_raw(run, repo, args, timeout)
	return run_git(run, repo, scan.GIT_READ, args, timeout)
end

local function git_read(run, repo, args, timeout)
	local result = git_read_raw(run, repo, args, timeout)
	if result == nil or result.status ~= 0 then
		error(result_error(result, "git " .. tostring(args[1] or "") .. " failed"), 0)
	end
	return result.stdout or ""
end

local function git_write(run, repo, args, timeout)
	return run_git(run, repo, scan.GIT_BASE, args, timeout or UPDATE_TIMEOUT)
end

local function git_write_checked(run, repo, args, timeout, fallback)
	local result = git_write(run, repo, args, timeout)
	if result == nil or result.status ~= 0 then
		error(result_error(result, fallback), 0)
	end
	return result.stdout or ""
end

local function svn_run(run, repo, args, timeout)
	local argv = { "svn" }
	for _, value in ipairs(args) do
		table.insert(argv, value)
	end
	return run(argv, { cwd = repo.root, timeout_ms = timeout or GIT_TIMEOUT })
end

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

local function parse_ref_fields(output)
	local fields = {}
	for _, line in ipairs(util.lines(output or "")) do
		if line ~= "" then
			local parts = split_nul_fields(line)
			if parts[1] and parts[1] ~= "" then
				fields[parts[1]] = parts
			end
		end
	end
	return fields
end

local function assert_git_root(run, repo)
	if repo.kind ~= "git" then
		error("Branch switching requires a Git checkout", 0)
	end
	local root = util.trim(git_read(run, repo, { "rev-parse", "--show-toplevel" }, GIT_TIMEOUT))
	if util.path_key(root) ~= util.path_key(repo.root) then
		error("This directory has no independent Git checkout", 0)
	end
end

local function nested_paths(repo, repos)
	local prefix = util.path_key(repo.root) .. "/"
	local children = {}
	for _, child in ipairs(repos or {}) do
		local key = util.path_key(child.root)
		if util.starts_with(key, prefix) then
			table.insert(children, string.sub(util.to_slash(child.root), #prefix + 1))
		end
	end
	return children
end

local function protect_nested_git_checkouts(run, repo, target, repos, from)
	local children = nested_paths(repo, repos)
	if #children == 0 then
		return
	end
	local changed = git_read(run, repo, {
		"diff",
		"--name-only",
		"-z",
		"--no-renames",
		"--no-ext-diff",
		"--ignore-submodules=none",
		from or "--cached",
		target,
		"--",
	}, GIT_TIMEOUT)
	if changed ~= "" and string.sub(changed, -1) ~= "\0" then
		error("Incomplete Git diff output", 0)
	end
	local paths = {}
	for _, path in ipairs(scan.split_nul(changed)) do
		if path ~= "" then
			table.insert(paths, util.path_key(util.join(repo.root, path)))
		end
	end
	for _, child in ipairs(children) do
		local root = util.path_key(util.join(repo.root, child))
		for _, path in ipairs(paths) do
			if path == root or util.starts_with(path, root .. "/") or util.starts_with(root, path .. "/") then
				error("The target would change files in a nested TMR checkout: " .. child, 0)
			end
		end
	end
end

local function tracked_changes(run, repo)
	local status = util.trim(git_read(run, repo, { "status", "--porcelain", "--untracked-files=no" }, GIT_TIMEOUT))
	local changed = status ~= ""
	local unmerged = false
	for _, line in ipairs(util.lines(status)) do
		local code = string.sub(line, 1, 2)
		if code == "DD" or code == "AU" or code == "UD" or code == "UA" or code == "DU" or code == "AA" or code == "UU" then
			unmerged = true
			break
		end
	end
	return { changed = changed, unmerged = unmerged }
end

local function update_git(run, repo, repos)
	assert_git_root(run, repo)
	local head = git_read_raw(run, repo, { "symbolic-ref", "--quiet", "HEAD" }, GIT_TIMEOUT)
	if head == nil then
		error("Cannot read the current Git branch.", 0)
	end
	if head.status == 1 then
		return { state = "Skipped", detail = "Check out a local branch with at least one commit." }
	end
	if head.status ~= 0 then
		error(result_error(head, "Cannot read the current Git branch."), 0)
	end
	local branch = util.trim(head.stdout or "")
	local refs = git_read(run, repo, { "for-each-ref", "--format=" .. REF_FORMAT, branch }, GIT_TIMEOUT)
	local fields = parse_ref_fields(refs)
	local current = fields[branch]
	if not current or not current[2] or current[2] == "" then
		return { state = "Skipped", detail = "Check out a local branch with at least one commit." }
	end
	local tip = current[2]
	local remote = current[3] or ""
	local remote_ref = current[4] or ""
	local upstream = current[5] or ""
	if remote == "" or remote_ref == "" then
		return { state = "Skipped", detail = "The current branch has no configured upstream." }
	end

	if remote ~= "." then
		if not util.starts_with(upstream, REMOTE_REF) then
			return { state = "Skipped", detail = "The upstream is outside Git's remote-tracking refs." }
		end
		git_write_checked(run, repo, {
			"fetch",
			"--no-tags",
			"--no-prune",
			"--no-prune-tags",
			"--no-recurse-submodules",
			"--no-auto-maintenance",
			"--no-write-fetch-head",
			"--refmap=",
			"--",
			remote,
			"+" .. remote_ref .. ":" .. upstream,
		}, UPDATE_TIMEOUT, "git fetch failed")
	end

	local target_ref = remote == "." and remote_ref or upstream
	local target = util.trim(git_read(run, repo, { "rev-parse", "--verify", target_ref .. "^{commit}" }, GIT_TIMEOUT))
	local counts = util.trim(git_read(run, repo, { "rev-list", "--left-right", "--count", tip .. "..." .. target }, GIT_TIMEOUT))
	local ahead_text, behind_text = string.match(counts, "^(%d+)%s+(%d+)$")
	local ahead = tonumber(ahead_text) or 0
	local behind = tonumber(behind_text) or 0
	if behind == 0 then
		return {
			state = "Up to date",
			detail = ahead ~= 0 and ("Ahead of upstream by " .. tostring(ahead) .. " commit(s).") or "",
		}
	end
	if ahead ~= 0 then
		error("The current branch and its upstream have diverged. Update requires a fast-forward.", 0)
	end

	protect_nested_git_checkouts(run, repo, target, repos, tip)
	protect_nested_git_checkouts(run, repo, target, repos)
	local checked_out = util.trim(git_read(run, repo, { "rev-parse", "--verify", "HEAD" }, GIT_TIMEOUT))
	local current_branch = util.trim(git_read(run, repo, { "rev-parse", "--symbolic-full-name", "HEAD" }, GIT_TIMEOUT))
	if current_branch ~= branch or checked_out ~= tip then
		error("The checkout changed during the update. Try again.", 0)
	end

	git_write_checked(run, repo, {
		"-c",
		"submodule.recurse=false",
		"merge",
		"--ff-only",
		"--no-autostash",
		"--no-overwrite-ignore",
		"--",
		target,
	}, UPDATE_TIMEOUT, "git merge failed")
	local after = util.trim(git_read(run, repo, { "rev-parse", "--verify", "HEAD" }, GIT_TIMEOUT))
	if after ~= target then
		error("Git finished without advancing to the fetched commit. Check the repository's merge settings.", 0)
	end
	return {
		state = "Updated",
		detail = string.sub(tip, 1, 8) .. " -> " .. string.sub(target, 1, 8),
	}
end

local function rebase_onto(run, repo, repos, branch, tip, base)
	local target = util.trim(git_read(run, repo, { "rev-parse", "--verify", base .. "^{commit}" }, GIT_TIMEOUT))
	protect_nested_git_checkouts(run, repo, target, repos, tip)
	local checked_out = util.trim(git_read(run, repo, { "rev-parse", "--verify", "HEAD" }, GIT_TIMEOUT))
	local current_branch = util.trim(git_read(run, repo, { "rev-parse", "--symbolic-full-name", "HEAD" }, GIT_TIMEOUT))
	if current_branch ~= branch or checked_out ~= tip then
		error("The checkout changed while preparing the rebase. Try again.", 0)
	end

	local rebase_result = git_write(run, repo, {
		"-c",
		"submodule.recurse=false",
		"-c",
		"rebase.updateRefs=false",
		"rebase",
		"--no-autostash",
		"--",
		target,
	}, UPDATE_TIMEOUT)
	if rebase_result == nil or rebase_result.status ~= 0 then
		local status_result = git_read_raw(run, repo, {
			"status",
			"--porcelain=v2",
			"--branch",
			"--no-renames",
			"--untracked-files=all",
			"-z",
		}, GIT_TIMEOUT)
		local conflicts = false
		if status_result and status_result.status == 0 then
			local ok, parsed = pcall(scan.parse_git_status, status_result.stdout or "")
			if ok then
				for _, file in ipairs(parsed.files or {}) do
					if scan.is_conflict_code(file.code) then
						conflicts = true
						break
					end
				end
			end
		end
		local message = result_error(rebase_result, "git rebase failed")
		if not conflicts then
			error(message, 0)
		end
		return {
			state = "Conflicts",
			detail = message .. "\nResolve the conflicts, then run git rebase --continue or git rebase --abort.",
		}
	end

	local after = util.trim(git_read(run, repo, { "rev-parse", "--verify", "HEAD" }, GIT_TIMEOUT))
	local onto = scan.ref_label(base)
	if after == tip then
		return { state = "Up to date", detail = scan.ref_label(branch) .. " is already based on " .. onto .. "." }
	end
	return {
		state = "Rebased",
		detail = scan.ref_label(branch) .. " " .. string.sub(tip, 1, 8) .. " -> " .. string.sub(after, 1, 8) .. " onto " .. onto,
	}
end

local function rebase_git(run, repo, repos, branch, expected)
	assert_git_root(run, repo)
	local output = git_read(run, repo, {
		"for-each-ref",
		"--format=" .. REF_FORMAT,
		branch,
		LOCAL_REF .. expected,
	}, GIT_TIMEOUT)
	local fields = parse_ref_fields(output)
	local current = fields[branch]
	if not current or not current[2] or current[2] == "" then
		return { state = "Skipped", detail = "Check out a local branch with at least one commit." }
	end
	local tip = current[2]
	local current_remote = current[3] or ""
	local configured = fields[LOCAL_REF .. expected]
	local configured_remote = configured and configured[3] or ""
	local configured_remote_ref = configured and configured[4] or ""
	local configured_upstream = configured and configured[5] or ""

	local changes = tracked_changes(run, repo)
	if changes.changed then
		return {
			state = "Skipped",
			detail = changes.unmerged and "Resolve or abort the conflicts in this checkout first."
				or "Commit or stash local changes before rebasing.",
		}
	end

	local remote = configured_remote
	if remote == "" then
		if current_remote ~= "" and current_remote ~= "." then
			remote = current_remote
		else
			remote = "origin"
		end
	end
	local base
	if configured and remote == "." then
		base = configured_remote_ref
	else
		if util.starts_with(configured_upstream, REMOTE_REF) then
			base = configured_upstream
		else
			base = REMOTE_REF .. remote .. "/" .. expected
		end
		local remote_ref = configured_remote_ref ~= "" and configured_remote_ref or (LOCAL_REF .. expected)
		git_write_checked(run, repo, {
			"fetch",
			"--no-tags",
			"--no-prune",
			"--no-prune-tags",
			"--no-recurse-submodules",
			"--no-auto-maintenance",
			"--no-write-fetch-head",
			"--refmap=",
			"--",
			remote,
			"+" .. remote_ref .. ":" .. base,
		}, UPDATE_TIMEOUT, "git fetch failed")
	end
	return rebase_onto(run, repo, repos, branch, tip, base)
end

local function rebase_onto_upstream(run, repo, repos, branch)
	assert_git_root(run, repo)
	local refs = git_read(run, repo, { "for-each-ref", "--format=" .. REF_FORMAT, branch }, GIT_TIMEOUT)
	local current = parse_ref_fields(refs)[branch]
	if not current or not current[2] or current[2] == "" then
		return { state = "Skipped", detail = "Check out a local branch with at least one commit." }
	end
	local tip = current[2]
	local remote = current[3] or ""
	local remote_ref = current[4] or ""
	local upstream = current[5] or ""
	if remote == "" or remote_ref == "" then
		return { state = "Skipped", detail = "The current branch has no configured upstream." }
	end
	local changes = tracked_changes(run, repo)
	if changes.changed then
		return {
			state = "Skipped",
			detail = changes.unmerged and "Resolve or abort the conflicts in this checkout first."
				or "Commit or stash local changes before rebasing.",
		}
	end
	local base = remote_ref
	if remote ~= "." then
		if not util.starts_with(upstream, REMOTE_REF) then
			return { state = "Skipped", detail = "The upstream is outside Git's remote-tracking refs." }
		end
		base = upstream
		git_write_checked(run, repo, {
			"fetch",
			"--no-tags",
			"--no-prune",
			"--no-prune-tags",
			"--no-recurse-submodules",
			"--no-auto-maintenance",
			"--no-write-fetch-head",
			"--refmap=",
			"--",
			remote,
			"+" .. remote_ref .. ":" .. upstream,
		}, UPDATE_TIMEOUT, "git fetch failed")
	end
	return rebase_onto(run, repo, repos, branch, tip, base)
end

function M.update_repository(run, repo, repos)
	if repo.kind == "git" then
		return update_git(run, repo, repos)
	end
	if repo.kind ~= "svn" then
		return { state = "Skipped", detail = "Unsupported repository type: " .. tostring(repo.kind) }
	end
	local info_result = svn_run(run, repo, { "info", "--xml", "--non-interactive", "--", "." }, GIT_TIMEOUT)
	if info_result == nil or info_result.status ~= 0 then
		error(result_error(info_result, "Cannot read SVN info."), 0)
	end
	local info = scan.parse_svn_info(info_result.stdout or "")
	if util.path_key(info.wcroot) ~= util.path_key(repo.root) then
		error("This directory has no independent SVN checkout", 0)
	end
	local children = nested_paths(repo, repos)
	if #children > 0 then
		return { state = "Skipped", detail = "This SVN checkout contains a nested TMR checkout: " .. children[1] }
	end
	local update_result = svn_run(run, repo, {
		"update",
		"--accept",
		"postpone",
		"--ignore-externals",
		"--non-interactive",
		"--",
		".",
	}, UPDATE_TIMEOUT)
	if update_result == nil or update_result.status ~= 0 then
		error(result_error(update_result, "svn update failed"), 0)
	end
	local output = update_result.stdout or ""

	local info_after = svn_run(run, repo, { "info", "--xml", "--non-interactive", "--", "." }, GIT_TIMEOUT)
	if info_after == nil or info_after.status ~= 0 then
		error(result_error(info_after, "Cannot read SVN info."), 0)
	end
	local revision = "r" .. (scan.parse_svn_info(info_after.stdout or "").revision or "")
	local status_result = svn_run(run, repo, {
		"status",
		"--xml",
		"--ignore-externals",
		"--non-interactive",
		"--",
		".",
	}, GIT_TIMEOUT)
	if status_result == nil or status_result.status ~= 0 then
		error(result_error(status_result, "Cannot read SVN status."), 0)
	end
	local files = scan.parse_svn_status(status_result.stdout or "")
	local conflicts = 0
	for _, file in ipairs(files) do
		if string.find(file.code or "", "C", 1, true) then
			conflicts = conflicts + 1
		end
	end
	if conflicts > 0 then
		return {
			state = "Conflicts",
			detail = revision .. " - " .. tostring(conflicts) .. " path(s) need resolution.",
		}
	end
	for _, line in ipairs(util.lines(output)) do
		if util.starts_with(line, "Skipped") then
			return { state = "Skipped", detail = util.trim(output) }
		end
	end
	return { state = "Completed", detail = revision }
end

function M.rebase_repository(run, repo, repos)
	if repo.kind ~= "git" then
		return { state = "Skipped", detail = "Rebase requires a Git checkout" }
	end
	local head = git_read_raw(run, repo, { "symbolic-ref", "--quiet", "HEAD" }, GIT_TIMEOUT)
	if head == nil then
		error("Cannot read the current Git branch.", 0)
	end
	if head.status == 1 then
		local changes = tracked_changes(run, repo)
		return {
			state = "Skipped",
			detail = changes.unmerged and "Resolve or abort the conflicts in this checkout first."
				or "Check out a local branch to rebase.",
		}
	end
	if head.status ~= 0 then
		error(result_error(head, "Cannot read the current Git branch."), 0)
	end
	local branch = util.trim(head.stdout or "")
	local expected = repo.expected_branch or ""
	if expected == "" then
		return rebase_onto_upstream(run, repo, repos, branch)
	end
	if branch == LOCAL_REF .. expected then
		return update_git(run, repo, repos)
	end
	return rebase_git(run, repo, repos, branch, expected)
end

function M.git_branches(run, repo)
	assert_git_root(run, repo)
	local output = git_read(run, repo, {
		"for-each-ref",
		"--sort=refname",
		"--format=%(refname)%00%(symref)%00%(HEAD)",
		LOCAL_REF,
		REMOTE_REF,
	}, GIT_TIMEOUT)
	local branches = {}
	for _, line in ipairs(util.lines(output)) do
		if line ~= "" then
			local parts = split_nul_fields(line)
			local ref = parts[1] or ""
			local symbolic = parts[2] or ""
			local head_mark = parts[3] or ""
			if ref ~= "" and symbolic == "" then
				local remote = util.starts_with(ref, REMOTE_REF)
				if remote or util.starts_with(ref, LOCAL_REF) then
					local prefix_len = remote and #REMOTE_REF or #LOCAL_REF
					table.insert(branches, {
						ref = ref,
						name = string.sub(ref, prefix_len + 1),
						remote = remote,
						current = head_mark == "*",
					})
				end
			end
		end
	end
	return branches
end

function M.switch_git_branch(run, repo, branch, repos)
	assert_git_root(run, repo)
	local ref = branch.ref or ""
	local remote = util.starts_with(ref, REMOTE_REF)
	if not remote and not util.starts_with(ref, LOCAL_REF) then
		error("Select a local or remote-tracking branch", 0)
	end
	local name = string.sub(ref, #LOCAL_REF + 1)
	if not remote and name == "-" then
		error("Git reserves '-' for the previous branch", 0)
	end
	protect_nested_git_checkouts(run, repo, ref, repos)
	local args = {
		"switch",
		"--no-guess",
		"--no-overwrite-ignore",
		"--no-recurse-submodules",
	}
	if remote then
		table.insert(args, "--track=direct")
		table.insert(args, "--")
		table.insert(args, ref)
	else
		table.insert(args, "--")
		table.insert(args, name)
	end
	git_write_checked(run, repo, args, UPDATE_TIMEOUT, "git switch failed")
	return { ok = true }
end

return M
