local config = require("prs.config")

local M = {}

-- Returns the module, so `local prs = require("prs").setup()` works too.
---@param opts PrsConfig?
---@return table
function M.setup(opts)
	config.setup(opts)
	return M
end

-- The launcher menu, or one of its actions by id (see config.ACTIONS).
---@param action string?
function M.menu(action)
	if action then
		require("prs.launcher").run(action)
	else
		require("prs.launcher").open_menu()
	end
end

-- Opens a PR in the PR buffer: the current branch's when `number` is nil.
---@param number integer?
---@param repo string? owner/name, defaults to the cwd's repo
function M.view(number, repo)
	if not number then
		require("prs.launcher").view()
		return
	end
	if repo then
		require("prs.view").open(repo, number)
		return
	end
	require("prs.context").repo(function(current, err)
		if err then
			require("prs.notify").error(err)
			return
		end
		require("prs.view").open(current.name, number)
	end)
end

---@param name string? a `lists` entry name, defaults to the first
function M.list(name)
	require("prs.list").open(name)
end

-- The review diff picker: the current buffer's PR, else the current branch's.
function M.diff()
	local session = require("prs.view").session()
	if session then
		require("prs.diff").pick(session.repo, session.number, session.pr)
		return
	end
	require("prs.launcher").diff()
end

function M.resume()
	require("prs.launcher").resume()
end

---Short text for a statusline: the current branch's PR, e.g. `PR #12 ✗2 ●1 · 3 threads`.
---Cheap and non-blocking, "" when there is nothing to show.
---@return string
function M.statusline()
	return require("prs.statusline").get()
end

---@return string[]
function M.list_names()
	return config.list_names()
end

return M
