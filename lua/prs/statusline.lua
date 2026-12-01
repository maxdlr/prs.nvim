---Statusline component: the current branch's PR, its checks and its open threads.
---Nothing runs until `get()` is called for the first time, so it costs nothing to
---users who don't put it in their statusline.

local context = require("prs.context")
local pr_api = require("prs.pr")

local M = {}

local STALE_MS = 60000
local FOCUS_MIN_MS = 5000

---@class PrsStatuslineEntry
---@field text string
---@field at integer? vim.uv.now() of the last completed refresh
---@field loading boolean

---@type table<string, PrsStatuslineEntry> cwd -> entry
local entries = {}
local enabled = false

---`PR #12 ✗2 ●1 · 3 threads`: failing and pending checks (✓ when all pass), then the
---unresolved review threads. A PR that isn't open shows its state instead.
---@param pr PrsPullRequest
---@return string
function M.format(pr)
	local parts = { string.format("PR #%d", pr.number) }
	if pr.state ~= "OPEN" then
		table.insert(parts, pr.state:lower())
		return table.concat(parts, " ")
	end
	local failed, pending = 0, 0
	for _, check in ipairs(pr.checks) do
		if check.state == "failure" then
			failed = failed + 1
		elseif check.state == "pending" then
			pending = pending + 1
		end
	end
	if failed > 0 then
		table.insert(parts, "✗" .. failed)
	end
	if pending > 0 then
		table.insert(parts, "●" .. pending)
	end
	if failed == 0 and pending == 0 and #pr.checks > 0 then
		table.insert(parts, "✓")
	end
	local text = table.concat(parts, " ")
	local open_threads = 0
	for _, thread in ipairs(pr.threads) do
		if not thread.is_resolved then
			open_threads = open_threads + 1
		end
	end
	if open_threads > 0 then
		text = string.format("%s · %d thread%s", text, open_threads, open_threads == 1 and "" or "s")
	end
	return text
end

---@param key string
---@param text string
local function finish(key, text)
	local entry = entries[key]
	entry.text = text
	entry.at = vim.uv.now()
	entry.loading = false
	vim.cmd.redrawstatus()
end

---Fetches in the background; the text is picked up by the next redraw.
---@param key string cwd the refresh was started from
local function refresh(key)
	local entry = entries[key]
	entry.loading = true
	context.current(function(current)
		if not current or not current.number then
			finish(key, "")
			return
		end
		pr_api.fetch(current.repo.name, current.number, function(pr)
			finish(key, pr and M.format(pr) or "")
		end)
	end)
end

---@param min_age integer ms since the last refresh below which nothing is fetched
local function refresh_if_older(min_age)
	local key = vim.fn.getcwd()
	local entry = entries[key]
	if not entry then
		entry = { text = "", loading = false }
		entries[key] = entry
	end
	if entry.loading then
		return
	end
	if entry.at and vim.uv.now() - entry.at < min_age then
		return
	end
	refresh(key)
end

local function enable()
	enabled = true
	local group = vim.api.nvim_create_augroup("prs_statusline", { clear = true })
	vim.api.nvim_create_autocmd({ "BufEnter", "DirChanged" }, {
		group = group,
		callback = function()
			refresh_if_older(STALE_MS)
		end,
	})
	vim.api.nvim_create_autocmd("FocusGained", {
		group = group,
		callback = function()
			refresh_if_older(FOCUS_MIN_MS)
		end,
	})
end

---Never blocks: returns what is cached ("" until the first fetch completes or when
---the branch has no PR) and refreshes in the background when it is stale.
---@return string
function M.get()
	if not enabled then
		enable()
	end
	refresh_if_older(STALE_MS)
	local entry = entries[vim.fn.getcwd()]
	return entry and entry.text or ""
end

---Test hook.
function M._reset()
	entries = {}
	enabled = false
	pcall(vim.api.nvim_del_augroup_by_name, "prs_statusline")
end

return M
