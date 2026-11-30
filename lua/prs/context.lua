-- What the launcher acts on: the GitHub repo and branch of Neovim's cwd.

local gh = require("prs.gh")

local M = {}

---@class PrsRepo
---@field name string owner/name
---@field url string
---@field root string Local git root

---@type table<string, PrsRepo> git root -> repo
local repo_cache = {}

---@param callback fun(root: string?, err: PrsError?)
function M.git_root(callback)
	gh.git({ "rev-parse", "--show-toplevel" }, { cwd = vim.fn.getcwd() }, function(stdout, err)
		if err then
			callback(nil, { category = "Not a Repository", message = "the current directory isn't in a git repository" })
			return
		end
		callback(vim.trim(stdout), nil)
	end)
end

---@param callback fun(repo: PrsRepo?, err: PrsError?)
function M.repo(callback)
	M.git_root(function(root, err)
		if err then
			callback(nil, err)
			return
		end
		if repo_cache[root] then
			callback(repo_cache[root], nil)
			return
		end
		gh.json({ "repo", "view", "--json", "nameWithOwner,url" }, { cwd = root }, function(decoded, json_err)
			if json_err then
				callback(nil, json_err)
				return
			end
			local repo = { name = decoded.nameWithOwner, url = decoded.url, root = root }
			repo_cache[root] = repo
			callback(repo, nil)
		end)
	end)
end

---@param callback fun(branch: string?, err: PrsError?)
function M.branch(callback)
	gh.git({ "rev-parse", "--abbrev-ref", "HEAD" }, { cwd = vim.fn.getcwd() }, function(stdout, err)
		if err then
			callback(nil, err)
			return
		end
		callback(vim.trim(stdout), nil)
	end)
end

---@class PrsCurrent
---@field repo PrsRepo
---@field branch string
---@field number integer? nil when the branch has no PR
---@field url string?

-- The repo, branch and (if any) PR of the current branch.
---@param callback fun(current: PrsCurrent?, err: PrsError?)
function M.current(callback)
	M.repo(function(repo, err)
		if err then
			callback(nil, err)
			return
		end
		M.branch(function(branch, branch_err)
			if branch_err then
				callback(nil, branch_err)
				return
			end
			gh.json({ "pr", "view", "--json", "number,url" }, { cwd = repo.root }, function(decoded)
				-- No PR for this branch is an expected answer, not an error.
				callback({
					repo = repo,
					branch = branch,
					number = decoded and decoded.number,
					url = decoded and decoded.url,
				}, nil)
			end)
		end)
	end)
end

-- Test hook.
function M._reset_cache()
	repo_cache = {}
end

return M
