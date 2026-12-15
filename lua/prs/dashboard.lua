local config = require("prs.config")
local files = require("prs.files")
local honcho = require("honcho")
local hover = require("prs.hover")
local inbox = require("prs.inbox")
local layout = require("prs.dashboard_layout")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

M.FILETYPE = "prs_dashboard"
M.NAME = "prs://dashboard"
---Under the pickers and hover floats of other plugins, which sit at 50.
M.ZINDEX = 20
---Wait before the preview follows the cursor, so scrolling through rows fetches nothing.
M.PREVIEW_DELAY_MS = 150

local NS = vim.api.nvim_create_namespace("prs_dashboard")
local PREVIEW_NS = vim.api.nvim_create_namespace("prs_dashboard_preview")
local GROUP = "prs_dashboard"

local THREADS_WIDTH = 4
local AGE_WIDTH = 4
local HINT = "R refresh · ? help "
local AGE_STEP = "older than a week"

---@type table<PrsInboxColumn, string>
local COLUMN_TITLES = { mine = "My PRs", others = "Others' PRs" }
---@type table<PrsInboxGroup, string>
local GROUP_TITLES = { act = "To do", wait = "Waiting", rest = "The rest" }

---`<C-w>` keys a section float hands to its host window.
local WINCMD_KEYS = "hjklcqoTsvSnwWptbxrRHJKLz+-<>=_|^"

---@class PrsDashboardOrigin
---@field win integer
---@field mode string

---@class PrsDashboardSource
---@field status 'loading'|'ok'|'error'
---@field err PrsError?

---One rendering of the dashboard buffer: the floats drawn over a window that shows it.
---@class PrsDashboardView
---@field host_win integer
---@field host_buf integer
---@field tab integer
---@field wins table<string, integer> section id -> window
---@field bufs table<string, integer>
---@field shown table<string, PrsInboxPr[]> what the lines of each section stand for
---@field placed table<string, string> last geometry and title of each float, to skip no-op moves
---@field labels table<string, { win: integer, buf: integer }> the titles of columns and groups: one-row floats nobody can enter
---@field rects PrsRect[]
---@field stacked boolean? the last layout was one column
---@field cursors table<string, integer[]> last cursor of each section
---@field stamp string? host size and data version of the last render
---@field preview_win integer?
---@field preview_buf integer
---@field preview_key string? the PR the preview shows
---@field preview_wait integer
---@field last_section string?
---@field hosting boolean the host window is entered on purpose, not to be sent back to a section
---@field closing boolean

---What the buffer is, whichever windows show it.
---@class PrsDashboardState
---@field buf integer
---@field origin PrsDashboardOrigin
---@field views table<integer, PrsDashboardView> by host window
---@field memory { cursors: table<string, integer[]>, last_section: string? } of the last view that went away
---@field version integer bumped by every change of the data
---@field sources table<string, PrsDashboardSource>
---@field raw PrsInboxSources
---@field viewer string
---@field sections table<string, PrsInboxPr[]>
---@field generation integer
---@field previews table<string, PrsPullRequest>
---@field restore { url: string, section: string }? the row to go back to after a refresh

---Nil while there is no dashboard buffer: every entry point checks `is_open()` first.
---@type PrsDashboardState?
local model

---Declared here, defined with the windows' bookkeeping below.
local sync

---@return boolean
local function is_open()
	return model ~= nil and vim.api.nvim_buf_is_valid(model.buf)
end

---@param text string
---@param width integer display cells
---@return string
local function fit(text, width)
	if vim.fn.strdisplaywidth(text) <= width then
		return text
	end
	local chars = vim.fn.strchars(text)
	while chars > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, chars)) > width - 1 do
		chars = chars - 1
	end
	return vim.fn.strcharpart(text, 0, chars) .. "…"
end

---@param text string
---@param width integer
---@return string
local function pad_right(text, width)
	return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

---@param text string
---@param width integer
---@return string
local function pad_left(text, width)
	return string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text))) .. text
end

---@class PrsDashboardRow
---@field text string
---@field spans { [1]: integer, [2]: integer, [3]: string }[] byte start, byte end, highlight

---`#123 title` (the repo is in the header above its PRs), then the CI state, the open
---threads and the age, which stay whole when the title is cut.
---@param pr PrsInboxPr
---@param width integer display cells
---@param now integer? Unix time, for tests
---@return PrsDashboardRow
function M.format_row(pr, width, now)
	local ci = pr.ci and style.CHECKS[pr.ci]
	local threads = pr.open_threads > 0 and (style.THREAD_COUNT_ICON .. pr.open_threads) or ""
	local right_ci = ci and ci.icon or " "
	local right_threads = pad_left(threads, THREADS_WIDTH)
	local right_age = pad_left(inbox.age(pr.created_at, now), AGE_WIDTH)
	local right = string.format(" %s %s %s", right_ci, right_threads, right_age)

	local ref = "#" .. pr.number
	local room = math.max(1, width - vim.fn.strdisplaywidth(right) - 1)
	local left = pad_right(fit(ref .. " " .. pr.title, room), room)
	local text = left .. " " .. right

	local spans = { { 0, math.min(#ref, #left), "Special" } }
	local ci_start = #left + 2
	if ci then
		table.insert(spans, { ci_start, ci_start + #right_ci, ci.hl })
	end
	if threads ~= "" then
		local threads_start = ci_start + #right_ci + 1 + (#right_threads - #threads)
		table.insert(spans, { threads_start, threads_start + #threads, "DiagnosticWarn" })
	end
	table.insert(spans, { #text - #right_age, #text, "Comment" })
	return { text = text, spans = spans }
end

---@param id string
---@return PrsInboxSection
local function section_def(id)
	for _, section in ipairs(inbox.sections()) do
		if section.id == id then
			return section
		end
	end
	error("unknown section " .. id)
end

---@param id string
---@return 'loading'|'ok'|'error' status
---@return PrsError? err
local function section_status(id)
	local failure
	for _, request in ipairs(section_def(id).deps) do
		local source = model.sources[request] or { status = "loading" }
		if source.status == "loading" then
			return "loading", nil
		end
		failure = failure or source.err
	end
	return failure and "error" or "ok", failure
end

---@return boolean
local function is_loading()
	for _, source in pairs(model.sources) do
		if source.status == "loading" then
			return true
		end
	end
	return false
end

---@param buf integer
---@param lines string[]
local function set_lines(buf, lines)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].modified = false
end

---A buffer nobody can type in: Insert mode is left as soon as it starts.
---@param buf integer
local function read_only(buf)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = M.FILETYPE
	vim.api.nvim_create_autocmd("InsertEnter", {
		buffer = buf,
		callback = function()
			vim.cmd.stopinsert()
		end,
	})
end

---@param wipe boolean? the buffer goes away with its last window (the help float)
---@return integer buf
local function scratch(wipe)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = wipe and "wipe" or "hide"
	read_only(buf)
	return buf
end

---Window-local, whatever the global value is.
---@param win integer
---@param opts table<string, any>
local function window_options(win, opts)
	for name, value in pairs(opts) do
		vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
	end
end

---@param win integer
---@return boolean
local function is_normal(win)
	return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == ""
end

---@param view PrsDashboardView
---@param win integer
---@return string? id
local function section_of_win(view, win)
	for id, section_win_id in pairs(view.wins) do
		if section_win_id == win then
			return id
		end
	end
end

---The rendering a window belongs to, as its host or as one of its floats.
---@param win integer
---@return PrsDashboardView? view
---@return string? id the section, when the window is one
local function view_of_win(win)
	if not model then
		return nil
	end
	if model.views[win] then
		return model.views[win], nil
	end
	for _, view in pairs(model.views) do
		local id = section_of_win(view, win)
		if id then
			return view, id
		end
	end
end

---The rendering of the current window, else the first one of the current tab.
---@return PrsDashboardView?
local function current_view()
	local view = view_of_win(vim.api.nvim_get_current_win())
	if view or not model then
		return view
	end
	local tab = vim.api.nvim_get_current_tabpage()
	local hosts = vim.tbl_keys(model.views)
	table.sort(hosts)
	for _, host in ipairs(hosts) do
		if model.views[host].tab == tab then
			return model.views[host]
		end
	end
end

---@param view PrsDashboardView
---@param id string
---@return integer? win
local function section_win(view, id)
	local win = view.wins[id]
	return win and vim.api.nvim_win_is_valid(win) and win or nil
end

---@param view PrsDashboardView
---@param id string
---@return PrsInboxPr?
local function pr_in_section(view, id)
	local win = section_win(view, id)
	return win and view.shown[id] and view.shown[id][vim.api.nvim_win_get_cursor(win)[1]] or nil
end

---The PR under the cursor of the current window, when it is one of the sections.
---@return PrsInboxPr?
---@return string? section id
function M.pr_at_cursor()
	local view, id = view_of_win(vim.api.nvim_get_current_win())
	if not view or not id then
		return nil
	end
	return pr_in_section(view, id), id
end

---@param pr PrsInboxPr|PrsPullRequest
---@return string
local function pr_key(pr)
	return string.format("%s#%d", pr.repo, pr.number)
end

---The color of comments without their italic: an italic rule reads as slashes. The column
---titles are `Title` in bold.
local function define_highlights()
	local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
	local faint = comment.fg and { fg = comment.fg } or { link = "NonText" }
	faint.default = true
	vim.api.nvim_set_hl(0, "PrsDashboardRule", faint)
	vim.api.nvim_set_hl(0, "PrsDashboardGroup", vim.deepcopy(faint))
	vim.api.nvim_set_hl(0, "PrsDashboardRepo", { link = "Special", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardBorder", { link = "Title", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardBorderActive", { link = "FloatBorder", default = true })
	local title = vim.api.nvim_get_hl(0, { name = "Title", link = false })
	vim.api.nvim_set_hl(0, "PrsDashboardColumn", { fg = title.fg, bold = true, default = true })
end
define_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("prs_dashboard_rule", { clear = true }),
	callback = define_highlights,
})

---Wider than any section: a virtual line is cut at the edge of its window.
local RULE = string.rep("─", 300)

---@param line PrsLineAbove
---@param width integer
---@return table[] chunks of a virtual line
local function virt_line(line, width)
	if line.kind == "repo" then
		return { { (line.repo:match("[^/]+$") or line.repo) .. " ", "PrsDashboardRepo" }, { RULE, "PrsDashboardRule" } }
	elseif line.kind == "age" then
		return { { pad_left(AGE_STEP, width), "PrsDashboardGroup" } }
	end
	return { { RULE, "PrsDashboardRule" } }
end

---@class PrsDashboardContent
---@field lines string[]
---@field rows PrsDashboardRow[]
---@field shown PrsInboxPr[] the PR of each line, none for a message
---@field above PrsLineAbove[][] the virtual lines above each row
---@field hidden integer rows the float is too short to show
---@field fitting integer rows above the `+N more` footer

---@param buf integer
---@param content PrsDashboardContent
---@param width integer
local function paint(buf, content, width)
	vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
	for i, row in ipairs(content.rows) do
		for _, span in ipairs(row.spans) do
			pcall(vim.api.nvim_buf_set_extmark, buf, NS, i - 1, span[1], { end_col = span[2], hl_group = span[3] })
		end
		local lines = vim.tbl_map(function(line)
			return virt_line(line, width)
		end, content.above[i] or {})
		if #lines > 0 then
			pcall(vim.api.nvim_buf_set_extmark, buf, NS, i - 1, 0, { virt_lines = lines, virt_lines_above = true })
		end
	end
	if content.hidden > 0 then
		local text = string.format(" +%d more", content.hidden)
		pcall(
			vim.api.nvim_buf_set_extmark,
			buf,
			NS,
			content.fitting - 1,
			0,
			{ virt_lines = { { { text, "PrsDashboardGroup" } } } }
		)
	end
end

---@param message string
---@param hl string
---@return PrsDashboardContent
local function message_content(message, hl)
	return {
		lines = { message },
		rows = { { text = message, spans = { { 0, #message, hl } } } },
		shown = {},
		above = {},
		hidden = 0,
		fitting = 1,
	}
end

---@param id string
---@return PrsInboxPr[]
local function section_prs(id)
	return model.sections[id] or {}
end

---The PRs of a section a repo after the other, with the virtual lines above each.
---@param id string
---@param now integer? Unix time, for tests
---@return PrsInboxPr[] ordered
---@return PrsLineAbove[][] above
local function section_plan(id, now)
	local ordered = layout.group_by_repo(section_prs(id))
	local entries = vim.tbl_map(function(pr)
		return { repo = pr.repo, old = inbox.is_week_old(pr.created_at, now) }
	end, ordered)
	return ordered, layout.plan(entries)
end

---@param id string
---@param inner integer width of the window
---@param height integer height of the window
---@return PrsDashboardContent
local function section_content(id, inner, height)
	local status, err = section_status(id)
	if status == "loading" then
		return message_content("Loading…", "Comment")
	end
	if status == "error" then
		local message = ((err and err.message) or "failed"):gsub("%s+", " ")
		return message_content(fit(message, inner), "DiagnosticError")
	end
	local ordered, above = section_plan(id)
	local lines, rows = {}, {}
	for i, pr in ipairs(ordered) do
		rows[i] = M.format_row(pr, inner)
		lines[i] = rows[i].text
	end
	local hidden, fitting = layout.overflow(above, height)
	return { lines = lines, rows = rows, shown = ordered, above = above, hidden = hidden, fitting = fitting }
end

---@param id string
---@return boolean
local function is_visible(id)
	return section_status(id) ~= "ok" or #section_prs(id) > 0
end

---@param id string
---@return string
local function section_title(id)
	local status = section_status(id)
	local title = section_def(id).title
	if status == "loading" then
		return string.format(" %s … ", title)
	end
	if status == "error" then
		return string.format(" %s · error ", title)
	end
	return string.format(" %s (%d) ", title, #section_prs(id))
end

local BORDER = "FloatBorder:PrsDashboardBorder,FloatTitle:PrsDashboardBorder"
local BORDER_ACTIVE = "FloatBorder:PrsDashboardBorderActive,FloatTitle:PrsDashboardBorderActive"

---The focused section stands out.
local function highlight_borders()
	if not model then
		return
	end
	local current = vim.api.nvim_get_current_win()
	for _, view in pairs(model.views) do
		for _, win in pairs(view.wins) do
			if vim.api.nvim_win_is_valid(win) then
				window_options(win, { winhighlight = win == current and BORDER_ACTIVE or BORDER })
			end
		end
	end
end

---Virtual lines above the first line (its repo header) show only with the window's filler set: without it,
---the float starts on the first PR and the header looks scrolled away. Kept when the whole list fits.
---@param win integer
---@param content PrsDashboardContent
local function show_top(win, content)
	local first = content.above[1] and #content.above[1] or 0
	if first == 0 or content.hidden > 0 or not vim.api.nvim_win_is_valid(win) then
		return
	end
	vim.api.nvim_win_call(win, function()
		local view = vim.fn.winsaveview()
		if view.topline ~= 1 or view.topfill ~= first then
			view.topline, view.topfill = 1, first
			vim.fn.winrestview(view)
		end
	end)
end

---@param view PrsDashboardView
---@param rect PrsRect
---@return table nvim_open_win config of the float whose border box is the rectangle
local function float_config(view, rect)
	return {
		relative = "win",
		win = view.host_win,
		row = rect.row,
		col = rect.col,
		width = math.max(1, rect.width - 2),
		height = math.max(1, rect.height - 2),
		zindex = M.ZINDEX,
	}
end

local update_preview
local set_section_keymaps

---@param view PrsDashboardView
local function schedule_preview(view)
	view.preview_wait = view.preview_wait + 1
	local wait = view.preview_wait
	vim.defer_fn(function()
		if model and model.views[view.host_win] == view and view.preview_wait == wait then
			update_preview(view)
		end
	end, M.PREVIEW_DELAY_MS)
end

---@param view PrsDashboardView
---@param id string
---@param rect PrsRect
local function place_section(view, id, rect)
	local open_config = float_config(view, rect)
	local content = section_content(id, open_config.width, open_config.height)
	local lines = content.lines
	local title = section_title(id)
	local win = section_win(view, id)
	if not win then
		local buf = scratch()
		vim.b[buf].prs_dashboard_section = id
		set_lines(buf, lines)
		win = vim.api.nvim_open_win(
			buf,
			false,
			vim.tbl_extend("force", open_config, {
				style = "minimal",
				border = "rounded",
				focusable = false,
				mouse = true,
				title = { { title, "FloatTitle" } },
				title_pos = "left",
			})
		)
		window_options(win, { cursorline = true, wrap = false })
		view.wins[id], view.bufs[id] = win, buf
		local saved = view.cursors[id]
		if saved then
			pcall(vim.api.nvim_win_set_cursor, win, { math.min(saved[1], #lines), saved[2] })
		end
		set_section_keymaps(buf)
		vim.api.nvim_create_autocmd("CursorMoved", {
			group = GROUP,
			buffer = buf,
			callback = function()
				view.cursors[id] = vim.api.nvim_win_get_cursor(win)
				schedule_preview(view)
			end,
		})
	else
		local key = vim.inspect(open_config) .. title
		if view.placed[id] ~= key then
			vim.api.nvim_win_set_config(
				win,
				vim.tbl_extend("force", open_config, { title = { { title, "FloatTitle" } }, title_pos = "left" })
			)
		end
	end
	view.placed[id] = vim.inspect(open_config) .. title
	set_lines(view.bufs[id], lines)
	paint(view.bufs[id], content, open_config.width)
	view.shown[id] = content.shown
	show_top(win, content)
end

---@param view PrsDashboardView
---@param id string
local function remove_section(view, id)
	local win, buf = section_win(view, id), view.bufs[id]
	if win then
		view.cursors[id] = vim.api.nvim_win_get_cursor(win)
	end
	view.wins[id], view.bufs[id], view.shown[id], view.placed[id] = nil, nil, nil, nil
	if win then
		pcall(vim.api.nvim_win_close, win, true)
	end
	if buf and vim.api.nvim_buf_is_valid(buf) then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
	end
end

---@param view PrsDashboardView
---@param rect PrsRect
local function place_preview(view, rect)
	local open_config = float_config(view, rect)
	if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
		vim.api.nvim_win_set_config(view.preview_win, open_config)
		return
	end
	view.preview_win = vim.api.nvim_open_win(
		view.preview_buf,
		false,
		vim.tbl_extend("force", open_config, {
			style = "minimal",
			border = "rounded",
			focusable = false,
			title = { { " Preview ", "FloatTitle" } },
			title_pos = "left",
		})
	)
	window_options(view.preview_win, { wrap = true, linebreak = true, conceallevel = 2 })
end

---@param view PrsDashboardView
local function remove_preview(view)
	if view.preview_win and vim.api.nvim_win_is_valid(view.preview_win) then
		pcall(vim.api.nvim_win_close, view.preview_win, true)
	end
	view.preview_win = nil
end

---@param view PrsDashboardView
---@param id string
local function remove_label(view, id)
	local label = view.labels[id]
	view.labels[id] = nil
	if label and vim.api.nvim_win_is_valid(label.win) then
		pcall(vim.api.nvim_win_close, label.win, true)
	end
	if label and vim.api.nvim_buf_is_valid(label.buf) then
		pcall(vim.api.nvim_buf_delete, label.buf, { force = true })
	end
end

---The titles of columns and groups: one-row floats that no key or click enters, so the
---cursor only ever walks the PRs. Nothing here takes the focus.
---@param view PrsDashboardView
---@param labels PrsLabel[]
local function place_labels(view, labels)
	local keep = {}
	for _, label in ipairs(labels) do
		keep[label.id] = true
		local open_config = {
			relative = "win",
			win = view.host_win,
			row = label.row,
			col = label.col,
			width = math.max(1, label.width),
			height = 1,
			zindex = M.ZINDEX,
		}
		local entry = view.labels[label.id]
		if not (entry and vim.api.nvim_win_is_valid(entry.win)) then
			remove_label(view, label.id)
			local buf = scratch()
			local win = vim.api.nvim_open_win(
				buf,
				false,
				vim.tbl_extend("force", open_config, { style = "minimal", focusable = false })
			)
			window_options(win, { winhighlight = "NormalFloat:Normal" })
			entry = { win = win, buf = buf }
			view.labels[label.id] = entry
		else
			vim.api.nvim_win_set_config(entry.win, open_config)
		end
		local text, hl = " " .. label.text, "PrsDashboardColumn"
		if label.kind == "group" then
			text = text .. " " .. string.rep("─", math.max(0, label.width - vim.fn.strdisplaywidth(text) - 1))
			hl = "PrsDashboardGroup"
		end
		set_lines(entry.buf, { text })
		vim.api.nvim_buf_clear_namespace(entry.buf, NS, 0, -1)
		vim.api.nvim_buf_set_extmark(entry.buf, NS, 0, 0, { end_col = #text, hl_group = hl })
	end
	for _, id in ipairs(vim.tbl_keys(view.labels)) do
		if not keep[id] then
			remove_label(view, id)
		end
	end
end

---@param view PrsDashboardView
---@param lines string[]
---@param extmarks { line: integer, col: integer, opts: table }[]?
local function set_preview(view, lines, extmarks)
	set_lines(view.preview_buf, lines)
	vim.api.nvim_buf_clear_namespace(view.preview_buf, PREVIEW_NS, 0, -1)
	require("prs.render").apply_extmarks(view.preview_buf, PREVIEW_NS, extmarks or {})
end

---Follows the PR under the cursor, of the current section or else the last one visited.
---@param view PrsDashboardView
function update_preview(view)
	if not (view.preview_win and vim.api.nvim_win_is_valid(view.preview_win)) then
		return
	end
	local current_id = select(2, view_of_win(vim.api.nvim_get_current_win()))
	local id = (current_id and view.wins[current_id]) and current_id or view.last_section
	local pr = id and pr_in_section(view, id)
	if not pr then
		view.preview_key = nil
		set_preview(view, { "" })
		return
	end
	local key = pr_key(pr)
	if view.preview_key == key then
		return
	end
	view.preview_key = key
	local cached = model.previews[key]
	if cached then
		set_preview(view, hover.preview_layout(cached))
		return
	end
	set_preview(view, { "Loading " .. key .. "…" })
	local generation = model.generation
	pr_api.fetch(pr.repo, pr.number, function(full, err)
		if
			not model
			or model.views[view.host_win] ~= view
			or model.generation ~= generation
			or view.preview_key ~= key
		then
			return
		end
		if err then
			view.preview_key = nil
			set_preview(view, { key .. ": " .. err.message })
			return
		end
		model.previews[key] = full
		set_preview(view, hover.preview_layout(full))
	end)
end

---The scope at the left of the one line of the buffer; the totals and the hint sit at the right of every window.
local function render_header()
	local scope = config.options.dashboard.scope
	local names = vim.list_extend(vim.list_slice(scope.orgs), scope.repos)
	local left = " " .. (#names > 0 and table.concat(names, ", ") or "all of GitHub")
	local status = inbox.summary(model.sections)
	if status == "" then
		status = is_loading() and "loading…" or "nothing waiting for you"
	end
	set_lines(model.buf, { left })
	vim.api.nvim_buf_clear_namespace(model.buf, NS, 0, -1)
	vim.api.nvim_buf_set_extmark(model.buf, NS, 0, 0, {
		end_col = #left,
		hl_group = "Title",
		virt_text = { { status .. " · ", "Title" }, { HINT, "Comment" } },
		virt_text_pos = "right_align",
	})
end

---Moves focus into a section of the rendering: the last one visited, else the first.
---@param view PrsDashboardView
---@param prefer string? section id
---@return boolean moved
local function focus_section(view, prefer)
	local first = view.rects[1]
	for _, id in ipairs({ prefer or false, view.last_section or false, first and first.id or false }) do
		local win = id and section_win(view, id)
		if win then
			vim.api.nvim_set_current_win(win)
			return true
		end
	end
	return false
end

---Lays the floats of one rendering out again from the data and the host window's size.
---@param view PrsDashboardView
---@param force boolean? even when neither the size nor the data changed
local function render_view(view, force)
	if not is_open() or not vim.api.nvim_win_is_valid(view.host_win) then
		return
	end
	local width, height = vim.api.nvim_win_get_width(view.host_win), vim.api.nvim_win_get_height(view.host_win)
	local stamp = string.format("%d:%d:%d", width, height, model.version)
	if view.stamp == stamp and not force then
		return
	end
	view.stamp = stamp
	local current = vim.api.nvim_get_current_win()
	local columns = { mine = {}, others = {} }
	local last_group = {}
	local sections = inbox.sections()
	for _, section in ipairs(sections) do
		if is_visible(section.id) then
			local rows = 1
			if section_status(section.id) == "ok" then
				rows = layout.screen_rows(select(2, section_plan(section.id)))
			end
			local column = columns[section.column]
			local slot = { id = section.id, wanted = rows + 2 }
			slot.column_title = #column == 0 and COLUMN_TITLES[section.column] or nil
			if last_group[section.column] ~= section.group then
				slot.group_title = GROUP_TITLES[section.group]
				last_group[section.column] = section.group
			end
			table.insert(column, slot)
		end
	end
	local geometry = layout.compute(
		width,
		height,
		columns,
		{ stack_below = config.options.dashboard.stack_below, stacked = view.stacked }
	)
	view.stacked = geometry.stacked

	local placed, focus_lost = {}, false
	for _, rect in ipairs(geometry.sections) do
		placed[rect.id] = true
	end
	for _, section in ipairs(sections) do
		if not placed[section.id] and view.wins[section.id] then
			focus_lost = focus_lost or view.wins[section.id] == current
			remove_section(view, section.id)
		end
	end
	for _, rect in ipairs(geometry.sections) do
		place_section(view, rect.id, rect)
	end
	view.rects = geometry.sections
	place_labels(view, geometry.labels)
	if geometry.preview then
		place_preview(view, geometry.preview)
	else
		remove_preview(view)
	end
	if focus_lost and geometry.sections[1] then
		vim.api.nvim_set_current_win(view.wins[geometry.sections[1].id])
	end
	highlight_borders()
	update_preview(view)
end

---Draws the data again in every rendering.
local function render()
	if not is_open() then
		return
	end
	model.version = model.version + 1
	render_header()
	for _, view in pairs(model.views) do
		if view.tab == vim.api.nvim_get_current_tabpage() then
			render_view(view)
		end
	end
end

---Back on the row of the PR the cursor was on before a refresh.
local function restore_row()
	local target = model and model.restore
	if not target or is_loading() then
		return
	end
	model.restore = nil
	for _, view in pairs(model.views) do
		local win = section_win(view, target.section)
		for row, pr in ipairs(view.shown[target.section] or {}) do
			if win and pr.url == target.url then
				vim.api.nvim_win_set_cursor(win, { row, 0 })
				break
			end
		end
	end
end

---@param request string
---@param generation integer
---@param sources PrsInboxSources?
---@param viewer string?
---@param err PrsError?
local function on_request(request, generation, sources, viewer, err)
	if not is_open() or model.generation ~= generation then
		return
	end
	if err then
		model.sources[request] = { status = "error", err = err }
	else
		model.sources[request] = { status = "ok" }
		for name, prs in pairs(sources or {}) do
			model.raw[name] = prs
		end
		model.viewer = viewer or model.viewer
	end
	model.sections = inbox.classify(model.raw, model.viewer)
	if not is_loading() and model.sources.mine.status == "ok" and model.sources.others.status == "ok" then
		inbox.remember(model.sections)
	end
	render()
	restore_row()
end

---Starts the requests again: every section shows its loading line until its data is back.
function M.refresh()
	if not is_open() then
		return
	end
	local pr, id = M.pr_at_cursor()
	model.restore = pr and { url = pr.url, section = id } or model.restore
	model.generation = model.generation + 1
	local generation = model.generation
	model.raw, model.previews = {}, {}
	for _, view in pairs(model.views) do
		view.preview_key = nil
	end
	model.sections = inbox.classify({}, "")
	for _, request in ipairs(inbox.requests()) do
		model.sources[request] = { status = "loading" }
	end
	render()
	inbox.fetch(function(request, sources, viewer, err)
		on_request(request, generation, sources, viewer, err)
	end)
end

---Runs `fn` as if from the host window: window commands, jumps and splits then act on the
---host and never on a float. Focus goes back to the section it came from, unless the host
---no longer shows the dashboard.
---@param view PrsDashboardView
---@param fn fun()
local function in_host(view, fn)
	local origin = vim.api.nvim_get_current_win()
	local _, origin_id = view_of_win(origin)
	if not vim.api.nvim_win_is_valid(view.host_win) then
		return
	end
	view.hosting = true
	vim.api.nvim_set_current_win(view.host_win)
	local ok, err = pcall(fn)
	view.hosting = false
	if not ok then
		vim.notify(tostring(err), vim.log.levels.ERROR)
	end
	sync()
	local now = vim.api.nvim_get_current_win()
	local now_view = model and model.views[now]
	if now_view and now_view.tab == vim.api.nvim_win_get_tabpage(now) then
		if not (now_view == view and origin_id and focus_section(view, origin_id)) then
			focus_section(now_view)
		end
	end
end

---The window command of smart-splits when installed, else the native one.
---@param direction PrsDirection
local function window_move(direction)
	local names = { h = "left", j = "down", k = "up", l = "right" }
	local ok, splits = pcall(require, "smart-splits")
	local go = ok and type(splits) == "table" and splits["move_cursor_" .. names[direction]]
	if go then
		return go()
	end
	vim.cmd.wincmd(direction)
end

---Between sections; past the edge of the dashboard, on to the window beside it.
---@param direction PrsDirection
function M.move(direction)
	local view, id = view_of_win(vim.api.nvim_get_current_win())
	if not view or not id then
		return
	end
	local target = layout.neighbor(view.rects, id, direction)
	if target and section_win(view, target) then
		vim.api.nvim_set_current_win(view.wins[target])
		return
	end
	local origin = vim.api.nvim_get_current_win()
	view.hosting = true
	vim.api.nvim_set_current_win(view.host_win)
	local ok = pcall(window_move, direction)
	view.hosting = false
	if not ok or vim.api.nvim_get_current_win() == view.host_win then
		if vim.api.nvim_win_is_valid(origin) then
			vim.api.nvim_set_current_win(origin)
		end
	end
end

---@param view PrsDashboardView
---@return integer? win a PR buffer already open in the dashboard's tab
local function view_window(view)
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(view.tab)) do
		if
			win ~= view.host_win
			and vim.api.nvim_win_get_config(win).relative == ""
			and require("prs.view").session(vim.api.nvim_win_get_buf(win))
		then
			return win
		end
	end
end

---@param login string?
---@return boolean
local function is_me(login)
	return login ~= nil and model ~= nil and login:lower() == (model.viewer or ""):lower()
end

---Reviewers who already reviewed, to ask again.
---@param pr PrsInboxPr
---@return PrsInboxReview[]
local function rerequestable(pr)
	if not is_me(pr.author) then
		return {}
	end
	local reviewers = {}
	for _, review in ipairs(pr.reviewers) do
		if review.login and not is_me(review.login) and review.state ~= "PENDING" then
			table.insert(reviewers, review)
		end
	end
	return reviewers
end

---@param pr PrsInboxPr
---@param login string
local function rerequest(pr, login)
	pr_api.request_review(pr.repo, pr.number, login, function(ok, err)
		if err or not ok then
			notify.error(err or { category = "Re-request", message = "failed" })
			return
		end
		notify.notify("Review", string.format("re-requested from @%s on %s", login, pr_key(pr)), vim.log.levels.INFO)
	end)
end

---@class PrsDashboardAction
---@field icon string
---@field label string
---@field color string
---@field desc (fun(pr: PrsInboxPr): string?)|string?
---@field enabled (fun(pr: PrsInboxPr): boolean)?
---@field run fun(pr: PrsInboxPr, view: PrsDashboardView)

---By id: the keys of `config.DASHBOARD_ACTIONS`.
---@type table<string, PrsDashboardAction>
M.ACTIONS = {
	view = {
		icon = style.ICONS.pr,
		label = "Open in PR buffer",
		color = style.MENU.navigate,
		desc = "beside the dashboard",
		run = function(pr, view)
			local win = view_window(view)
			require("prs.view").open(pr.repo, pr.number, { win = win or view.host_win, split = win == nil })
		end,
	},
	browser = {
		icon = style.ICONS.browser,
		label = "Open in browser",
		color = style.MENU.browser,
		run = function(pr)
			vim.ui.open(pr.url)
		end,
	},
	url = {
		icon = style.ICONS.copy,
		label = "Copy URL",
		color = style.MENU.copy,
		run = function(pr)
			vim.fn.setreg("+", pr.url)
			notify.notify("Copied", pr.url, vim.log.levels.INFO)
		end,
	},
	checkout = {
		icon = style.ICONS.branch,
		label = "Checkout branch",
		color = style.MENU.navigate,
		desc = function(pr)
			return pr.head
		end,
		run = function(pr)
			---@diagnostic disable-next-line: missing-fields
			files.checkout({ repo = pr.repo, number = pr.number, head = pr.head })
		end,
	},
	rerequest = {
		icon = style.ICONS.rerequest,
		label = "Re-request review",
		color = style.MENU.create,
		enabled = function(pr)
			return #rerequestable(pr) > 0
		end,
		run = function(pr)
			local reviewers = rerequestable(pr)
			if #reviewers == 0 then
				notify.notify("Review", "nobody to re-request on this PR", vim.log.levels.INFO)
			elseif #reviewers == 1 then
				rerequest(pr, reviewers[1].login)
			else
				local choices = vim.tbl_map(function(review)
					return { value = review.login, label = "@" .. review.login, desc = style.review(review.state).text }
				end, reviewers)
				honcho.choose("Re-request review", choices, {}, function(chosen)
					if chosen[1] then
						rerequest(pr, chosen[1])
					end
				end)
			end
		end,
	},
}

---@param pr PrsInboxPr
---@param view PrsDashboardView the rendering the PR is in
---@return HonchoItem[]
function M.items(pr, view)
	local items = {}
	for _, id in ipairs(config.DASHBOARD_ACTIONS) do
		local action = M.ACTIONS[id]
		if not action.enabled or action.enabled(pr) then
			table.insert(items, {
				icon = action.icon,
				label = action.label,
				color = action.color,
				desc = type(action.desc) == "function" and action.desc(pr) or action.desc --[[@as string?]],
				action = function()
					action.run(pr, view)
				end,
			})
		end
	end
	return items
end

---The <CR> menu of the PR under the cursor. The menu hands focus back to the section.
function M.menu()
	local pr = M.pr_at_cursor()
	if not pr then
		return
	end
	honcho.menu(pr_key(pr), M.items(pr, current_view()), { border_color = config.options.menu.border_color })
end

---For the `dashboard.keys` mappings and the `<Plug>(prs-dashboard-{action})` ones.
---@param id string one of `config.DASHBOARD_ACTIONS`
function M.run(id)
	local action = M.ACTIONS[id]
	if not action then
		notify.notify("Unknown Action", string.format('no dashboard action "%s"', id), vim.log.levels.ERROR)
		return
	end
	local pr = M.pr_at_cursor()
	if not pr then
		notify.notify("No PR", "no PR under the cursor", vim.log.levels.INFO)
		return
	end
	action.run(pr, current_view() --[[@as PrsDashboardView]])
end

local HELP = {
	" PR dashboard",
	"",
	" <CR>            actions menu of the PR",
	" K               preview the PR in full",
	" go              open the PR in the browser",
	" <C-h/j/k/l>     move between sections",
	" R               refresh",
	" q               close the dashboard",
	" ?               this help",
	"",
	" Actions have no key by default: bind them with",
	" `dashboard.keys` or <Plug>(prs-dashboard-{action}).",
}

---A centered float over the dashboard; closing it gives the window and the cursor back.
function M.help()
	local origin = vim.api.nvim_get_current_win()
	local width = 0
	for _, line in ipairs(HELP) do
		width = math.max(width, vim.fn.strdisplaywidth(line))
	end
	local buf = scratch(true)
	set_lines(buf, HELP)
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(0, math.floor((vim.o.lines - #HELP - 2) / 2)),
		col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
		width = width + 1,
		height = #HELP,
		style = "minimal",
		border = "rounded",
		title = " Help ",
		zindex = 60,
	})
	local function close()
		pcall(vim.api.nvim_win_close, win, true)
		if vim.api.nvim_win_is_valid(origin) then
			vim.api.nvim_set_current_win(origin)
		end
	end
	for _, lhs in ipairs({ "q", "<Esc>" }) do
		vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true, desc = "Close the help" })
	end
end

---@param count integer
---@return string
local function count_prefix(count)
	return count > 0 and tostring(count) or ""
end

---@param buf integer
function set_section_keymaps(buf)
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
	end
	map("<CR>", M.menu, "PR actions")
	map("K", function()
		local pr = M.pr_at_cursor()
		if pr then
			hover.show(pr.repo, pr.number)
		end
	end, "Show the PR in full")
	map("go", function()
		M.run("browser")
	end, "Open the PR in the browser")
	map("R", M.refresh, "Refresh the dashboard")
	map("q", M.close, "Close the dashboard")
	map("?", M.help, "Dashboard help")
	for _, direction in ipairs({ "h", "j", "k", "l" }) do
		map("<C-" .. direction .. ">", function()
			M.move(direction)
		end, "Move to the section on the " .. direction .. " side")
	end
	for action, lhs in pairs(config.options.dashboard.keys) do
		map(lhs, function()
			M.run(action)
		end, M.ACTIONS[action].label)
	end

	local function from_host(lhs, fn, desc)
		vim.keymap.set("n", lhs, function()
			local view = current_view()
			if view then
				in_host(view, fn(vim.v.count))
			end
		end, { buffer = buf, desc = desc })
	end
	for key in WINCMD_KEYS:gmatch(".") do
		local function window_command(count)
			return function()
				vim.cmd.wincmd({ args = { key }, count = count > 0 and count or nil })
			end
		end
		from_host("<C-w>" .. key, window_command, "Window command of the dashboard window")
		if key:match("%l") then
			from_host("<C-w><C-" .. key .. ">", window_command, "Window command of the dashboard window")
		end
	end
	for lhs, key in pairs({ ["<C-o>"] = "\15", ["<C-i>"] = "\9" }) do
		from_host(lhs, function(count)
			return function()
				vim.cmd("normal! " .. count_prefix(count) .. key)
			end
		end, "Jump of the dashboard window")
	end
end

---@param view PrsDashboardView
local function destroy_view(view)
	view.closing = true
	view.preview_wait = view.preview_wait + 1
	if model.views[view.host_win] == view then
		model.views[view.host_win] = nil
	end
	for _, id in ipairs(vim.tbl_keys(view.wins)) do
		remove_section(view, id)
	end
	for _, id in ipairs(vim.tbl_keys(view.labels)) do
		remove_label(view, id)
	end
	remove_preview(view)
	if vim.api.nvim_buf_is_valid(view.preview_buf) then
		pcall(vim.api.nvim_buf_delete, view.preview_buf, { force = true })
	end
	model.memory = { cursors = view.cursors, last_section = view.last_section }
end

---@param win integer a window that shows the dashboard buffer
---@return PrsDashboardView
local function create_view(win)
	local view = {
		host_win = win,
		host_buf = model.buf,
		tab = vim.api.nvim_win_get_tabpage(win),
		wins = {},
		bufs = {},
		shown = {},
		placed = {},
		labels = {},
		rects = {},
		cursors = vim.deepcopy(model.memory.cursors),
		last_section = model.memory.last_section,
		preview_buf = scratch(),
		preview_wait = 0,
		hosting = false,
		closing = false,
	}
	ui.highlight_markdown(view.preview_buf)
	model.views[win] = view
	window_options(win, {
		number = false,
		relativenumber = false,
		signcolumn = "no",
		foldcolumn = "0",
		cursorline = false,
		list = false,
		statuscolumn = "",
		fillchars = "eob: ",
		winhighlight = "",
	})
	render_view(view, true)
	return view
end

---A float that came to show another buffer (`:e`, a picker, a plugin) gets its section back, and the
---host window shows what was opened.
---@param view PrsDashboardView
---@param id string
---@param win integer
local function reclaim(view, id, win)
	local own = view.bufs[id]
	if not (own and vim.api.nvim_buf_is_valid(own)) then
		return
	end
	local foreign = vim.api.nvim_win_get_buf(win)
	local cursor = vim.api.nvim_win_get_cursor(win)
	local was_current = vim.api.nvim_get_current_win() == win
	vim.api.nvim_win_set_buf(win, own)
	if view.cursors[id] then
		pcall(vim.api.nvim_win_set_cursor, win, view.cursors[id])
	end
	if vim.api.nvim_win_is_valid(view.host_win) then
		vim.api.nvim_win_set_buf(view.host_win, foreign)
		pcall(vim.api.nvim_win_set_cursor, view.host_win, cursor)
		if was_current then
			vim.api.nvim_set_current_win(view.host_win)
		end
	end
end

---Makes the floats match the windows: a rendering for each window that shows the buffer, none for
---a window that shows something else, and no section buffer in a normal window.
function sync()
	if not is_open() then
		return
	end
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if is_normal(win) and vim.b[vim.api.nvim_win_get_buf(win)].prs_dashboard_section then
			vim.api.nvim_win_set_buf(win, model.buf)
		end
	end
	for _, view in pairs(model.views) do
		for id, win in pairs(view.wins) do
			if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) ~= view.bufs[id] then
				reclaim(view, id, win)
			end
		end
	end
	for _, host in ipairs(vim.tbl_keys(model.views)) do
		local view = model.views[host]
		if
			not vim.api.nvim_win_is_valid(host)
			or vim.api.nvim_win_get_buf(host) ~= model.buf
			or vim.api.nvim_win_get_tabpage(host) ~= view.tab
		then
			destroy_view(view)
		end
	end
	local current, tab = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_tabpage()
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
		if is_normal(win) and vim.api.nvim_win_get_buf(win) == model.buf and not model.views[win] then
			local view = create_view(win)
			if win == current then
				focus_section(view)
			end
		end
	end
	for _, view in pairs(model.views) do
		if view.tab == tab then
			render_view(view)
		end
	end
end

local sync_waits = false

local function schedule_sync()
	if sync_waits then
		return
	end
	sync_waits = true
	vim.schedule(function()
		sync_waits = false
		sync()
	end)
end

---@param delete boolean? also delete the buffer
local function destroy_model(delete)
	local dying = model
	if not dying then
		return
	end
	for _, host in ipairs(vim.tbl_keys(dying.views)) do
		destroy_view(dying.views[host])
	end
	pcall(vim.api.nvim_del_augroup_by_name, GROUP)
	---@diagnostic disable-next-line: cast-local-type
	model = nil
	if delete and vim.api.nvim_buf_is_valid(dying.buf) then
		pcall(vim.api.nvim_buf_delete, dying.buf, { force = true })
	elseif not delete then
		vim.schedule(function()
			if vim.api.nvim_buf_is_valid(dying.buf) then
				pcall(vim.api.nvim_buf_delete, dying.buf, { force = true })
			end
		end)
	end
end

---Closes the host window when the user closed one of its floats (`:q`, `<C-w>c`).
---@param view PrsDashboardView
local function close_host(view)
	if not model or model.views[view.host_win] ~= view then
		return
	end
	local normal = vim.tbl_filter(is_normal, vim.api.nvim_tabpage_list_wins(view.tab))
	if #normal > 1 then
		pcall(vim.api.nvim_win_close, view.host_win, true)
	else
		M.close()
	end
end

---Shows the previous buffer in the window again, like closing any buffer view does, and deletes the
---dashboard buffer when no window shows it any more.
---@param view PrsDashboardView
local function leave(view)
	local host = view.host_win
	local was_current = view_of_win(vim.api.nvim_get_current_win()) == view
	local insert = model.origin.win == host and model.origin.mode:match("^[it]")
	local buf = model.buf
	if vim.api.nvim_win_is_valid(host) then
		local alt = vim.api.nvim_win_call(host, function()
			return vim.fn.bufnr("#")
		end)
		local normal = vim.tbl_filter(is_normal, vim.api.nvim_tabpage_list_wins(view.tab))
		if alt > 0 and alt ~= buf and vim.api.nvim_buf_is_valid(alt) and vim.bo[alt].buflisted then
			vim.api.nvim_win_set_buf(host, alt)
		elseif #normal > 1 then
			pcall(vim.api.nvim_win_close, host, true)
		else
			vim.api.nvim_win_set_buf(host, vim.api.nvim_create_buf(true, false))
		end
	end
	sync()
	if #vim.fn.win_findbuf(buf) == 0 then
		destroy_model(true)
	end
	if was_current and vim.api.nvim_win_is_valid(host) then
		vim.api.nvim_set_current_win(host)
		if insert then
			vim.cmd.startinsert()
		end
	end
end

---Closes the dashboard of the current window, back to the buffer it replaced, the cursor and the mode.
---Without a dashboard in the tab, closes them all.
function M.close()
	if not is_open() then
		return
	end
	local view = current_view()
	if view then
		return leave(view)
	end
	local hosts = vim.tbl_keys(model.views)
	table.sort(hosts)
	for _, host in ipairs(hosts) do
		if model and model.views[host] then
			leave(model.views[host])
		end
	end
end

---Keeps the previous window of a section float on the host, so a split made from the float splits the host.
---@param view PrsDashboardView
local function point_previous_at_host(view, win)
	if not vim.api.nvim_win_is_valid(view.host_win) then
		return
	end
	if vim.fn.win_getid(vim.fn.winnr("#")) ~= view.host_win then
		vim.cmd("noautocmd call win_gotoid(" .. view.host_win .. ")")
		vim.cmd("noautocmd call win_gotoid(" .. win .. ")")
	end
end

---The window the cursor left last: a float has no number for `winnr("#")`.
---@type integer?
local left

local function on_win_enter()
	if not model then
		return
	end
	local win = vim.api.nvim_get_current_win()
	local host_view = model.views[win]
	if host_view and not host_view.hosting and vim.api.nvim_win_get_buf(win) == model.buf then
		if focus_section(host_view) then
			return
		end
	end
	local view, id = view_of_win(win)
	if view and id then
		view.last_section = id
		point_previous_at_host(view, win)
		schedule_preview(view)
	else
		local previous_view, previous_id = view_of_win(left or 0)
		if previous_view and previous_id and left ~= win and vim.api.nvim_win_is_valid(previous_view.host_win) then
			vim.cmd("noautocmd call win_gotoid(" .. previous_view.host_win .. ")")
			vim.cmd("noautocmd call win_gotoid(" .. win .. ")")
		end
	end
	highlight_borders()
end

local function set_autocmds()
	local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
	vim.api.nvim_create_autocmd(
		{ "WinResized", "VimResized", "WinScrolled", "TabEnter", "BufWinEnter" },
		{ group = group, callback = schedule_sync }
	)
	vim.api.nvim_create_autocmd("WinNew", {
		group = group,
		callback = function()
			local win = vim.api.nvim_get_current_win()
			if model and is_normal(win) and vim.b[vim.api.nvim_win_get_buf(win)].prs_dashboard_section then
				vim.api.nvim_win_set_buf(win, model.buf)
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local win = tonumber(args.match)
			if not model or not win then
				return
			end
			if model.views[win] then
				return schedule_sync()
			end
			local view, id = view_of_win(win)
			if view and id and not view.closing then
				local buf = view.bufs[id]
				view.wins[id], view.bufs[id], view.shown[id], view.placed[id] = nil, nil, nil, nil
				vim.schedule(function()
					if buf and not vim.api.nvim_buf_is_loaded(buf) then
						destroy_model(true)
					else
						close_host(view)
					end
				end)
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinLeave", {
		group = group,
		callback = function()
			left = vim.api.nvim_get_current_win()
		end,
	})
	vim.api.nvim_create_autocmd("WinEnter", { group = group, callback = on_win_enter })
	vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
		group = group,
		buffer = model.buf,
		callback = function()
			destroy_model(false)
		end,
	})
end

---@return PrsDashboardState
local function create_model()
	local buf = vim.api.nvim_create_buf(true, false)
	vim.bo[buf].bufhidden = "hide"
	read_only(buf)
	pcall(vim.api.nvim_buf_set_name, buf, M.NAME)
	model = {
		buf = buf,
		origin = { win = vim.api.nvim_get_current_win(), mode = vim.api.nvim_get_mode().mode },
		views = {},
		memory = { cursors = {} },
		version = 0,
		sources = {},
		raw = {},
		viewer = "",
		sections = inbox.classify({}, ""),
		generation = 0,
		previews = {},
	}
	for _, request in ipairs(inbox.requests()) do
		model.sources[request] = { status = "loading" }
	end
	vim.keymap.set("n", "q", M.close, { buffer = buf, nowait = true, desc = "Close the dashboard" })
	vim.keymap.set("n", "R", M.refresh, { buffer = buf, nowait = true, desc = "Refresh the dashboard" })
	vim.keymap.set("n", "?", M.help, { buffer = buf, nowait = true, desc = "Dashboard help" })
	set_autocmds()
	return model
end

---Shows the dashboard buffer in the current window, or goes to the window of the tab that already
---shows it, and refreshes.
function M.open()
	local fresh = not is_open()
	if fresh then
		create_model()
	end
	local tab = vim.api.nvim_get_current_tabpage()
	local host
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
		if is_normal(win) and vim.api.nvim_win_get_buf(win) == model.buf then
			host = win
			break
		end
	end
	if not host then
		model.origin = { win = vim.api.nvim_get_current_win(), mode = vim.api.nvim_get_mode().mode }
		vim.cmd.stopinsert()
		host = is_normal(model.origin.win) and model.origin.win
			or vim.tbl_filter(is_normal, vim.api.nvim_tabpage_list_wins(tab))[1]
		vim.api.nvim_win_set_buf(host, model.buf)
	end
	sync()
	local view = model.views[host]
	if view then
		vim.api.nvim_set_current_win(host)
		focus_section(view)
	end
	M.refresh()
end

---@return PrsDashboardState?
function M._state()
	return model
end

---@return PrsDashboardView?
function M._view()
	return current_view() or (model and select(2, next(model.views))) or nil
end

---@return PrsDashboardView[]
function M._views()
	return model and vim.tbl_values(model.views) or {}
end

function M._sync()
	sync()
end

function M._reset()
	destroy_model(true)
	inbox._reset()
end

return M
