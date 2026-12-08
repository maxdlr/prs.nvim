-- Applies a review comment's suggested change to the local file. Unlike GitHub's "Commit
-- suggestion", it's an unsaved edit of the file's buffer: review it, undo it, commit it
-- yourself. Nothing is edited unless the lines are found exactly (suggestion.locate).

local files = require("prs.files")
local notify = require("prs.notify")
local render = require("prs.render")
local suggestion = require("prs.suggestion")

local M = {}

---@param location string
---@param reason string
local function refuse(location, reason)
	notify.notify("Not Applied", string.format("%s: not applied, %s", location, reason), vim.log.levels.WARN)
end

---@param path string absolute
---@return integer? buf loaded, the user's unsaved edits included
local function file_buffer(path)
	if not vim.uv.fs_stat(path) then
		return nil
	end
	local buf = vim.fn.bufadd(path)
	vim.fn.bufload(buf)
	return buf
end

---@param root string the clone, on the PR's branch
---@param thread PrsThread
---@param s PrsSuggestion
local function apply_in(root, thread, s)
	local location = render.thread_location(thread)
	local buf = file_buffer(root .. "/" .. thread.path)
	if not buf then
		refuse(location, thread.path .. " doesn't exist in the working tree")
		return
	end
	if not vim.bo[buf].modifiable then
		refuse(location, "its buffer isn't modifiable")
		return
	end
	-- The thread's range ends at its current line; its length is the original's.
	local expected = thread.line - #s.original + 1
	local start, reason = suggestion.locate(vim.api.nvim_buf_get_lines(buf, 0, -1, false), s, expected)
	if not start then
		refuse(location, reason --[[@as string]])
		return
	end
	vim.api.nvim_buf_set_lines(buf, start - 1, start - 1 + #s.original, false, s.replacement)
	vim.bo[buf].buflisted = true
	files.focus_file_window()
	vim.api.nvim_set_current_buf(buf)
	files.goto_line(start)
	local moved = start ~= expected and string.format(" (found at line %d)", start) or ""
	notify.notify("Applied", string.format("%s%s, unsaved: review it, then :w", location, moved), vim.log.levels.INFO)
end

---@param pr PrsPullRequest
---@param thread PrsThread
---@param s PrsSuggestion
function M.apply(pr, thread, s)
	local location = render.thread_location(thread)
	if not s.original then
		refuse(location, "it's on the base side of the diff")
		return
	end
	-- GitHub refuses these too: the code the suggestion was written for is gone.
	if thread.is_outdated or not thread.line then
		refuse(location, "the thread is outdated, the code changed since the comment")
		return
	end
	files.with_checkout(pr, function(root)
		apply_in(root, thread, s)
	end)
end

return M
