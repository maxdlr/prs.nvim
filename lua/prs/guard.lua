-- Neovim has no read-only ranges: the PR buffer is modifiable only while the cursor is
-- in an editable region, and a change that still reaches the read-only text is repaired
-- or reverted.

local autosave = require("prs.autosave")
local notify = require("prs.notify")
local regions = require("prs.regions")

local M = {}

-- prs.view requires this module: required lazily to break the cycle.
local function view()
	return require("prs.view")
end

---The buffer as just rendered is the structure later changes are checked against.
---@param session PrsSession
function M.reset(session)
	session.static = regions.static_text(session.buf, session.regions)
	session.tick = vim.api.nvim_buf_get_changedtick(session.buf)
	session.line_count = vim.api.nvim_buf_line_count(session.buf)
end

---@param session PrsSession
local function violates_structure(session)
	if regions.static_text(session.buf, session.regions) ~= session.static then
		return true
	end
	for _, region in ipairs(session.regions) do
		if region.single_line then
			local sr, _, er = regions.range(session.buf, region)
			if er > sr then
				return true
			end
		end
	end
	return false
end

-- Some legitimate edits leave the region extmarks slightly off (regions.normalize,
-- regions.absorb). Keeps the first fix that makes the static text match again.
---@param session PrsSession
---@param added integer Lines added since the last good state
---@return boolean repaired
local function repair(session, added)
	local buf, regs = session.buf, session.regions
	local snapshot = regions.snapshot(buf, regs)
	local attempts = {
		function()
			regions.normalize(buf, regs)
		end,
		function()
			regions.absorb(buf, regs, session.static, added)
		end,
	}
	for _, attempt in ipairs(attempts) do
		attempt()
		if not violates_structure(session) then
			return true
		end
		regions.restore_ranges(buf, regs, snapshot)
	end
	return false
end

-- Rebuilds the read-only parts around the regions' current text: the user's field
-- edits survive, the stray change is dropped.
---@param session PrsSession
local function restore(session)
	if session.closed or not vim.api.nvim_buf_is_valid(session.buf) then
		return
	end
	view().rerender(session, { keep_undo = true })
	notify.notify("Read-only", "only the title and description can be edited, change reverted", vim.log.levels.WARN)
	autosave.changed(session)
end

---@param session PrsSession
function M.on_change(session)
	if session.rendering or session.closed then
		return
	end
	local tick = vim.api.nvim_buf_get_changedtick(session.buf)
	if tick == session.tick then
		return
	end
	session.tick = tick

	local line_count = vim.api.nvim_buf_line_count(session.buf)
	if violates_structure(session) and not repair(session, line_count - session.line_count) then
		vim.schedule(function()
			restore(session)
		end)
		return
	end
	session.line_count = line_count
	regions.decorate(session.buf, session.regions)
	autosave.changed(session)
end

---Makes the buffer modifiable only while the cursor is in an editable region.
---@param session PrsSession
function M.update(session)
	if session.closed or session.rendering then
		return
	end
	-- A change can reach us before its TextChanged (InsertEnter right after `o` added
	-- a line): process it first, so the regions are where the cursor expects them.
	if vim.api.nvim_buf_get_changedtick(session.buf) ~= session.tick then
		M.on_change(session)
	end
	local row, col = view().cursor(session)
	if not row then
		return
	end
	local inside = regions.at(session.buf, session.regions, row, col) ~= nil
	if vim.bo[session.buf].modifiable ~= inside then
		vim.bo[session.buf].modifiable = inside
	end
end

return M
