local notify = require("prs.notify")
local pr_api = require("prs.pr")
local render = require("prs.render")
local regions = require("prs.regions")
local autosave = require("prs.autosave")
local guard = require("prs.guard")
local ui = require("prs.ui")

local M = {}

---@class PrsSession
---@field buf integer
---@field repo string
---@field number integer
---@field pr PrsPullRequest last known, to re-render the read-only parts
---@field regions PrsRegion[]
---@field baseline table<string, string> field -> text last known to be on GitHub
---@field sections table[]
---@field folds PrsFold[]?
---@field expanded table<string, boolean> thread id -> the user's fold toggle
---@field stack_model PrsStackModel? the stack drawn in the buffer, to redraw only when the answer differs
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

M.NAMESPACE = vim.api.nvim_create_namespace("prs_view")
M.SECTION_NS = vim.api.nvim_create_namespace("prs_sections")
M.FILETYPE = "prs"
M.SCHEME = "prs://"

---@type { repo: string, number: integer }?
local last_viewed = nil

---@type table<integer, PrsSession>
local sessions = {}
---@type table<string, integer> "owner/repo#123" -> buf
local buffers_by_pr = {}

local function pr_key(repo, number)
	return string.format("%s#%d", repo, number)
end

---@return { repo: string, number: integer }?
function M.last_viewed()
	return last_viewed
end

---@param buf integer?
---@return PrsSession?
function M.session(buf)
	return sessions[buf or vim.api.nvim_get_current_buf()]
end

---@param repo string owner/name
---@param number integer
---@return PrsSession? the open PR buffer of this PR
function M.session_of(repo, number)
	local buf = buffers_by_pr[pr_key(repo, number)]
	return buf and vim.api.nvim_buf_is_valid(buf) and sessions[buf] or nil
end

---@param repo string
---@param number integer
---@return string
function M.buffer_name(repo, number)
	return string.format("%s%s/%d", M.SCHEME, repo, number)
end

---@param name string
---@return string? repo, integer? number
function M.parse_name(name)
	local repo, number = name:match("^prs://([^/]+/[^/]+)/(%d+)$")
	if not repo then
		return nil
	end
	return repo, tonumber(number)
end

---@param session PrsSession
---@return integer? row 0-based, nil when the session's buffer isn't the current one
---@return integer? col
function M.cursor(session)
	if vim.api.nvim_get_current_buf() ~= session.buf then
		return nil
	end
	local pos = vim.api.nvim_win_get_cursor(0)
	return pos[1] - 1, pos[2]
end

local FOLDTEXT = "v:lua.require'prs.view'.foldtext()"

-- Threads are manual folds (closed = collapsed), so the user's own `zo`/`zc` survive
-- until the next render, which re-reads them first (capture_folds).
---@param win integer
---@param session PrsSession
local function setup_window(win, session)
	vim.api.nvim_win_call(win, function()
		-- [0]: `:setlocal`. Plain `vim.wo[win]` is `:set`, which also changes the global
		-- values (leaking manual folds into the user's other windows) and fires a global
		-- OptionSet that makes treesitter refold every buffer it knows, including
		-- deleted ones ("Invalid buffer id").
		local wo = vim.wo[win][0]
		wo.foldmethod = "manual"
		wo.foldenable = true
		wo.foldtext = FOLDTEXT
		wo.foldminlines = 0
		-- concealcursor "": the cursor line shows the raw text, to edit it or `go` a link.
		wo.conceallevel = require("prs.config").options.style.conceal and 2 or 0
		wo.concealcursor = ""
		if not vim.wo[win].winhighlight:find("Folded:", 1, true) then
			vim.opt_local.winhighlight:append("Folded:Normal")
		end
		vim.opt_local.fillchars:append({ fold = " " })
		vim.cmd("normal! zE")
		for _, fold in ipairs(session.folds or {}) do
			vim.cmd(string.format("%d,%dfold", fold.start_row + 1, fold.end_row + 1))
			local collapsed
			if fold.stack then
				collapsed = render.stack_collapsed(fold.model, session.expanded)
			else
				collapsed = render.thread_collapsed(fold.thread, session.expanded)
			end
			if not collapsed then
				vim.cmd(string.format("%dfoldopen", fold.start_row + 1))
			end
		end
	end)
end

---@param session PrsSession
local function apply_folds(session)
	for _, win in ipairs(vim.fn.win_findbuf(session.buf)) do
		setup_window(win, session)
	end
end

---@param session PrsSession
---@param section table
---@return integer? row
local function section_row(session, section)
	local pos = vim.api.nvim_buf_get_extmark_by_id(session.buf, M.SECTION_NS, section.mark, {})
	return pos[1]
end

---@param section table
---@return string identifies the section across renders
local function section_key(section)
	if section.comment and section.comment.id then
		return "comment:" .. section.comment.id
	end
	if section.thread then
		return "thread:" .. section.thread.id
	end
	if section.stack_line then
		return "stack_line:" .. section.stack_line.number
	end
	return section.field and ("meta:" .. section.field) or section.kind
end

---@class PrsCursorAnchor
---@field win integer
---@field key string? the section the cursor is in
---@field offset integer rows below that section's start
---@field row integer 0-based, used when the section is gone
---@field col integer

-- A re-render moves text around (a reply grows its thread, a refresh re-sorts the
-- threads): cursors are kept relative to their section, not to a row number.
---@param session PrsSession
---@return PrsCursorAnchor[]
local function anchor_cursors(session)
	local anchors = {}
	for _, win in ipairs(vim.fn.win_findbuf(session.buf)) do
		local pos = vim.api.nvim_win_get_cursor(win)
		local anchor = { win = win, row = pos[1] - 1, col = pos[2], offset = 0 }
		for _, section in ipairs(session.sections or {}) do
			local start = section_row(session, section)
			if start and start <= anchor.row then
				anchor.key, anchor.offset = section_key(section), anchor.row - start
			end
		end
		table.insert(anchors, anchor)
	end
	return anchors
end

---@param session PrsSession
---@param anchors PrsCursorAnchor[]
local function restore_cursors(session, anchors)
	local buf = session.buf
	local line_count = vim.api.nvim_buf_line_count(buf)
	local spans = {}
	for i, section in ipairs(session.sections) do
		local next_section = session.sections[i + 1]
		spans[section_key(section)] = {
			start = section_row(session, section),
			last = next_section and section_row(session, next_section) - 1 or line_count - 1,
		}
	end
	for _, anchor in ipairs(anchors) do
		if vim.api.nvim_win_is_valid(anchor.win) and vim.api.nvim_win_get_buf(anchor.win) == buf then
			local span = anchor.key and spans[anchor.key]
			local row = span and math.min(span.start + anchor.offset, span.last) or anchor.row
			row = math.max(0, math.min(row, line_count - 1))
			-- Inside a thread that just collapsed: onto its fold line.
			vim.api.nvim_win_call(anchor.win, function()
				local fold_start = vim.fn.foldclosed(row + 1)
				if fold_start ~= -1 then
					row = fold_start - 1
				end
			end)
			local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
			pcall(vim.api.nvim_win_set_cursor, anchor.win, { row + 1, math.min(anchor.col, #line) })
		end
	end
end

---@param session PrsSession
---@param pr PrsPullRequest
---@param opts { preserve_dirty: boolean?, keep_undo: boolean?, keep_baseline: boolean?, capture: boolean? }?
---  preserve_dirty: keep the text of fields with unsaved edits instead of the PR's.
---  keep_undo: join the re-render with the previous undo step (restores after a
---    read-only violation) instead of clearing the undo history (fresh data from
---    GitHub: undoing past it would re-send stale text).
---  keep_baseline: don't reset baselines from `pr` (it isn't newer data).
---  capture: false to skip reading the threads' fold state first (the caller just set
---    `session.expanded` to what it wants).
local function render_into(session, pr, opts)
	opts = opts or {}
	if opts.capture ~= false then
		M.capture_folds(session)
	end
	local buf = session.buf
	local values = {}
	if opts.preserve_dirty then
		for _, region in ipairs(session.regions) do
			local text = regions.text(buf, region)
			if text ~= session.baseline[region.field] then
				values[region.field] = text
			end
		end
	end

	local stack = require("prs.stack")
	stack.ensure(session, pr)
	session.stack_model = stack.model(pr)
	local layout = render.layout(pr, {
		editable = true,
		values = values,
		stack = session.stack_model,
		expanded = session.expanded,
	})
	local anchors = anchor_cursors(session)

	session.rendering = true
	vim.bo[buf].modifiable = true
	vim.bo[buf].readonly = false
	if opts.keep_undo then
		vim.api.nvim_buf_call(buf, function()
			pcall(vim.cmd, "undojoin")
		end)
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
	else
		-- Documented way to clear the undo history (:h clear-undo).
		local undolevels = vim.api.nvim_get_option_value("undolevels", { buf = buf })
		vim.api.nvim_set_option_value("undolevels", -1, { buf = buf })
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
		vim.api.nvim_set_option_value("undolevels", undolevels, { buf = buf })
	end

	vim.api.nvim_buf_clear_namespace(buf, M.NAMESPACE, 0, -1)
	vim.api.nvim_buf_clear_namespace(buf, M.SECTION_NS, 0, -1)
	--- The folds are rebuilt while no virt_lines exist: `normal! zE` walks the decorations, and Neovim 0.13
	--- can crash in the marktree there. The thread boxes are drawn right after.
	session.folds = layout.folds
	apply_folds(session)
	render.apply_extmarks(buf, M.NAMESPACE, layout.extmarks)
	session.sections = {}
	for _, section in ipairs(layout.sections) do
		local mark = vim.api.nvim_buf_set_extmark(buf, M.SECTION_NS, section.row, 0, { right_gravity = false })
		local kept = vim.tbl_extend("force", section, { mark = mark })
		-- Edits above move it: the mark is the truth.
		kept.row = nil
		table.insert(session.sections, kept)
	end

	session.regions = regions.attach(buf, layout.regions)
	if not opts.keep_baseline then
		session.baseline = {}
		for _, spec in ipairs(layout.regions) do
			session.baseline[spec.field] = spec.baseline
		end
	end
	session.pr = pr
	regions.decorate(buf, session.regions)
	restore_cursors(session, anchors)

	guard.reset(session)
	session.rendering = false
	guard.update(session)
	autosave.refresh_status(session)
end

---@return integer? win A window showing the session's buffer, the current one first
local function window_of(session)
	local wins = vim.fn.win_findbuf(session.buf)
	if vim.tbl_contains(wins, vim.api.nvim_get_current_win()) then
		return vim.api.nvim_get_current_win()
	end
	return wins[1]
end

-- Into `session.expanded`, so a re-render or the <CR> menu starts from what the user sees.
-- Only what differs from the default is kept: a thread left as shown follows its state
-- when it changes (resolved on GitHub collapses), and a window whose folds are gone
-- doesn't read as "all expanded".
---@param session PrsSession
function M.capture_folds(session)
	local win = window_of(session)
	if not win then
		return
	end
	local expanded = {}
	vim.api.nvim_win_call(win, function()
		for _, section in ipairs(session.sections or {}) do
			local row = section.kind == "thread" and section_row(session, section)
			if row and vim.fn.foldlevel(row + 1) > 0 then
				local open = vim.fn.foldclosed(row + 1) == -1
				if open == render.thread_collapsed(section.thread) then
					expanded[section.thread.id] = open
				end
			end
		end
		for _, fold in ipairs(session.folds or {}) do
			if fold.stack and vim.fn.foldlevel(fold.start_row + 1) > 0 then
				local open = vim.fn.foldclosed(fold.start_row + 1) == -1
				if open == render.stack_collapsed(fold.model, nil) then
					expanded[render.STACK_KEY] = open
				end
			end
		end
	end)
	session.expanded = expanded
end

---@param session PrsSession
---@param thread_id string
---@param open boolean
function M.set_thread_open(session, thread_id, open)
	session.expanded[thread_id] = open
	for _, win in ipairs(vim.fn.win_findbuf(session.buf)) do
		vim.api.nvim_win_call(win, function()
			for _, section in ipairs(session.sections) do
				if section.kind == "thread" and section.thread.id == thread_id then
					pcall(vim.cmd, string.format("%d%s", section_row(session, section) + 1, open and "foldopen" or "foldclose"))
				end
			end
		end)
	end
end

-- 'foldtext': a closed fold hides the header's extmarks, so they're rebuilt here.
---@return table
function M.foldtext()
	local session = sessions[vim.api.nvim_get_current_buf()]
	if session then
		local start = vim.v.foldstart - 1
		for _, fold in ipairs(session.folds or {}) do
			if fold.stack and fold.start_row == start then
				return render.stack_fold_chunks(fold.model)
			end
		end
		for _, section in ipairs(session.sections) do
			if section.kind == "thread" and section_row(session, section) == start then
				return render.fold_chunks(section.thread)
			end
		end
	end
	return { { vim.fn.foldtext() } }
end

---@param session PrsSession
---@return PrsSection?
function M.section_at_cursor(session)
	local row = M.cursor(session)
	if not row then
		return nil
	end
	local found
	for _, section in ipairs(session.sections or {}) do
		local start = section_row(session, section)
		if start and start <= row then
			found = section
		end
	end
	return found
end

---Puts the cursor of the current window on a comment of the conversation, or on the thread that
---holds it.
---@param session PrsSession
---@param id string GraphQL node id of the comment
---@return boolean found
function M.goto_comment(session, id)
	for _, section in ipairs(session.sections or {}) do
		local hit = section.comment and section.comment.id == id
		for _, comment in ipairs(section.thread and section.thread.comments or {}) do
			hit = hit or comment.id == id
		end
		local row = hit and section_row(session, section)
		if row and vim.api.nvim_get_current_buf() == session.buf then
			vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
			return true
		end
	end
	return false
end

---@param session PrsSession
---@return PrsThread? the thread under the cursor, on its header or in one of its comments
function M.thread_at_cursor(session)
	local section = M.section_at_cursor(session)
	return section and section.thread or nil
end

---@param session PrsSession
---@return PrsComment? the comment under the cursor, in a thread or the conversation
function M.comment_at_cursor(session)
	local section = M.section_at_cursor(session)
	return section and section.kind == "comment" and section.comment or nil
end

---@param session PrsSession
---@return PrsReviewer? the reviewer whose handle (or state icon) is under the cursor
function M.reviewer_at_cursor(session)
	local section = M.section_at_cursor(session)
	if not (section and section.reviewers) then
		return nil
	end
	local _, col = M.cursor(session)
	for _, span in ipairs(section.reviewers) do
		if col >= span.start_col and col < span.end_col then
			return span.reviewer
		end
	end
	return nil
end

---@param session PrsSession
---@param direction 1|-1
local function jump_thread(session, direction)
	local row = M.cursor(session)
	if not row then
		return
	end
	local rows = {}
	for _, section in ipairs(session.sections) do
		if section.kind == "thread" then
			table.insert(rows, section_row(session, section))
		end
	end
	if direction < 0 then
		rows = vim.fn.reverse(rows)
	end
	for _, r in ipairs(rows) do
		if (direction > 0 and r > row) or (direction < 0 and r < row) then
			vim.api.nvim_win_set_cursor(0, { r + 1, 0 })
			return
		end
	end
	notify.notify("Threads", direction > 0 and "no next thread" or "no previous thread", vim.log.levels.INFO)
end

-- From the PR already loaded, without fetching.
---@param session PrsSession
---@param opts { capture: boolean?, keep_undo: boolean? }? as render_into's
function M.rerender(session, opts)
	if session.closed or not vim.api.nvim_buf_is_valid(session.buf) then
		return
	end
	opts = opts or {}
	render_into(session, session.pr, { preserve_dirty = true, keep_baseline = true, capture = opts.capture, keep_undo = opts.keep_undo })
end

---@param session PrsSession
---@param field 'title'|'body'
function M.focus_field(session, field)
	for _, region in ipairs(session.regions) do
		if region.field == field then
			vim.schedule(function()
				if session.closed or vim.api.nvim_get_current_buf() ~= session.buf then
					return
				end
				local _, _, er, ec = regions.range(session.buf, region)
				vim.api.nvim_win_set_cursor(0, { er + 1, ec })
				guard.update(session)
				vim.cmd("startinsert!")
			end)
			return
		end
	end
end

---Returns a write's callback: on success, reloads the buffer to show what GitHub has now.
---@param session PrsSession
---@param message string
---@return fun(ok: boolean, err: PrsError?)
function M.after_write(session, message)
	return function(_, err)
		if err then
			notify.error(err)
			return
		end
		notify.notify("Updated", message, vim.log.levels.INFO)
		M.refresh(session, { quiet = true })
	end
end

-- Unsaved edits are saved first, and kept.
---@param session PrsSession
---@param opts { quiet: boolean? }?
function M.refresh(session, opts)
	opts = opts or {}
	autosave.settle(session)
	pr_api.fetch(session.repo, session.number, function(pr, err)
		if err then
			notify.error(err)
			return
		end
		if session.closed then
			return
		end
		render_into(session, pr, { preserve_dirty = true })
		autosave.reset_status(session)
		if not opts.quiet then
			notify.notify("Refreshed", string.format("#%d reloaded", pr.number), vim.log.levels.INFO)
		end
	end)
end

---@param session PrsSession
local function region_at_cursor(session)
	local row, col = M.cursor(session)
	if not row then
		return nil
	end
	return regions.at(session.buf, session.regions, row, col), row, col
end

---@param session PrsSession
local function set_keymaps(session)
	local buf = session.buf
	local function map(mode, lhs, rhs, desc, expr)
		vim.keymap.set(mode, lhs, rhs, { buffer = buf, desc = desc, expr = expr, nowait = true })
	end

	map("n", "<CR>", function()
		require("prs.actions").open(session)
	end, "PR actions")

	for _, key in ipairs({ "q", "<Esc>" }) do
		map("n", key, function()
			local peek = require("prs.peek")
			if peek.is(vim.api.nvim_get_current_win()) then
				peek.close()
			else
				vim.api.nvim_feedkeys(vim.keycode(key), "n", false)
			end
		end, "Close the preview")
	end

	map("n", "go", function()
		local url = ui.url_under_cursor()
		if not url then
			notify.notify("No URL", "no URL under cursor", vim.log.levels.INFO)
			return
		end
		vim.ui.open(url)
	end, "Open URL under cursor")

	local function open_link(split)
		return function()
			if not require("prs").open_link({ split = split }) then
				notify.notify("No PR Link", "no PR link under cursor", vim.log.levels.INFO)
			end
		end
	end
	map("n", "gb", function()
		if not require("prs.stack").open_at_cursor(session) then
			open_link(true)()
		end
	end, "Open the PR of the stack line, or the linked PR, in a split to the right")
	map("n", "gB", open_link(false), "Open the linked PR in this window")

	map("n", "K", function()
		return require("prs.hover").at_cursor() and "" or "K"
	end, "Show the linked PR / keyword lookup", true)

	map("n", "gf", function()
		local thread = M.thread_at_cursor(session)
		if not thread then
			return "gf"
		end
		vim.schedule(function()
			require("prs.files").open_thread(session.pr, thread)
		end)
		return ""
	end, "Open the review thread's file / goto file", true)

	map("n", "R", function()
		M.refresh(session)
	end, "Refresh the PR")

	map("n", "]t", function()
		jump_thread(session, 1)
	end, "Next review thread")
	map("n", "[t", function()
		jump_thread(session, -1)
	end, "Previous review thread")

	local function guard_single_line(key)
		return function()
			local region = region_at_cursor(session)
			if region and region.single_line then
				return ""
			end
			return key
		end
	end
	map("n", "o", guard_single_line("o"), "Open line below", true)
	map("n", "O", guard_single_line("O"), "Open line above", true)
	map("i", "<CR>", guard_single_line("<CR>"), "New line", true)

	-- At a field's edge these would join it with the read-only text around it.
	map("i", "<BS>", function()
		local region, row, col = region_at_cursor(session)
		if region and regions.is_at_start(buf, region, row, col) then
			return ""
		end
		return "<BS>"
	end, "Backspace", true)
	map("i", "<Del>", function()
		local region, row, col = region_at_cursor(session)
		if region and regions.is_at_end(buf, region, row, col) then
			return ""
		end
		return "<Del>"
	end, "Delete", true)
end

---@param session PrsSession
local function close_session(session)
	if session.closed then
		return
	end
	autosave.settle(session)
	autosave.close(session)
	sessions[session.buf] = nil
	local key = pr_key(session.repo, session.number)
	if buffers_by_pr[key] == session.buf then
		buffers_by_pr[key] = nil
	end
	pcall(vim.api.nvim_del_augroup_by_name, "prs_buffer_" .. session.buf)
end

---@param session PrsSession
local function set_autocmds(session)
	local buf = session.buf
	local group = vim.api.nvim_create_augroup("prs_buffer_" .. buf, { clear = true })
	local function on(events, fn)
		vim.api.nvim_create_autocmd(events, { group = group, buffer = buf, callback = fn })
	end

	on({ "TextChanged", "TextChangedI", "TextChangedP" }, function()
		guard.on_change(session)
	end)
	on({ "CursorMoved", "CursorMovedI", "BufEnter", "InsertEnter" }, function()
		guard.update(session)
	end)
	on("BufWriteCmd", function()
		autosave.flush(session)
	end)
	-- Scheduled: the mode may still read as insert inside InsertLeave.
	on("InsertLeave", function()
		vim.schedule(function()
			if not session.closed and autosave.is_dirty(session) then
				autosave.changed(session)
			end
		end)
	end)
	-- Deferred a tick: when the buffer is being deleted, BufUnload runs right after and
	-- saves synchronously; the deferred flush then sees the closed session and skips.
	on({ "BufLeave", "BufHidden" }, function()
		vim.schedule(function()
			if not session.closed and autosave.is_dirty(session) then
				autosave.flush(session)
			end
		end)
	end)
	on({ "BufUnload", "BufWipeout" }, function()
		close_session(session)
	end)
	on("BufWinEnter", function()
		local win = vim.api.nvim_get_current_win()
		if vim.api.nvim_win_get_buf(win) ~= buf then
			win = vim.fn.win_findbuf(buf)[1] or win
		end
		setup_window(win, session)
	end)
	on("BufWinLeave", function()
		if not session.closed then
			M.capture_folds(session)
		end
	end)
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	group = vim.api.nvim_create_augroup("prs_view", { clear = true }),
	callback = function()
		for _, session in pairs(sessions) do
			if not session.closed then
				autosave.settle(session)
			end
		end
	end,
})

-- Not the markdown filetype: a formatter rewriting the buffer on `:w` would fight the
-- read-only structure.
---@param buf integer
local function set_filetype(buf)
	ui.markdown_filetype(buf, M.FILETYPE)
	-- Indent guides draw through the read-only text (tables, wrapped lines).
	vim.b[buf].snacks_indent = false
	vim.b[buf].miniindentscope_disable = true
	vim.b[buf].disable_autoformat = true
	vim.b[buf].autoformat = false
end

---@param pr PrsPullRequest
---@param buf integer? Reuse this buffer (`:e prs://...`)
---@return PrsSession
local function create_session(pr, buf)
	buf = buf or vim.api.nvim_create_buf(true, false)
	-- acwrite: `:w` runs BufWriteCmd (save now), and 'modified' tracks unsaved edits.
	vim.bo[buf].buftype = "acwrite"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	local name = M.buffer_name(pr.repo, pr.number)
	if vim.api.nvim_buf_get_name(buf) ~= name then
		pcall(vim.api.nvim_buf_set_name, buf, name)
	end
	set_filetype(buf)

	---@type PrsSession
	local session = {
		buf = buf,
		repo = pr.repo,
		number = pr.number,
		pr = pr,
		regions = {},
		baseline = {},
		sections = {},
		expanded = {},
		saving = false,
		pending = false,
		has_saved = false,
		closed = false,
	}
	sessions[buf] = session
	buffers_by_pr[pr_key(pr.repo, pr.number)] = buf

	render_into(session, pr)
	set_keymaps(session)
	set_autocmds(session)
	return session
end

---@param session PrsSession
---@param win integer
---@param split boolean
local function show(session, win, split)
	if not vim.api.nvim_win_is_valid(win) then
		win = vim.api.nvim_get_current_win()
	end
	if split then
		vim.api.nvim_open_win(session.buf, true, { split = "right", win = win })
		return
	end
	if vim.api.nvim_win_get_buf(win) ~= session.buf then
		vim.api.nvim_win_set_buf(win, session.buf)
	end
	vim.api.nvim_set_current_win(win)
end

---@param repo string owner/name
---@param number integer
---@param opts { buf: integer?, focus_field: ('title'|'body')?, quiet: boolean?, win: integer?, split: boolean?, peek: boolean?, comment: { id: string, url: string? }? }?
---  win: where to show it, defaults to the current window as of this call (the fetch
---    is async: the cursor may have moved by the time it's back).
---  split: in a new vertical split, right of `win`.
---  peek: `win` is the float of `prs.peek`. Without it, a `win` that is the peek closes it and the main
---    window is used instead.
---  comment: put the cursor on that comment; when the buffer does not show it, open its url.
function M.open(repo, number, opts)
	opts = opts or {}
	number = tonumber(number) --[[@as integer]]
	local win = opts.win or vim.api.nvim_get_current_win()
	if not opts.peek then
		win = require("prs.peek").release(win)
	end
	if not opts.quiet then
		notify.notify("Loading", string.format("fetching %s#%d…", repo, number), vim.log.levels.INFO, { id = "prs_loading" })
	end
	pr_api.fetch(repo, number, function(pr, err)
		if err then
			notify.error(err)
			return
		end
		last_viewed = { repo = pr.repo, number = pr.number }

		local buf = buffers_by_pr[pr_key(pr.repo, pr.number)]
		local session = buf and sessions[buf]
		if session and vim.api.nvim_buf_is_valid(buf) then
			render_into(session, pr, { preserve_dirty = true })
			autosave.reset_status(session)
		else
			-- `opts.buf` was created by `:e prs://...`; drop it if the PR already has one.
			if opts.buf and buf and vim.api.nvim_buf_is_valid(buf) then
				opts.buf = nil
			end
			session = create_session(pr, opts.buf)
		end

		if opts.peek and not vim.api.nvim_win_is_valid(win) then
			return
		end
		show(session, win, opts.split == true)
		guard.update(session)
		if opts.focus_field then
			M.focus_field(session, opts.focus_field)
		end
		if opts.comment and not M.goto_comment(session, opts.comment.id) and opts.comment.url then
			vim.ui.open(opts.comment.url)
		end
	end)
end

return M
