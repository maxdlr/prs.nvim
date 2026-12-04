-- A field is dirty when its text differs from its baseline, the text last known to be
-- on GitHub. One debounce timer per buffer, held while the user is in insert mode in
-- it and started on InsertLeave, like an auto-save on Neovim's own buffers; when it
-- fires, every dirty field goes out in a single `gh pr edit`. Saves never overlap:
-- edits made during one queue another. `:w` starts a save the same way, in the
-- background; only a buffer or Neovim going away waits for one (`settle`).
-- A save never re-renders the buffer (the user may still be typing), only moves the
-- baselines.

local config = require("prs.config")
local pr_api = require("prs.pr")
local regions = require("prs.regions")
local notify = require("prs.notify").notify

local M = {}

M.STATUS_NS = vim.api.nvim_create_namespace("prs_autosave_status")

local STATUS_CHUNKS = {
	dirty = { "● unsaved", "DiagnosticWarn" },
	saving = { "… saving", "Comment" },
	saved = { "✓ saved", "DiagnosticOk" },
	error = { "✗ not saved", "DiagnosticError" },
}

local FIELD_NAMES = { title = "title", body = "description" }

---@param session PrsSession
local function set_status(session, status)
	session.status = status
	if session.closed or not vim.api.nvim_buf_is_valid(session.buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(session.buf, M.STATUS_NS, 0, -1)
	local chunk = status and STATUS_CHUNKS[status]
	if chunk then
		pcall(vim.api.nvim_buf_set_extmark, session.buf, M.STATUS_NS, 0, 0, {
			virt_text = { { "  " .. chunk[1], chunk[2] } },
			virt_text_pos = "eol",
			priority = 1,
		})
	end
end

---@param region PrsRegion
local function current_text(session, region)
	local text = regions.text(session.buf, region)
	if region.single_line then
		text = text:gsub("\n", " ")
	end
	return text
end

---@param session PrsSession
---@return boolean
function M.is_dirty(session)
	for _, region in ipairs(session.regions) do
		if current_text(session, region) ~= session.baseline[region.field] then
			return true
		end
	end
	return false
end

---@param session PrsSession
---@return { title: string?, body: string? } fields
---@return string[] errors
function M.pending_changes(session)
	local fields, errors = {}, {}
	for _, region in ipairs(session.regions) do
		local text = current_text(session, region)
		if text ~= session.baseline[region.field] then
			if region.field == "title" and vim.trim(text) == "" then
				table.insert(errors, "the title can't be empty")
			else
				fields[region.field] = text
			end
		end
	end
	return fields, errors
end

-- Edits no save has taken yet: what 'modified' shows, so `:wq` quits once `:w` has
-- handed them to a save, without waiting for GitHub.
---@param session PrsSession
---@return boolean
local function unsaved(session)
	if session.pending then
		return false
	end
	for _, region in ipairs(session.regions) do
		local text = current_text(session, region)
		if text ~= session.baseline[region.field] and text ~= (session.inflight or {})[region.field] then
			return true
		end
	end
	return false
end

---@param session PrsSession
function M.refresh_status(session)
	if session.closed or not vim.api.nvim_buf_is_valid(session.buf) then
		return
	end
	local dirty = M.is_dirty(session)
	vim.bo[session.buf].modified = unsaved(session)
	if session.saving then
		set_status(session, "saving")
	elseif session.last_error then
		set_status(session, "error")
	elseif dirty then
		set_status(session, "dirty")
	else
		set_status(session, session.has_saved and "saved" or nil)
	end
end

-- Toasts once per run of failures: further failures stay silent (the status
-- indicator keeps showing them) until a save succeeds again.
local function report_error(session, category, message)
	if not session.last_error then
		notify(category, message, vim.log.levels.ERROR)
	end
	session.last_error = message
end

local function stop_timer(session)
	if session.timer then
		session.timer:stop()
	end
end

local function apply_saved(session, fields, errors)
	for field, text in pairs(fields) do
		session.baseline[field] = text
		session.pr[field] = text
	end
	session.has_saved = true
	if #errors == 0 then
		session.last_error = nil
	end
	local names = {}
	for field in pairs(fields) do
		table.insert(names, FIELD_NAMES[field] or field)
	end
	table.sort(names)
	notify("Saved", table.concat(names, ", ") .. " saved", vim.log.levels.INFO, { id = "prs_saved_" .. session.buf })
end

---@param session PrsSession
function M.flush(session)
	stop_timer(session)
	if session.closed then
		return
	end
	if session.saving then
		session.pending = true
		M.refresh_status(session)
		return
	end

	local fields, errors = M.pending_changes(session)
	if #errors > 0 then
		report_error(session, "Invalid Value", errors[1])
	end
	if next(fields) == nil then
		M.refresh_status(session)
		return
	end

	session.saving = true
	session.inflight = fields
	M.refresh_status(session)
	pr_api.update(session.repo, session.number, fields, function(_, err)
		session.saving = false
		session.inflight = nil
		if session.closed then
			return
		end
		if err then
			report_error(session, err.category, err.message)
		else
			apply_saved(session, fields, errors)
		end
		if session.pending then
			session.pending = false
			M.flush(session)
			return
		end
		M.refresh_status(session)
	end)
end

-- Blocking.
---@param session PrsSession
---@return boolean saved
function M.flush_sync(session)
	stop_timer(session)
	local fields, errors = M.pending_changes(session)
	if #errors > 0 then
		report_error(session, "Invalid Value", errors[1])
	end
	if next(fields) == nil then
		M.refresh_status(session)
		return false
	end

	local _, err = pr_api.update(session.repo, session.number, fields)
	if err then
		report_error(session, err.category, err.message)
	else
		apply_saved(session, fields, errors)
	end
	M.refresh_status(session)
	return err == nil
end

-- Long enough for a slow `gh pr edit`; past it, the edits are sent again rather than lost.
local SETTLE_TIMEOUT_MS = 15000

---Blocking: waits for the save in flight (and the one queued behind it), then saves
---what's left. For when the buffer or Neovim is going away, or fresh data is about to
---replace the buffer.
---@param session PrsSession
function M.settle(session)
	if session.saving or session.pending then
		vim.wait(SETTLE_TIMEOUT_MS, function()
			return not session.saving and not session.pending
		end, 20)
	end
	if M.is_dirty(session) then
		M.flush_sync(session)
	end
end

---@param session PrsSession
---@return boolean
local function typing(session)
	return vim.api.nvim_get_current_buf() == session.buf and vim.api.nvim_get_mode().mode:match("^[iR]") ~= nil
end

---Called on every change and on InsertLeave.
---@param session PrsSession
function M.changed(session)
	M.refresh_status(session)
	local opts = config.options.autosave
	if not opts.enabled then
		return
	end
	if not session.timer then
		session.timer = assert(vim.uv.new_timer())
	end
	session.timer:stop()
	if typing(session) then
		return
	end
	session.timer:start(
		opts.debounce_ms,
		0,
		vim.schedule_wrap(function()
			-- Insert mode entered after a normal-mode edit: InsertLeave restarts the timer.
			if not typing(session) then
				M.flush(session)
			end
		end)
	)
end

function M.reset_status(session)
	session.has_saved = false
	M.refresh_status(session)
end

---@param session PrsSession
function M.close(session)
	session.closed = true
	if session.timer then
		session.timer:stop()
		if not session.timer:is_closing() then
			session.timer:close()
		end
		session.timer = nil
	end
end

return M
