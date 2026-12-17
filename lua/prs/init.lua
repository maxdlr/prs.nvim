local config = require("prs.config")

local M = {}

local HONCHO_API = 1

---@param opts PrsConfig?
---@return table
function M.setup(opts)
	local ok, honcho = pcall(require, "honcho")
	if not ok or honcho.api_version ~= HONCHO_API or not (honcho.has and honcho.has("float") and honcho.has("focus")) then
		require("prs.notify").notify(
			"Missing Dependency",
			("honcho.nvim (API v%d with focus and float) is required for menus: update maxdlr/honcho.nvim"):format(
				HONCHO_API
			),
			vim.log.levels.ERROR
		)
	end
	if not pcall(require, "legolar") then
		require("prs.notify").notify(
			"Missing Dependency",
			"legolar.nvim is required for the dashboard: install maxdlr/legolar.nvim",
			vim.log.levels.ERROR
		)
	end
	config.setup(opts)
	return M
end

---@param action string? one of config.ACTIONS; nil opens the launcher
function M.menu(action)
	if action then
		require("prs.launcher").run(action)
	else
		require("prs.launcher").open_menu()
	end
end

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

---Opens the PR linked under the cursor in a PR buffer: a URL, `owner/repo#12`, or `#12` in a PR
---buffer. Safe in an `expr` mapping, so it can back mappings in any buffer.
---@param opts { split: boolean? }? split: in a vertical split right of the current window
---@return boolean false when the cursor isn't on a PR link
function M.open_link(opts)
	if require("prs.airtable").open_at_cursor(opts) then
		return true
	end
	local hover = require("prs.hover")
	local repo, number = hover.pr_under_cursor()
	if not repo then
		repo, number = hover.ref_under_cursor()
	end
	if not repo then
		return false
	end
	local win = vim.api.nvim_get_current_win()
	vim.schedule(function()
		require("prs.view").open(repo, number, { win = win, split = (opts or {}).split })
	end)
	return true
end

---Reads one PR reference written whole: a PR URL, `owner/repo#12`, or `#12` with `default_repo`.
---Pure, for other plugins. A `#12` may name an issue: `certain` is false then.
---@param text string?
---@param default_repo string? owner/name, what `#12` means
---@return string? repo owner/name
---@return integer? number
---@return boolean? certain true for a PR URL
function M.parse_ref(text, default_repo)
	return require("prs.links").parse_ref(text, default_repo)
end

---@param name string? a `lists` entry name, defaults to the first
function M.list(name)
	require("prs.list").open(name)
end

-- The current buffer's PR, else the current branch's.
function M.diff()
	local session = require("prs.view").session()
	if session then
		require("prs.diff").pick(session.repo, session.number, session.pr)
		return
	end
	require("prs.launcher").diff()
end

---Shows the PR dashboard buffer in the current window, or goes back to its window.
function M.dashboard()
	require("prs.dashboard").open()
end

---The dashboard's counts, e.g. `2 to act · 4 to review`. Never blocks nor fetches: the
---ones of the last dashboard load, "" before the first.
---@return string
function M.dashboard_status()
	return require("prs.inbox").status()
end

function M.resume()
	require("prs.launcher").resume()
end

---The current branch's PR, e.g. `PR #12 ✗2 ●1 · 3 threads`. Never blocks; "" when
---there is nothing to show.
---@return string
function M.statusline()
	return require("prs.statusline").get()
end

---@return string[]
function M.list_names()
	return config.list_names()
end

return M
