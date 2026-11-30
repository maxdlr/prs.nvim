-- Saves a PR buffer's edited title/body back to GitHub.
--
-- A field is dirty when its region's text differs from its baseline (the value last
-- known to be on GitHub). Every change restarts one debounce timer per buffer; when
-- it fires, all dirty fields go out in a single `gh pr edit`. Saves never overlap:
-- edits made while one is in flight queue another save right after it.
--
-- The buffer is never re-rendered from a save, since the user may still be typing;
-- only the baselines move.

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

---@class PrsSession
---@field buf integer
---@field repo string
---@field number integer
---@field pr PrsPullRequest Last full PR known (for re-rendering static parts)
---@field regions PrsRegion[]
---@field baseline table<string, string> field -> text last known on GitHub
---@field sections table[]
---@field expanded table<string, boolean>
---@field timer uv.uv_timer_t?
---@field saving boolean
---@field pending boolean
---@field status 'dirty'|'saving'|'saved'|'error'|nil
---@field last_error string?
---@field has_saved boolean
---@field closed boolean
---@field rendering boolean?
---@field tick integer?
---@field line_count integer?
---@field static string?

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

---@param session PrsSession
function M.refresh_status(session)
	if session.closed or not vim.api.nvim_buf_is_valid(session.buf) then
		return
	end
	local dirty = M.is_dirty(session)
	vim.bo[session.buf].modified = dirty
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
	if session.on_saved then
		session.on_saved()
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
	M.refresh_status(session)
	pr_api.update(session.repo, session.number, fields, function(_, err)
		session.saving = false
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

-- Blocking save, for when the buffer or Neovim is going away, or on `:w`.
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

-- Call after every user edit.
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
	session.timer:start(
		opts.debounce_ms,
		0,
		vim.schedule_wrap(function()
			M.flush(session)
		end)
	)
end

-- Clears the status indicator (e.g. after a full re-render from GitHub).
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
