local airtable = require("prs.airtable")
local config = require("prs.config")
local discussion = require("prs.discussion")
local emoji = require("prs.emoji")
local files = require("prs.files")
local honcho = require("honcho")
local hover = require("prs.hover")
local inbox = require("prs.inbox")
local adapter = require("prs.dashboard_adapter")
local layout = require("prs.dashboard_rows")
local fit_rules = require("legolar.fit")
local legolar = require("legolar")
local legolar_host = require("legolar.host")
local linked = require("prs.linked")
local links = require("prs.links")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local queue = require("prs.queue")
local ratelimit = require("prs.ratelimit")
local seen = require("prs.seen")
local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

M.FILETYPE = "prs_dashboard"
M.NAME = "prs://dashboard"
---Under the pickers and hover floats of other plugins, which sit at 50.
M.ZINDEX = 20
---Wait before the preview follows the cursor, so scrolling through rows fetches nothing.
M.PREVIEW_DELAY_MS = 150
---Time between two looks at the age of the data.
M.TICK_MS = 30000
---A refresh asked while the last one still loads is dropped, until the last one is this old.
M.REFRESH_DEBOUNCE_MS = 60000

local NS = vim.api.nvim_create_namespace("prs_dashboard")
local PREVIEW_NS = vim.api.nvim_create_namespace("prs_dashboard_preview")
local GROUP = "prs_dashboard"

local THREADS_WIDTH = 4
---Cells the title keeps before the markers after it give way, the least useful first.
local TITLE_MIN = 12
local AGE_WIDTH = 4
local HINT = "R refresh · ? help "
local AGE_STEP = "newer than a week"

---The title of the built-in columns; a column of your own is titled with its name.
---@type table<string, string>
local COLUMN_TITLES = { mine = "My PRs", others = "Others' PRs" }
---@type table<PrsInboxGroup, string>
local GROUP_TITLES = { act = "To do", wait = "Waiting", rest = "The rest" }

---@class PrsDashboardSource
---@field status 'loading'|'ok'|'error'
---@field err PrsError?

---What the buffer is, whichever windows show it. The windows are legolar's: `host.views` has one view
---for each window that shows the buffer.
---@class PrsDashboardState
---@field buf integer the host buffer
---@field host LegolarHost
---@field version integer bumped by every change of the data
---@field sources table<string, PrsDashboardSource>
---@field raw PrsInboxSources
---@field viewer string
---@field sections table<string, PrsInboxPr[]>
---@field generation integer
---@field previews table<string, PrsPullRequest>
---@field preview_buf integer the buffer of the preview pane
---@field preview_key string? the PR the preview shows
---@field preview_wait integer
---@field plans table<string, { version: integer, plan: table }> the rows of each section, for a version of the data
---@field restore { url: string, section: string }? the row to go back to after a refresh
---@field preview_force boolean? `true`: the preview shows at any size, `false`: it is hidden (`P`); nil: it follows the room
---@field folds { sections: table<string, boolean>, repos: table<string, boolean>, columns: table<string, boolean> } what is folded: a section id, a section id and a repo, or a column name; never saved
---@field badges table<string, integer> comments waiting on me, by PR url
---@field links { version: integer, index: PrsLinkIndex }? the links of the PRs held, for the `version` of the data
---@field discussions table<string, { updated_at: string, discussion: PrsDiscussion }> what `K` fetched, by PR, until the PR changes or `R`
---@field pending table<string, boolean> the requests of the last refresh not answered yet
---@field silent boolean? the last refresh keeps what is shown
---@field seen_fresh boolean nothing was ever seen: the first complete load marks every PR seen
---@field updated_at integer? Unix time the last refresh finished
---@field refreshed_at integer? `vim.uv.now()` of the last refresh started
---@field timer uv.uv_timer_t? runs while a window shows the dashboard

---Nil while there is no dashboard buffer: every entry point checks `is_open()` first.
---@type PrsDashboardState?
local model


---Defined with the rows of a section, below.
local section_plan

---@return boolean
local function is_open()
	return model ~= nil and model.buf ~= nil and vim.api.nvim_buf_is_valid(model.buf)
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

local UNICODE_ICONS = {
	ci = { success = style.CHECKS.success.icon, failure = style.CHECKS.failure.icon, pending = style.CHECKS.pending.icon },
	review = { approved = "✔", changes = "✘", required = "○" },
	state = { open = "●", draft = "◌", merged = "◆", closed = "✖" },
	new = "●",
	badge = "↩",
	warn = "⚠",
	blocked = "⊘",
	airtable = "▦",
	linked = "⇄",
}
local ASCII_ICONS = {
	ci = { success = "+", failure = "x", pending = "~" },
	review = { approved = "+", changes = "x", required = "?" },
	state = { open = "o", draft = "-", merged = "M", closed = "x" },
	new = "*",
	badge = "!",
	warn = "!",
	blocked = "#",
	airtable = "@",
	linked = "&",
}
local REVIEW_HL = { approved = "DiagnosticOk", changes = "DiagnosticError", required = "DiagnosticWarn" }

---The icon of a row: the one of `dashboard.icons`, else the default (ASCII with `dashboard.ascii`).
---@param group 'ci'|'review'|'state'|'new'|'badge'|'warn'|'blocked'|'airtable'|'linked'
---@param key string? the state, for `ci`, `review` and `state`
---@return string
local function icon(group, key)
	local options = config.options.dashboard
	local base = options.ascii and ASCII_ICONS or UNICODE_ICONS
	local custom = options.icons[group]
	if key then
		local own = type(custom) == "table" and custom[key]
		return type(own) == "string" and own or base[group][key]
	end
	return type(custom) == "string" and custom or base[group]
end

---@param group 'ci'|'review'|'state'
---@return integer display cells of the widest icon of the group
local function icon_width(group)
	local width = 1
	for key in pairs(UNICODE_ICONS[group]) do
		width = math.max(width, vim.fn.strdisplaywidth(icon(group, key)))
	end
	return width
end

---The review decision of a PR as an icon key: the decision, else `required` when a review is awaited.
---@param pr PrsInboxPr
---@return 'approved'|'changes'|'required'|nil
local function review_key(pr)
	local decision = inbox.decision(pr)
	if decision == "APPROVED" then
		return "approved"
	elseif decision == "CHANGES_REQUESTED" then
		return "changes"
	elseif pr.review_decision == "REVIEW_REQUIRED" then
		return "required"
	end
end

M.icon = icon
M.icon_width = icon_width
M.review_key = review_key
M.REVIEW_HL = REVIEW_HL

---@class PrsDashboardRowOptions
---@field prefix string? the stack glyphs before the title
---@field context boolean? a dimmed row
---@field home string? a context row: the title of the section that holds the PR
---@field new boolean? the PR changed since it was last seen
---@field author string? shown after the title
---@field badge integer? comments waiting on me
---@field position integer? place in the stack
---@field total integer? size of the stack
---@field blocked boolean? a child: its parent is still open
---@field warn boolean? approved while its parent is not
---@field airtable boolean? the description links an Airtable record; nil: no column (no airtable.nvim)
---@field linked boolean? a PR is linked with this one; nil: no column (no row of the section has one)
---@field slots table<string, integer>? the columns of the section (`section_slots`); nil: the default ones

---The cells of the right block, from left to right.
local SLOT_ORDER =
	{ "new", "position", "blocked", "warn", "ci", "review", "badge", "threads", "airtable", "linked", "age" }
---The stack columns, the first one to go when the title is too short.
local STACK_DROP_ORDER = { "blocked", "warn", "position" }

---@class PrsDashboardCell
---@field [1] string text, empty when the row has none
---@field [2] string? highlight
---@field right boolean? aligned to the right of its column

---@param pr PrsInboxPr
---@param opts PrsDashboardRowOptions
---@param now integer?
---@return table<string, PrsDashboardCell>
local function row_cells(pr, opts, now)
	local ci = pr.ci and style.CHECKS[pr.ci]
	local review = review_key(pr)
	local stack = not opts.context
	return {
		new = { opts.new and icon("new") or "", "PrsDashboardNew" },
		position = {
			stack and opts.total and string.format("%d/%d", opts.position, opts.total) or "",
			"Comment",
			right = true,
		},
		blocked = { stack and opts.blocked and icon("blocked") or "", "PrsDashboardBlocked" },
		warn = { stack and opts.warn and icon("warn") or "", "PrsDashboardWarn" },
		ci = { ci and icon("ci", pr.ci) or "", ci and ci.hl },
		review = { review and icon("review", review) or "", review and REVIEW_HL[review] },
		badge = { (opts.badge or 0) > 0 and (icon("badge") .. opts.badge) or "", "DiagnosticInfo", right = true },
		threads = {
			pr.open_threads > 0 and (style.THREAD_COUNT_ICON .. pr.open_threads) or "",
			"DiagnosticWarn",
			right = true,
		},
		airtable = { opts.airtable and icon("airtable") or "", "PrsDashboardAirtable" },
		linked = { opts.linked and icon("linked") or "", "PrsDashboardLinked" },
		age = { inbox.age(pr.created_at, now), "Comment", right = true },
	}
end

---The columns of a row shown alone: all of them but the stack ones, whatever the row has.
---@param opts PrsDashboardRowOptions
---@return table<string, integer>
local function default_slots(opts)
	local slots = {
		new = vim.fn.strdisplaywidth(icon("new")),
		ci = icon_width("ci"),
		review = icon_width("review"),
		badge = vim.fn.strdisplaywidth(icon("badge")) + 2,
		threads = THREADS_WIDTH,
		age = AGE_WIDTH,
	}
	if opts.airtable ~= nil then
		slots.airtable = vim.fn.strdisplaywidth(icon("airtable"))
	end
	if opts.linked ~= nil then
		slots.linked = vim.fn.strdisplaywidth(icon("linked"))
	end
	return slots
end

---The columns of the right block of a section, from its rows: a column exists when a row of the
---section has something in it, as wide as its widest value. The stack columns go, least useful
---first, when the title would get under `TITLE_MIN` cells.
---@param items { pr: PrsInboxPr, opts: PrsDashboardRowOptions }[] the rows shown
---@param width integer display cells of the pane
---@param now integer? Unix time, for tests
---@return table<string, integer> slots width of each column in use
function M.section_slots(items, width, now)
	local slots = {}
	for _, item in ipairs(items) do
		for name, cell in pairs(row_cells(item.pr, item.opts, now)) do
			local cell_width = vim.fn.strdisplaywidth(cell[1])
			if cell_width > (slots[name] or 0) then
				slots[name] = cell_width
			end
		end
	end
	local function right_width()
		local total = 0
		for _, cell_width in pairs(slots) do
			total = total + cell_width + 1
		end
		return total
	end
	for _, name in ipairs(STACK_DROP_ORDER) do
		if width - right_width() - 1 >= TITLE_MIN then
			break
		end
		slots[name] = nil
	end
	return slots
end

---The title (the repo is in the header above its PRs, the number in the preview) and the author
---of a PR of someone else, then the right block: its place in a stack, `⊘`, `⚠`, the dot of a
---change, the CI state, the review decision, the comments waiting on me, the open threads and
---the age, which stay whole when the title is cut. With `opts.slots` (`section_slots`) the right
---block only has the columns of the section; without, every column but the stack ones, and the
---stack markers follow the title.
---@param pr PrsInboxPr
---@param width integer display cells
---@param now integer? Unix time, for tests
---@param opts PrsDashboardRowOptions?
---@return PrsDashboardRow
function M.format_row(pr, width, now, opts)
	opts = opts or {}
	local prefix = opts.prefix or ""
	local cells = row_cells(pr, opts, now)
	local slots = opts.slots or default_slots(opts)

	local right, right_spans = "", {}
	for _, name in ipairs(SLOT_ORDER) do
		local cell, cell_width = cells[name], slots[name]
		if cell_width then
			local text = cell.right and pad_left(cell[1], cell_width) or pad_right(cell[1], cell_width)
			right = right .. " "
			if cell[2] and cell[1] ~= "" then
				local start = #right + (cell.right and (#text - #cell[1]) or 0)
				table.insert(right_spans, { start, start + #cell[1], cell[2] })
			end
			right = right .. text
		end
	end

	local suffix = {}
	if opts.context then
		if opts.home then
			table.insert(suffix, { "in " .. opts.home, "Comment", 0 })
		end
	else
		if opts.author then
			table.insert(suffix, { "@" .. opts.author, "Comment", 2 })
		end
		if not opts.slots then
			if opts.total then
				table.insert(suffix, { string.format("%d/%d", opts.position, opts.total), "Comment", 4 })
			end
			if opts.blocked then
				table.insert(suffix, { icon("blocked"), "PrsDashboardBlocked", 1 })
			end
			if opts.warn then
				table.insert(suffix, { icon("warn"), "PrsDashboardWarn", 3 })
			end
		end
	end

	local room = math.max(1, width - vim.fn.strdisplaywidth(right) - 1)
	local suffix_text, title_room
	while true do
		suffix_text = table.concat(vim.tbl_map(function(part)
			return part[1]
		end, suffix), " ")
		title_room = suffix_text == "" and room or (room - vim.fn.strdisplaywidth(suffix_text) - 1)
		if title_room >= TITLE_MIN or #suffix == 0 then
			break
		end
		local lowest = 1
		for i, part in ipairs(suffix) do
			if part[3] < suffix[lowest][3] then
				lowest = i
			end
		end
		table.remove(suffix, lowest)
	end
	local left = pad_right(fit(prefix .. emoji.replace(pr.title), title_room), title_room)
	local suffix_start = #left + 1
	if suffix_text ~= "" then
		left = left .. " " .. suffix_text
	end
	local text = left .. " " .. right

	if opts.context then
		return { text = text, spans = { { 0, #text, "Comment" } } }
	end
	local spans = {}
	if prefix ~= "" then
		table.insert(spans, { 0, math.min(#prefix, #left), "PrsDashboardRule" })
	end
	if opts.blocked then
		table.insert(spans, { math.min(#prefix, #left), suffix_start - 1, "PrsDashboardBlocked" })
	end
	local at = suffix_start
	for _, part in ipairs(suffix) do
		table.insert(spans, { at, at + #part[1], part[2] })
		at = at + #part[1] + 1
	end
	for _, span in ipairs(right_spans) do
		table.insert(spans, { span[1] + #left + 1, span[2] + #left + 1, span[3] })
	end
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

---@param win integer
---@return boolean
local function is_normal(win)
	return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == ""
end

---@param id string
---@return boolean
local function is_section(id)
	for _, section in ipairs(inbox.sections()) do
		if section.id == id then
			return true
		end
	end
	return false
end

---The rendering a window belongs to, as its host window or as one of its floats.
---@param win integer
---@return LegolarView? view
---@return string? id the section, when the window is one
local function view_of_win(win)
	if not model then
		return nil
	end
	local host, view, id = legolar_host.find(win)
	if host ~= model.host then
		return nil
	end
	return view, (id and is_section(id)) and id or nil
end

---The rendering and the column of a strip of a folded column.
---@param win integer
---@return LegolarView? view
---@return string? name the column
local function strip_of_win(win)
	if not model then
		return nil
	end
	local host, view, id = legolar_host.find(win)
	local name = id and id:match("^column:(.+)$")
	if host == model.host and name then
		return view, name
	end
end

---The rendering of the current window, else the first one of the current tab.
---@return LegolarView?
local function current_view()
	if not model then
		return nil
	end
	local host, view = legolar_host.find(vim.api.nvim_get_current_win())
	if host == model.host and view then
		return view
	end
	local tab = vim.api.nvim_get_current_tabpage()
	local wins = vim.tbl_keys(model.host.views)
	table.sort(wins)
	for _, win in ipairs(wins) do
		if model.host.views[win].tab == tab then
			return model.host.views[win]
		end
	end
end

---The window of a section, or of the strip of a column (`column:<name>`), or of the preview.
---@param view LegolarView
---@param id string
---@return integer? win
local function section_win(view, id)
	local slot = view.panes[id]
	return slot and vim.api.nvim_win_is_valid(slot.win) and slot.win or nil
end

---What the lines of a section stand for: its PRs, none for a message.
---@param id string
---@return PrsInboxPr[]
local function shown_of(id)
	if section_status(id) ~= "ok" then
		return {}
	end
	return (select(1, section_plan(id)))
end

---@param view LegolarView
---@param id string
---@param with_context boolean? a context row counts too: a direct action may act on it
---@return PrsInboxPr? nil on a context row unless `with_context`, and on a folded repo
local function pr_in_section(view, id, with_context)
	local win = section_win(view, id)
	local pr = win and shown_of(id)[vim.api.nvim_win_get_cursor(win)[1]]
	if not pr or pr.fold or (pr.context and not with_context) then
		return nil
	end
	return pr
end

---The row under the cursor for a direct action, a context row included.
---@return PrsInboxPr?
---@return string? section id
local function target_at_cursor()
	local view, id = view_of_win(vim.api.nvim_get_current_win())
	if not view or not id then
		return nil
	end
	return pr_in_section(view, id, true), id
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
	local title = vim.api.nvim_get_hl(0, { name = "Title", link = false })
	vim.api.nvim_set_hl(0, "PrsDashboardRepo", { fg = title.fg, bold = true, default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardWarn", { link = "DiagnosticWarn", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardNew", { link = "DiagnosticInfo", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardAirtable", { link = "Special", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardLinked", { link = "Identifier", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardBorder", { link = "Title", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardFolded", { link = "PrsDashboardBorder", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardBorderActive", { link = "FloatBorder", default = true })
	vim.api.nvim_set_hl(0, "PrsDashboardColumn", { fg = title.fg, bold = true, default = true })
	local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	local blocked = { link = "Comment", default = true }
	if normal.fg and comment.fg then
		local function mix(shift)
			local from, to = bit.band(bit.rshift(normal.fg, shift), 0xff), bit.band(bit.rshift(comment.fg, shift), 0xff)
			return math.floor(from + (to - from) * 0.5 + 0.5)
		end
		blocked = { fg = string.format("#%02x%02x%02x", mix(16), mix(8), mix(0)), default = true }
	end
	vim.api.nvim_set_hl(0, "PrsDashboardBlocked", blocked)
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
	if line.gutter then
		local chunks = virt_line(vim.tbl_extend("force", line, { gutter = false }), width - vim.fn.strdisplaywidth(line.gutter))
		table.insert(chunks, 1, { line.gutter, "PrsDashboardRule" })
		return chunks
	end
	if line.kind == "repo" then
		local name = (line.repo:match("[^/]+$") or line.repo) .. (line.count and string.format(" (%d)", line.count) or "")
		return { { name .. " ", "PrsDashboardRepo" }, { RULE, "PrsDashboardRule" } }
	elseif line.kind == "age" then
		return { { pad_left(AGE_STEP, width), "PrsDashboardGroup" } }
	elseif line.kind == "blank" then
		return { { "", "Normal" } }
	elseif line.kind == "description" then
		return { { " " .. fit(line.text, math.max(1, width - 1)), "PrsDashboardGroup" } }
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

---What legolar draws of a section: its lines, the highlights of each row, the virtual lines above them, and
---where the `+N more` marker goes (`shown`, and `cut` rows left out).
---@param content PrsDashboardContent
---@param width integer
---@return { lines: string[], spans: table[], above: table<integer, table[]>, shown: integer, cut: integer }
local function to_render(content, width)
	local spans, above = {}, {}
	for i, row in ipairs(content.rows) do
		for _, span in ipairs(row.spans) do
			spans[#spans + 1] = { row = i - 1, col = span[1], end_col = span[2], hl = span[3] }
		end
		local lines = content.above[i]
		if lines and #lines > 0 then
			above[i] = vim.tbl_map(function(line)
				return virt_line(line, width)
			end, lines)
		end
	end
	return { lines = content.lines, spans = spans, above = above, shown = content.fitting, cut = content.hidden }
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

---@param login string?
---@return boolean
local function is_me(login)
	return login ~= nil and model ~= nil and login:lower() == (model.viewer or ""):lower()
end

---Every PR the dashboard holds, where the parents of a stack are looked for.
---@return PrsInboxPr[]
local function known_prs()
	local all = {}
	for _, prs in pairs(model.sections) do
		vim.list_extend(all, prs)
	end
	return all
end

---The whole stack of a PR among the PRs the dashboard holds, bottom first; the PR alone when
---it is in no stack.
---@param pr PrsInboxPr
---@return PrsInboxPr[]
function M.stack_of(pr)
	local entries = layout.stack(known_prs(), known_prs())
	for i, entry in ipairs(entries) do
		if pr_key(entry.pr) == pr_key(pr) and entry.total then
			local first = i - entry.position + 1
			return vim.tbl_map(function(e)
				return e.pr
			end, vim.list_slice(entries, first, first + entry.total - 1))
		end
	end
	return { pr }
end

---The PRs the dashboard holds, for the PR buffers that look for the ones linked with theirs.
---@return PrsInboxPr[] none while the dashboard is not open
function M.known()
	return is_open() and known_prs() or {}
end

---@return PrsLinkIndex
local function link_index()
	if not model.links or model.links.version ~= model.version then
		model.links = { version = model.version, index = links.index(known_prs()) }
	end
	return model.links.index
end

---@param pr PrsInboxPr
---@return PrsLink[]
local function links_of(pr)
	return links.of(link_index(), pr)
end

---@param id string
---@param repo string
---@return string
local function repo_fold_key(id, repo)
	return id .. "\0" .. repo
end

---The PRs of a section a repo after the other, stacks in tree order, with the virtual lines above each.
---A folded repo is one placeholder entry in place of its rows.
---@param id string
---@param now integer? Unix time, for tests
---@return PrsInboxPr[] ordered a parent the section does not hold has `context` set, a placeholder `fold`
---@return PrsLineAbove[][] above
---@return PrsStackEntry[] entries
local function build_plan(id, now)
	local entries = layout.stack(section_prs(id), known_prs())
	local counts = {}
	for _, entry in ipairs(entries) do
		counts[entry.repo] = (counts[entry.repo] or 0) + (entry.context and 0 or 1)
	end
	local shown, folded = {}, {}
	for _, entry in ipairs(entries) do
		if model.folds.repos[repo_fold_key(id, entry.repo)] then
			if not folded[entry.repo] then
				folded[entry.repo] = true
				local pr = { repo = entry.repo, number = 0, url = "", title = "", created_at = "", updated_at = "", fold = true, context = true, count = counts[entry.repo] }
				table.insert(shown, { repo = entry.repo, pr = pr, prefix = "", depth = 0, context = true, folded = true })
			end
		else
			table.insert(shown, entry)
		end
	end
	entries = shown
	local ordered = vim.tbl_map(function(entry)
		return (entry.context and not entry.folded) and vim.tbl_extend("force", entry.pr, { context = true }) or entry.pr
	end, entries)
	local above = layout.plan(vim.tbl_map(function(entry)
		return {
			repo = entry.repo,
			old = inbox.is_week_old(entry.pr.created_at, now),
			depth = entry.depth,
			context = entry.context,
			folded = entry.folded,
		}
	end, entries))
	for i, lines in ipairs(above) do
		local prefix = entries[i].folded and "" or entries[i].prefix or ""
		local gutter = prefix ~= "" and (vim.fn.strcharpart(prefix, 0, vim.fn.strchars(prefix) - 3) .. "│") or nil
		for _, line in ipairs(lines) do
			line.count = line.kind == "repo" and counts[line.repo] or nil
			line.gutter = gutter
		end
	end
	local description = section_def(id).description
	if description and #ordered > 0 then
		table.insert(above[1], 1, { kind = "description", text = (description:gsub("%s+", " ")) })
	end
	return ordered, above, entries
end

---Kept for a version of the data: a section is read for its height, its rows and the row under the cursor.
---@param id string
---@param now integer? Unix time, for tests (not kept)
---@return PrsInboxPr[] ordered
---@return PrsLineAbove[][] above
---@return PrsStackEntry[] entries
function section_plan(id, now)
	if now then
		return build_plan(id, now)
	end
	local kept = model.plans[id]
	if not kept or kept.version ~= model.version then
		local ordered, above, entries = build_plan(id)
		kept = { version = model.version, plan = { ordered, above, entries } }
		model.plans[id] = kept
	end
	return kept.plan[1], kept.plan[2], kept.plan[3]
end

---@param pr PrsInboxPr
---@return integer comments waiting on me
local function badge_of(pr)
	if not pr.discussion or model.viewer == "" then
		return 0
	end
	if model.badges[pr.url] == nil then
		model.badges[pr.url] = discussion.waiting_count(pr.discussion, model.viewer)
	end
	return model.badges[pr.url]
end

---The first section, in the order of the dashboard, that holds a PR as a row of its own.
---@param url string
---@return PrsInboxSection?
local function home_of(url)
	for _, section in ipairs(inbox.sections()) do
		if section_status(section.id) == "ok" then
			for _, pr in ipairs(section_prs(section.id)) do
				if pr.url == url then
					return section
				end
			end
		end
	end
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
	local ordered, above, entries = section_plan(id)
	local track = config.options.dashboard.seen
	local has_airtable = airtable.api() ~= nil
	local lines, rows = {}, {}
	local marked, any_linked = {}, false
	for i, pr in ipairs(ordered) do
		if not (entries[i].folded or entries[i].context) then
			marked[i] = vim.iter(links_of(pr)):any(links.is_sure)
			any_linked = any_linked or marked[i]
		end
	end
	local items, shown = {}, {}
	for i, pr in ipairs(ordered) do
		local entry = entries[i]
		if not entry.folded then
			local item = {
				pr = pr,
				opts = {
					prefix = entry.prefix,
					context = entry.context,
					home = entry.context and (home_of(pr.url) or {}).title or nil,
					new = track and not entry.context and seen.is_unseen(pr),
					author = (not is_me(pr.author)) and pr.author or nil,
					badge = entry.context and 0 or badge_of(pr),
					position = entry.position,
					total = entry.total,
					blocked = entry.parent ~= nil,
					warn = entry.parent ~= nil
						and inbox.decision(pr) == "APPROVED"
						and inbox.decision(entry.parent) ~= "APPROVED",
					airtable = has_airtable and #airtable.links(pr.body) > 0 or nil,
					linked = any_linked and (marked[i] or false) or nil,
				},
			}
			items[#items + 1] = item
			shown[i] = item
		end
	end
	local slots = M.section_slots(items, inner)
	for i, pr in ipairs(ordered) do
		if entries[i].folded then
			local text = fit(string.format("▸ %s (%d)", pr.repo:match("[^/]+$") or pr.repo, pr.count), inner)
			rows[i] = { text = text, spans = { { 0, #text, "PrsDashboardRepo" } } }
		else
			shown[i].opts.slots = slots
			rows[i] = M.format_row(pr, inner, nil, shown[i].opts)
		end
		lines[i] = rows[i].text
	end
	above = fit_rules.strip(above, height, { whole = true })
	local hidden, fitting = fit_rules.overflow(above, height, "line")
	return { lines = lines, rows = rows, shown = ordered, above = above, hidden = hidden, fitting = fitting }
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

local update_preview
local set_strip_keymaps
local set_section_keymaps

---The preview follows the cursor, after `PREVIEW_DELAY_MS`: scrolling through rows fetches nothing.
local function schedule_preview()
	model.preview_wait = model.preview_wait + 1
	local wait, current = model.preview_wait, model
	vim.defer_fn(function()
		if model == current and model.preview_wait == wait then
			update_preview()
		end
	end, M.PREVIEW_DELAY_MS)
end

---@param lines string[]
---@param extmarks { line: integer, col: integer, opts: table }[]?
local function set_preview(lines, extmarks)
	set_lines(model.preview_buf, lines)
	vim.api.nvim_buf_clear_namespace(model.preview_buf, PREVIEW_NS, 0, -1)
	require("prs.render").apply_extmarks(model.preview_buf, PREVIEW_NS, extmarks or {})
end

---Draws the data again in the windows that show it, from the current version.
local draw

---Remembers that the PR was looked at, so its dot goes away.
---@param pr PrsInboxPr
local function mark_seen(pr)
	if model and config.options.dashboard.seen and seen.mark(pr) then
		model.version = model.version + 1
		vim.schedule(function()
			if model then
				draw()
			end
		end)
	end
end

---Follows the PR under the cursor, of the current section or else the last one visited.
function update_preview()
	local view = current_view()
	if not (view and section_win(view, "preview")) then
		return
	end
	local current_id = select(2, view_of_win(vim.api.nvim_get_current_win()))
	local id = (current_id and section_win(view, current_id)) and current_id or view.last
	local pr = id and is_section(id) and pr_in_section(view, id)
	if not pr then
		model.preview_key = nil
		set_preview({ "" })
		return
	end
	local key = pr_key(pr)
	if model.preview_key == key then
		return
	end
	mark_seen(pr)
	model.preview_key = key
	local cached = model.previews[key]
	if cached then
		set_preview(hover.preview_layout(cached))
		return
	end
	set_preview({ "Loading " .. key .. "…" })
	local generation, current = model.generation, model
	queue.extra(function(cb)
		pr_api.fetch(pr.repo, pr.number, cb)
	end, function(full, err)
		if model ~= current or model.generation ~= generation or model.preview_key ~= key then
			return
		end
		if err then
			model.preview_key = nil
			set_preview({ key .. ": " .. err.message })
			return
		end
		model.previews[key] = full
		set_preview(hover.preview_layout(full))
	end, function()
		return model ~= nil and model == current and model.generation == generation and model.preview_key == key
	end)
end

---@param seconds integer
---@return string `just now`, `2m ago`, `3h ago`
function M.ago_text(seconds)
	if seconds < 60 then
		return "just now"
	elseif seconds < 3600 then
		return string.format("%dm ago", math.floor(seconds / 60))
	end
	return string.format("%dh ago", math.floor(seconds / 3600))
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
	local chunks = { { status .. " · ", "Title" } }
	if model.updated_at then
		table.insert(chunks, { "updated " .. M.ago_text(os.time() - model.updated_at) .. " · ", "Comment" })
	end
	if ratelimit.active() then
		table.insert(chunks, { ratelimit.text() .. " · ", "Comment" })
	end
	table.insert(chunks, { HINT, "Comment" })
	set_lines(model.buf, { left })
	vim.api.nvim_buf_clear_namespace(model.buf, NS, 0, -1)
	vim.api.nvim_buf_set_extmark(model.buf, NS, 0, 0, {
		end_col = #left,
		hl_group = "Title",
		virt_text = chunks,
		virt_text_pos = "right_align",
	})
end

---Moves focus into a section of the rendering: the last one visited, else the first.
---What a section shows on one line when its column has no room to hold it open.
---@param id string
---@return string text
---@return string? note the dot of the PRs that changed and the comments waiting on me, when there are some
local function collapsed_line(id)
	local text = " ▸ " .. vim.trim(section_title(id))
	if section_status(id) ~= "ok" then
		return text, nil
	end
	local track = config.options.dashboard.seen
	local new, badges = 0, 0
	for _, pr in ipairs(section_prs(id)) do
		new = new + ((track and seen.is_unseen(pr)) and 1 or 0)
		badges = badges + badge_of(pr)
	end
	local parts = {}
	if new > 0 then
		table.insert(parts, icon("new") .. new)
	end
	if badges > 0 then
		table.insert(parts, icon("badge") .. badges)
	end
	return text, #parts > 0 and ("  " .. table.concat(parts, " ")) or nil
end

---@class PrsColumnStats
---@field count integer PRs of the column, each once
---@field new integer changed since last seen
---@field badge integer comments waiting on me
---@field failing integer CI failing
---@field approved integer

---@param name string
---@param sections PrsInboxSection[]
---@return PrsColumnStats
local function column_stats(name, sections)
	local stats, counted = { count = 0, new = 0, badge = 0, failing = 0, approved = 0 }, {}
	local track = config.options.dashboard.seen
	for _, section in ipairs(sections) do
		if section.column == name and section_status(section.id) == "ok" then
			for _, pr in ipairs(section_prs(section.id)) do
				if not counted[pr.url] then
					counted[pr.url] = true
					stats.count = stats.count + 1
					stats.new = stats.new + ((track and seen.is_unseen(pr)) and 1 or 0)
					stats.badge = stats.badge + badge_of(pr)
					stats.failing = stats.failing + (pr.ci == "failure" and 1 or 0)
					stats.approved = stats.approved + (review_key(pr) == "approved" and 1 or 0)
				end
			end
		end
	end
	return stats
end

---What a folded column shows, a line each: the fold marker and the name whole, the number of PRs,
---then the cues that are not zero.
---@param name string
---@param stats PrsColumnStats
---@param width integer
---@param height integer
---@return { text: string, hl: string }[]
function M.strip_lines(name, stats, width, height)
	local lines = {}
	local function add(text, hl)
		table.insert(lines, { text = " " .. fit(text, math.max(1, width - 2)), hl = hl })
	end
	local marker = config.options.dashboard.ascii and ">" or "▸"
	add(marker .. " " .. (COLUMN_TITLES[name] or name), "PrsDashboardGroup")
	add(tostring(stats.count), "PrsDashboardColumn")
	if stats.new > 0 then
		add(icon("new") .. stats.new, "PrsDashboardNew")
	end
	if stats.badge > 0 then
		add(icon("badge") .. stats.badge, "DiagnosticInfo")
	end
	if stats.failing > 0 then
		add(icon("ci", "failure") .. stats.failing, style.CHECKS.failure.hl)
	end
	if stats.approved > 0 then
		add(icon("review", "approved") .. stats.approved, REVIEW_HL.approved)
	end
	while #lines > height do
		table.remove(lines)
	end
	return lines
end

---Cells a strip needs to show its lines whole, with a cell of border on each side.
---@param name string
---@param stats PrsColumnStats
---@return integer
function M.strip_width(name, stats)
	local widest = 0
	for _, line in ipairs(M.strip_lines(name, stats, 1000, 1000)) do
		widest = math.max(widest, vim.fn.strdisplaywidth(line.text))
	end
	return widest + 1
end

---The columns of the sections, in order: `mine`, `others`, then the others by first appearance.
---@param sections PrsInboxSection[]
---@return string[]
local function column_order(sections)
	local present, order = {}, {}
	for _, section in ipairs(sections) do
		present[section.column] = true
	end
	for _, name in ipairs({ "mine", "others" }) do
		if present[name] then
			table.insert(order, name)
			present[name] = nil
		end
	end
	for _, section in ipairs(sections) do
		if present[section.column] then
			table.insert(order, section.column)
			present[section.column] = nil
		end
	end
	return order
end

---The cues of a folded column's strip, a line each.
---@param column { id: string }
---@return table[] lines as chunks, with one cell of room after the text
local function strip_cues(column)
	local name = column.id:match("^column:(.+)$")
	local lines = M.strip_lines(name, column_stats(name, inbox.sections()), 1000, 1000)
	return vim.tbl_map(function(line)
		return { { line.text, line.hl }, { " " } }
	end, lines)
end

---What legolar draws of a section, for the size its window has.
---@param ctx { id: string, width: integer, height: integer }
local function render_section(ctx)
	if not model then
		return { lines = { "" } }
	end
	return to_render(section_content(ctx.id, ctx.width, ctx.height), ctx.width)
end

---@param count integer rows cut off
---@return string
local function cut_text(count)
	return string.format(" +%d more", count)
end

---The properties of every section as legolar draws them, from the data: its title, the rows it
---wants, the line it shows when its column has no room, and the titles of its column and group.
---@return table<string, table>
local function section_props()
	local props, last_group, counted = {}, {}, {}
	for _, section in ipairs(inbox.sections()) do
		local id = section.id
		counted[section.column] = counted[section.column] or 0
		local status = section_status(id)
		if status == "ok" and #section_prs(id) == 0 then
			props[id] = {
				title = vim.trim(section_title(id)),
				height = 1,
				empty = string.format(" %s (0)", section.title),
				column_title = false,
				group_title = false,
				collapsed_text = false,
				collapsed_note = false,
				line = false,
			}
		else
			local rows = 1
			if status == "ok" then
				rows = fit_rules.screen_rows(select(2, section_plan(id)))
			end
			local text, note = collapsed_line(id)
			local column_title = counted[section.column] == 0 and (COLUMN_TITLES[section.column] or section.column)
			counted[section.column] = counted[section.column] + 1
			local group_title
			if last_group[section.column] ~= section.group then
				group_title = (not section.query) and GROUP_TITLES[section.group] or nil
				last_group[section.column] = section.group
			end
			props[id] = {
				title = vim.trim(section_title(id)),
				height = rows,
				empty = false,
				column_title = column_title and (" " .. column_title) or false,
				group_title = group_title and (" " .. group_title) or false,
				collapsed_text = text,
				collapsed_note = note and note:sub(2) or false,
				line = model.folds.sections[id] == true,
			}
		end
	end
	return props
end

---@param buf integer a buffer legolar made
---@param kind 'pane'|'strip'|'label'
local function on_buffer(buf, _, _, kind)
	vim.bo[buf].filetype = M.FILETYPE
	if kind == "strip" then
		set_strip_keymaps(buf)
	elseif kind == "pane" then
		set_section_keymaps(buf)
		vim.api.nvim_create_autocmd("CursorMoved", {
			group = GROUP,
			buffer = buf,
			callback = function()
				if model then
					schedule_preview()
				end
			end,
		})
	end
end

---The tree of the dashboard: a column of the data is a column of panes, a section is a pane.
---@return table
local function build_tree()
	local sections = inbox.sections()
	local props, columns, by_name = section_props(), {}, {}
	for _, name in ipairs(column_order(sections)) do
		by_name[name] = {
			name = name,
			panes = {},
			strip_width = M.strip_width(name, column_stats(name, sections)),
			strip_lines = strip_cues,
		}
		table.insert(columns, by_name[name])
	end
	for _, section in ipairs(sections) do
		table.insert(
			by_name[section.column].panes,
			vim.tbl_extend("force", {
				id = section.id,
				render = render_section,
				cut_text = cut_text,
				wo = { cursorline = true },
			}, props[section.id])
		)
	end
	return adapter.tree(columns, model.preview_buf)
end

---Gives the panes the data of this version, and the folds of the columns.
local function apply()
	local host = model.host
	for id, props in pairs(section_props()) do
		host:update(id, props)
	end
	for _, name in ipairs(column_order(inbox.sections())) do
		local id, folded = "column:" .. name, model.folds.columns[name] == true
		if (host.folds[id] or false) ~= folded then
			host:fold(id, folded)
		end
	end
	host:update("preview", adapter.preview_props(model.preview_force))
end

function draw()
	if not model or not model.host then
		return
	end
	apply()
	model.host:redraw()
	update_preview()
end

---Draws the data again in every rendering.
local function render()
	if not is_open() then
		return
	end
	model.version = model.version + 1
	render_header()
	draw()
end

---Back on the row of the PR the cursor was on before a refresh.
local function restore_row()
	local target = model and model.restore
	if not target or is_loading() then
		return
	end
	model.restore = nil
	for _, view in pairs(model.host.views) do
		local win = section_win(view, target.section)
		for row, pr in ipairs(shown_of(target.section)) do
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
	model.pending[request] = nil
	if err then
		if not model.silent then
			model.sources[request] = { status = "error", err = err }
		end
	else
		model.sources[request] = { status = "ok" }
		for name, prs in pairs(sources or {}) do
			model.raw[name] = prs
		end
		model.viewer = viewer or model.viewer
	end
	model.sections = inbox.classify(model.raw, model.viewer)
	model.badges = {}
	if not is_loading() and model.sources.mine.status == "ok" and model.sources.others.status == "ok" then
		inbox.remember(model.sections)
		if config.options.dashboard.seen then
			seen.sync(known_prs(), model.seen_fresh)
			model.seen_fresh = false
		end
	end
	if next(model.pending) == nil then
		model.updated_at = os.time()
	end
	render()
	restore_row()
end

---Starts the requests again: every section shows its loading line until its data is back. A
---silent refresh keeps what is shown until the new data is in, and keeps it when a request fails.
---@param opts { silent: boolean? }?
function M.refresh(opts)
	if not is_open() then
		return
	end
	---A forced try while rate limited must not wipe what is shown if it fails.
	local silent = (type(opts) == "table" and opts.silent == true) or ratelimit.active()
	local now = vim.uv.now()
	---A visible refresh is not dropped behind a silent one (the cursor coming back from a split): it shows nothing.
	local loading = next(model.pending) ~= nil and (silent or not model.silent)
	if loading and model.refreshed_at and now - model.refreshed_at < M.REFRESH_DEBOUNCE_MS then
		return
	end
	if model.cancel then
		model.cancel()
		model.cancel = nil
	end
	model.refreshed_at = now
	model.generation = model.generation + 1
	local generation = model.generation
	model.silent = silent
	model.pending = {}
	for _, request in ipairs(inbox.requests()) do
		model.pending[request] = true
	end
	if not silent then
		local pr, id = M.pr_at_cursor()
		model.restore = pr and { url = pr.url, section = id } or model.restore
		model.raw, model.previews, model.discussions = {}, {}, {}
		model.preview_key = nil
		model.sections = inbox.classify({}, "")
		for _, request in ipairs(inbox.requests()) do
			model.sources[request] = { status = "loading" }
		end
		render()
	end
	model.cancel = inbox.fetch(function(request, sources, viewer, err)
		on_request(request, generation, sources, viewer, err)
	end)
end

---Automatic refreshes (timer, focus) wait while rate limited; `R` does not.
---@return boolean
local function can_auto_refresh()
	return model ~= nil and next(model.pending) == nil and not ratelimit.paused()
end

---Between sections and the strips of folded columns; past the edge of the dashboard, on to the
---window beside it. A strip stays folded: only `=` opens it.
---@param direction 'h'|'j'|'k'|'l'
function M.move(direction)
	require("legolar.nav").move(direction)
end

---@param view LegolarView
---@return integer? win a PR buffer already open in the dashboard's tab
local function view_window(view)
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(view.tab)) do
		if
			win ~= view.win
			and vim.api.nvim_win_get_config(win).relative == ""
			and require("prs.view").session(vim.api.nvim_win_get_buf(win))
		then
			return win
		end
	end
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

---@param pr PrsInboxPr
---@return 'hidden'|'disabled'|'ok'
local function approve_state(pr)
	local review
	for _, r in ipairs(pr.reviews or {}) do
		if r.login and is_me(r.login) then
			review = r
		end
	end
	return pr_api.approve_state({
		viewer = model and model.viewer,
		author = pr.author,
		state = "OPEN",
		is_draft = pr.is_draft,
		head_oid = pr.head_oid,
		review = review,
	})
end

---@param text string
---@param width integer display cells
---@return string[]
local function wrap_text(text, width)
	local lines, line = {}, ""
	for word in text:gmatch("%S+") do
		if line ~= "" and vim.fn.strdisplaywidth(line .. " " .. word) > width then
			table.insert(lines, line)
			line = ""
		end
		line = line == "" and word or (line .. " " .. word)
	end
	table.insert(lines, line)
	return lines
end

---A centered info float: q and <Esc> close it and give the window, the cursor and the mode back.
---@param title string
---@param lines HonchoFloatLine[]
---@param width integer? text width
---@return HonchoFloat
local function open_float(title, lines, width)
	return honcho.float(title, lines, { width = width, border_color = config.options.menu.border_color })
end

---@type { key: string, title: string }[]
local DISCUSSION_LISTS = {
	{ key = "others_open", title = "By others, not resolved" },
	{ key = "threads", title = "Review threads" },
	{ key = "comments", title = "Plain comments" },
	{ key = "resolved", title = "Resolved threads" },
	{ key = "replies", title = "Replies to my comments" },
	{ key = "answered", title = "Mine, answered or resolved" },
}

---@param entry PrsDiscussionEntry
---@param width integer
---@return string
local function entry_line(entry, width)
	local first = (entry.body:match("[^\r\n]+") or ""):gsub("^%s+", "")
	local tail = entry.note or entry.path
	local text = string.format("  @%s  %s", entry.author, first)
	if tail then
		local room = math.max(0, width - vim.fn.strdisplaywidth(tail) - 3)
		return pad_right(fit(text, room), room) .. "  " .. tail
	end
	return fit(text, width)
end

---@param float HonchoFloat
---@param discussion PrsDiscussion
---@param width integer
---@return PrsDiscussionEntry[] entries by line, a hole for a title
local function fill_discussion(float, discussion, width)
	local lines, entries = {}, {}
	for _, list in ipairs(DISCUSSION_LISTS) do
		table.insert(lines, { { string.format("%s (%d)", list.title, #discussion[list.key]), "PrsDashboardColumn" } })
		for _, entry in ipairs(discussion[list.key]) do
			table.insert(lines, entry_line(entry, width))
			entries[#lines] = entry
		end
	end
	float.set_lines(lines)
	return entries
end

---What the copy actions put in the register, one PR a line.
---@param prs PrsInboxPr[]
---@param format 'url'|'markdown'|'title_url'?  default: `dashboard.copy_format`
---@return string
function M.copy_text(prs, format)
	format = format or config.options.dashboard.copy_format
	local lines = vim.tbl_map(function(pr)
		if format == "markdown" then
			return string.format("[%s](%s)", pr.title, pr.url)
		elseif format == "title_url" then
			return string.format("%s -- %s", pr.title, pr.url)
		end
		return pr.url
	end, prs)
	return table.concat(lines, "\n")
end

M.TITLE_CELLS = 40

---The title of a PR cut to `TITLE_CELLS` display cells, the `…` counted inside.
---@param title string
---@return string
local function short_title(title)
	return fit(vim.trim(emoji.replace(title)), M.TITLE_CELLS)
end

---Title then URL for each PR, a blank line between two PRs.
---@param prs PrsInboxPr[]
---@return string
function M.titled_text(prs)
	local blocks = vim.tbl_map(function(pr)
		return short_title(pr.title) .. "\n" .. pr.url
	end, prs)
	return table.concat(blocks, "\n\n")
end

---@param prs PrsInboxPr[]
---@param text string?  default: `copy_text(prs)`
local function copy(prs, text)
	if #prs == 0 then
		return
	end
	text = text or M.copy_text(prs)
	vim.fn.setreg("+", text)
	vim.fn.setreg('"', text)
	notify.notify("Copied", #prs == 1 and text or string.format("%d PRs", #prs), vim.log.levels.INFO)
end

---Asks for the shape of the list, then copies it. Esc copies nothing.
---@param prs PrsInboxPr[]
local function copy_list(prs)
	if #prs == 0 then
		return
	end
	local choices = {
		{ value = "links", label = "Links", desc = "one URL a line" },
		{ value = "titles", label = "Titles and links", desc = "title, URL, blank line" },
	}
	local opts = {
		border_color = config.options.menu.border_color,
		preview = function(row)
			local text = row.choice.value == "titles" and M.titled_text(prs) or M.copy_text(prs, "url")
			return vim.split(text, "\n", { plain = true })
		end,
	}
	honcho.choose("Copy " .. #prs .. " PRs", choices, opts, function(chosen)
		if chosen[1] == "titles" then
			copy(prs, M.titled_text(prs))
		elseif chosen[1] == "links" then
			copy(prs)
		end
	end)
end

---Leaves the section as it is and draws it again from the folds.
---@param id string
---@param repo string? the repo to keep the cursor on
local function redraw_fold(id, repo)
	model.version = model.version + 1
	render()
	local view = current_view()
	local win = view and section_win(view, id)
	if not win then
		return
	end
	for row, pr in ipairs(shown_of(id)) do
		if repo == nil or pr.repo == repo then
			vim.api.nvim_win_set_cursor(win, { row, 0 })
			break
		end
	end
end

---Toggles `line` for the section: one line (`▸ Title (n)`) while it does not hold the focus, and
---open in full when it does, as `folded = true` in the config. It shows once the focus leaves.
---@param id string section id
local function fold_section(id)
	model.folds.sections[id] = not model.folds.sections[id] or nil
	redraw_fold(id)
end

---The column of a section, or of the strip `column:<name>`.
---@param id string
---@param sections PrsInboxSection[]
---@return string?
local function column_name(id, sections)
	local name = id:match("^column:(.+)$")
	for _, section in ipairs(sections) do
		if section.id == id then
			name = section.column
		end
	end
	return name
end

---0 folded (a strip), 1 open, 2 isolated: open while every other column is folded.
---@param name string
---@param sections PrsInboxSection[]
---@return 0|1|2
local function column_level(name, sections)
	local folds = model.folds.columns
	if folds[name] then
		return 0
	end
	local others = 0
	for _, other in ipairs(column_order(sections)) do
		if other ~= name then
			others = others + 1
			if not folds[other] then
				return 1
			end
		end
	end
	return others > 0 and 2 or 1
end

---The section the cursor is in, to give it the focus back: legolar focuses a column that unfolds.
---@return string?
local function focused_section()
	local _, id = view_of_win(vim.api.nvim_get_current_win())
	return id and not id:match("^column:") and id or nil
end

---@param folded table<string, boolean> the folded columns, from now on
---@param keep string? the section that keeps the focus
local function set_column_folds(folded, keep)
	local folds = model.folds.columns
	for name in pairs(folds) do
		folds[name] = nil
	end
	for name in pairs(folded) do
		folds[name] = true
	end
	model.version = model.version + 1
	render()
	if keep and section_win(current_view() --[[@as LegolarView]], keep) then
		model.host:focus(keep)
	end
end

---Isolates a column: every other one folds, the cursor stays in its section.
---@param name string
---@param sections PrsInboxSection[]
local function isolate_column(name, sections)
	local folded = {}
	for _, other in ipairs(column_order(sections)) do
		folded[other] = other ~= name or nil
	end
	set_column_folds(folded, focused_section())
end

---One level up: a folded column opens (it takes the focus on its first section, legolar does it when
---the fold is applied), an open one is isolated. An isolated one stays.
---@param id string a section of the column, or `column:<name>` for its strip
local function raise_column(id)
	local sections = inbox.sections()
	local name = column_name(id, sections)
	if not name then
		return
	end
	local level = column_level(name, sections)
	if level == 2 then
		notify.notify("Isolated Column", "the column is already isolated", vim.log.levels.INFO)
	elseif level == 1 then
		isolate_column(name, sections)
	else
		model.folds.columns[name] = nil
		model.version = model.version + 1
		render()
	end
end

---One level down: an isolated column opens the others again, an open one folds to a strip (side by
---side) or to one line a section (stacked), the last open column does not. A folded one stays.
---@param id string a section of the column, or `column:<name>` for its strip
local function fold_column(id)
	local sections = inbox.sections()
	local name = column_name(id, sections)
	if not name then
		return
	end
	local level = column_level(name, sections)
	if level == 2 then
		set_column_folds({}, focused_section())
	elseif level == 1 then
		local open = 0
		for _, other in ipairs(column_order(sections)) do
			open = open + (model.folds.columns[other] and 0 or 1)
		end
		if open <= 1 then
			notify.notify("Last Column", "the last open column does not fold", vim.log.levels.INFO)
			return
		end
		model.folds.columns[name] = true
		model.version = model.version + 1
		render()
	end
end

---The repo group under the cursor.
---@param view LegolarView
---@param id string section id
local function fold_repo(view, id)
	local win = section_win(view, id)
	local row = win and shown_of(id)[vim.api.nvim_win_get_cursor(win)[1]]
	if row then
		local key = repo_fold_key(id, row.repo)
		model.folds.repos[key] = not model.folds.repos[key] or nil
		redraw_fold(id, row.repo)
	end
end

---Puts the cursor on the row of a PR the dashboard holds, opening what hides it: the folded column,
---repo group, and the section an accordion (or `folded = true`) keeps on one line. The first section that
---holds it, in the order of the dashboard, wins.
---@param view LegolarView
---@param target PrsInboxPr
---@return boolean found false when no section shows the PR (or has room for it)
local function reveal(view, target)
	local home = home_of(target.url)
	if not home then
		return false
	end
	local id, column = home.id, home.column
	local folds, repo_key = model.folds, repo_fold_key(id, target.repo)
	if folds.repos[repo_key] or folds.columns[column] then
		folds.repos[repo_key], folds.columns[column] = nil, nil
		model.version = model.version + 1
		draw()
	end
	model.host:focus(id)
	local win = section_win(view, id)
	if not win then
		return false
	end
	for row, pr in ipairs(shown_of(id)) do
		if pr.url == target.url and not pr.context then
			vim.api.nvim_set_current_win(win)
			vim.api.nvim_win_set_cursor(win, { row, 0 })
			return true
		end
	end
	return false
end

---The row of a linked PR when the dashboard shows it, else its PR buffer in a split to the right.
---@param view LegolarView
---@param link PrsLink
local function go_to(view, link)
	if link.pr and reveal(view, link.pr) then
		return
	end
	require("prs.view").open(link.repo, link.number, { win = view.win, split = true })
end

---Shows or hides the preview of this dashboard, whatever the size of the window.
---@param view LegolarView
local function toggle_preview(view)
	local shown = section_win(view, "preview") ~= nil
	model.preview_force = not shown
	render()
end

---@class PrsDashboardAction
---@field icon string
---@field label string
---@field color string
---@field desc (fun(pr: PrsInboxPr): string?)|string?
---@field enabled (fun(pr: PrsInboxPr): boolean)?
---@field disabled (fun(pr: PrsInboxPr): string?)? the reason the row is shown but can't run
---@field section boolean? acts on the section under the cursor, with or without a PR on the row
---@field global boolean? acts on the dashboard: no PR or section needed under the cursor
---@field run fun(pr: PrsInboxPr?, view: LegolarView, section: string?)

---By id: the keys of `config.DASHBOARD_ACTIONS`.
---@type table<string, PrsDashboardAction>
M.ACTIONS = {
	split = {
		icon = style.ICONS.columns,
		label = "Open in a split to the right",
		color = "accent",
		desc = "of the dashboard",
		run = function(pr, view)
			mark_seen(pr)
			require("prs.view").open(pr.repo, pr.number, { win = view.win, split = true })
		end,
	},
	peek = {
		icon = style.ICONS.pr,
		label = "Preview",
		color = "accent",
		desc = "in a float",
		run = function(pr)
			mark_seen(pr)
			require("prs.peek").open(pr.repo, pr.number, pr.title)
		end,
	},
	browser = {
		icon = style.ICONS.browser,
		label = "Open in browser",
		color = "info",
		run = function(pr)
			mark_seen(pr)
			vim.ui.open(pr.url)
		end,
	},
	url = {
		icon = style.ICONS.copy,
		label = "Copy URL",
		color = "warning",
		desc = function()
			return config.options.dashboard.copy_format
		end,
		run = function(pr)
			copy({ pr })
		end,
	},
	copy_stack = {
		icon = style.ICONS.list,
		label = "Copy the stack",
		color = "warning",
		enabled = function(pr)
			return #M.stack_of(pr) > 1
		end,
		desc = function(pr)
			return string.format("%d PRs, bottom first", #M.stack_of(pr))
		end,
		run = function(pr)
			copy_list(M.stack_of(pr))
		end,
	},
	copy_section = {
		icon = style.ICONS.list,
		label = "Copy the section as a list",
		color = "warning",
		section = true,
		run = function(_, _, id)
			local prs = {}
			for _, entry in ipairs(layout.stack(section_prs(id), known_prs())) do
				if not entry.context then
					table.insert(prs, entry.pr)
				end
			end
			copy_list(prs)
		end,
	},
	checkout = {
		icon = style.ICONS.branch,
		label = "Checkout branch",
		color = "info",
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
		color = "success",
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
	approve = {
		icon = style.ICONS.approve,
		label = "Approve",
		color = "success",
		enabled = function(pr)
			return approve_state(pr) ~= "hidden"
		end,
		disabled = function(pr)
			return approve_state(pr) == "disabled" and pr_api.APPROVED_REASON or nil
		end,
		run = function(pr)
			if approve_state(pr) ~= "ok" then
				notify.notify("Approve", pr_api.APPROVED_REASON, vim.log.levels.INFO)
				return
			end
			require("prs.actions").approve({ repo = pr.repo, number = pr.number, title = pr.title }, function()
				local session = require("prs.view").session_of(pr.repo, pr.number)
				if session then
					require("prs.view").refresh(session, { quiet = true })
				end
				M.refresh({ silent = true })
			end)
		end,
	},
	comments = {
		icon = style.ICONS.reply,
		label = "Comments",
		color = "accent",
		desc = "who said what, and what is left to answer",
		run = function(pr, view)
			M.comments(pr, view)
		end,
	},
	description = {
		icon = style.ICONS.info,
		label = "Section description",
		color = "muted",
		section = true,
		enabled = function()
			local id = select(2, view_of_win(vim.api.nvim_get_current_win()))
			return id ~= nil and section_def(id).description ~= nil
		end,
		run = function(_, _, id)
			local section = id and section_def(id)
			if section and section.description then
				open_float(section.title, wrap_text(section.description, 60), 60)
			end
		end,
	},
}

M.ACTIONS.airtable = {
	icon = style.ICONS.table,
	label = "Open Airtable record",
	color = "info",
	enabled = function(pr)
		return #airtable.links(pr.body) > 0
	end,
	desc = function(pr)
		local links = airtable.links(pr.body)
		return #links == 1 and links[1].text or string.format("%d records", #links)
	end,
	run = function(pr)
		airtable.open_links(airtable.links(pr.body))
	end,
}
M.ACTIONS.airtable_copy = {
	icon = style.ICONS.copy,
	label = "Copy for Airtable",
	color = "warning",
	desc = 'record URL in +, PR URL in "p',
	enabled = function()
		return airtable.api() ~= nil
	end,
	run = function(pr)
		airtable.copy_for_airtable(pr.url)
	end,
}
---@param pr PrsInboxPr
---@return string
local function links_desc(pr)
	local count = #links_of(pr)
	return count == 1 and "1 link" or string.format("%d links", count)
end

M.ACTIONS.linked = {
	icon = style.ICONS.link,
	label = "Open linked PRs",
	color = "accent",
	desc = links_desc,
	enabled = function(pr)
		return #links_of(pr) > 0
	end,
	run = function(pr, view)
		linked.choose(links_of(pr), {
			title = "Linked with " .. pr_key(pr),
			on_pick = function(link)
				if link.pr then
					mark_seen(link.pr)
				end
				require("prs.view").open(link.repo, link.number, { win = view.win, split = true })
			end,
		})
	end,
}
M.ACTIONS.goto_linked = {
	icon = style.ICONS.pr,
	label = "Go to a linked PR",
	color = "accent",
	desc = "its row, or a split when it is not here",
	enabled = function(pr)
		return #links_of(pr) > 0
	end,
	run = function(pr, view)
		linked.choose(links_of(pr), {
			title = "Linked with " .. pr_key(pr),
			on_pick = function(link)
				go_to(view, link)
			end,
		})
	end,
}
---@param pr PrsInboxPr
local function update_stack(pr)
	require("prs.stack").update(pr, require("prs.view").session_of(pr.repo, pr.number))
end

M.ACTIONS.update_stack = {
	icon = style.ICONS.refresh,
	label = "Update stack",
	color = "success",
	desc = "from the order of the branches",
	enabled = function(pr)
		return #M.stack_of(pr) > 1
	end,
	run = update_stack,
}
M.ACTIONS.update_branch = {
	icon = style.ICONS.refresh,
	label = "Update branch",
	color = "warning",
	desc = "merge the base into the branch",
	enabled = function(pr)
		return pr_api.can_update_branch({ state = "OPEN", mergeable = pr.mergeable, can_update_branch = pr.can_update_branch })
	end,
	run = function(pr)
		if not M.ACTIONS.update_branch.enabled(pr) then
			notify.notify("Update branch", "nothing to update, or conflicts with the base", vim.log.levels.INFO)
			return
		end
		require("prs.actions").update_branch({ repo = pr.repo, number = pr.number, head_oid = pr.head_oid }, function()
			local session = require("prs.view").session_of(pr.repo, pr.number)
			if session then
				require("prs.view").refresh(session, { quiet = true })
			end
			M.refresh({ silent = true })
		end)
	end,
}
M.ACTIONS.search_stack = {
	icon = style.ICONS.link,
	label = "Search for stack",
	color = "muted",
	enabled = function(pr)
		return #M.stack_of(pr) < 2
	end,
	run = update_stack,
}
M.ACTIONS.fold_repo = {
	icon = style.ICONS.collapse,
	label = "Fold the repo group",
	color = "muted",
	section = true,
	run = function(_, view, id)
		fold_repo(view, id)
	end,
}
M.ACTIONS.preview = {
	icon = style.ICONS.eye,
	label = "Toggle the preview",
	color = "muted",
	global = true,
	run = function(_, view)
		toggle_preview(view)
	end,
}
M.ACTIONS.fold_section = {
	icon = style.ICONS.compress,
	label = "Fold the section",
	color = "muted",
	section = true,
	run = function(_, _, id)
		fold_section(id)
	end,
}

M.ACTIONS.fold_column = {
	icon = style.ICONS.columns,
	label = "Fold the column",
	color = "muted",
	section = true,
	run = function(_, _, id)
		fold_column(id)
	end,
}

M.ACTIONS.raise_column = {
	icon = style.ICONS.columns,
	label = "Open or isolate the column",
	color = "muted",
	section = true,
	run = function(_, _, id)
		raise_column(id)
	end,
}

M.ACTIONS.isolate_column = {
	icon = style.ICONS.columns,
	label = "Collapse the other columns",
	color = "muted",
	section = true,
	run = function(_, _, id)
		local sections = inbox.sections()
		local name = column_name(id, sections)
		if name and column_level(name, sections) ~= 2 then
			isolate_column(name, sections)
		end
	end,
}

M.ACTIONS.open_columns = {
	icon = style.ICONS.columns,
	label = "Open all columns",
	color = "muted",
	global = true,
	run = function()
		if next(model.folds.columns) then
			set_column_folds({}, focused_section())
		end
	end,
}

---The comments of a PR in a float: a loading line first, then the lists. <CR> on an entry goes to
---that comment in the PR buffer (the PR buffer's own cursor jump), or opens its URL when the buffer
---does not show it.
---@param pr PrsInboxPr
---@param view LegolarView
function M.comments(pr, view)
	local key = pr_key(pr)
	local width = 100
	local entries = {}
	local float = honcho.float("Comments · " .. key, { "Loading…" }, {
		width = width,
		border_color = config.options.menu.border_color,
		keys = {
			["<CR>"] = function(handle)
				local entry = entries[vim.api.nvim_win_get_cursor(handle.win)[1]]
				if entry then
					handle.close()
					local win = view_window(view)
					require("prs.view").open(pr.repo, pr.number, {
						win = win or view.win,
						split = win == nil,
						comment = { id = entry.id, url = entry.url },
					})
				end
			end,
		},
	})
	local function show(found)
		entries = fill_discussion(float, found, math.min(width, vim.o.columns - 6))
		for row = 1, vim.api.nvim_buf_line_count(float.buf) do
			if entries[row] then
				vim.api.nvim_win_set_cursor(float.win, { row, 0 })
				break
			end
		end
	end
	local cached = model and model.discussions[key]
	if cached and cached.updated_at == pr.updated_at then
		return show(cached.discussion)
	end
	local generation = model and model.generation
	queue.extra(function(cb)
		discussion.fetch(pr.repo, pr.number, cb)
	end, function(found, err)
		if not err and found and model and model.generation == generation then
			model.discussions[key] = { updated_at = pr.updated_at, discussion = found }
		end
		if not float.is_open() then
			return
		end
		if err or not found then
			float.set_lines({ (((err and err.message) or "failed"):gsub("%s+", " ")) })
			return
		end
		show(found)
	end)
end

---The sections of the <CR> menu, in order: a section with no action to offer is left out.
---@type { name: string, ids: string[] }[]
M.MENU = {
	{ name = "Open", ids = { "split", "peek", "browser", "update_stack", "linked", "goto_linked" } },
	{ name = "Copy", ids = { "url", "copy_stack", "copy_section", "airtable_copy" } },
	{ name = "Review", ids = { "comments", "rerequest", "approve", "update_branch", "checkout" } },
	{ name = "Airtable", ids = { "airtable" } },
	{ name = "View", ids = { "fold_repo", "fold_section", "fold_column", "raise_column", "isolate_column", "open_columns", "description", "preview", "search_stack" } },
}

---@param pr PrsInboxPr
---@param view LegolarView the rendering the PR is in
---@return HonchoItem[]
function M.items(pr, view)
	local items = {}
	local section = select(2, view_of_win(vim.api.nvim_get_current_win()))
	for _, group in ipairs(M.MENU) do
		local rows = {}
		for _, id in ipairs(group.ids) do
			local action = M.ACTIONS[id]
			if not action.enabled or action.enabled(pr) then
				table.insert(rows, {
					icon = action.icon,
					label = action.label,
					color = action.color,
					desc = type(action.desc) == "function" and action.desc(pr) or action.desc --[[@as string?]],
					disabled = action.disabled and action.disabled(pr) or nil,
					action = function()
						action.run(pr, view, section)
					end,
				})
			end
		end
		if #rows > 0 then
			table.insert(items, honcho.separator(group.name))
			vim.list_extend(items, rows)
		end
	end
	return items
end

---The <CR> menu of a strip: it unfolds, or shows or hides the preview. No PR to act on.
---@param view LegolarView
---@param name string the column
---@return HonchoItem[]
function M.strip_items(view, name)
	local unfold, isolate, preview = M.ACTIONS.raise_column, M.ACTIONS.isolate_column, M.ACTIONS.preview
	return {
		honcho.separator("View"),
		{
			icon = unfold.icon,
			label = "Unfold the column",
			color = unfold.color,
			action = function()
				raise_column("column:" .. name)
			end,
		},
		{
			icon = isolate.icon,
			label = "Isolate the column",
			color = isolate.color,
			action = function()
				isolate.run(nil, view, "column:" .. name)
			end,
		},
		{
			icon = preview.icon,
			label = preview.label,
			color = preview.color,
			action = function()
				preview.run(nil, view)
			end,
		},
	}
end

---The <CR> menu of the PR under the cursor. The menu hands focus back to the section.
function M.menu()
	local strip_view, strip = strip_of_win(vim.api.nvim_get_current_win())
	if strip_view and strip then
		return honcho.menu("column:" .. strip, M.strip_items(strip_view, strip), {
			border_color = config.options.menu.border_color,
			remember = "prs_dashboard",
		})
	end
	local pr = target_at_cursor()
	if not pr then
		return
	end
	if pr.context and reveal(current_view() --[[@as LegolarView]], pr) then
		return
	end
	local split_label = M.ACTIONS.split.label
	honcho.menu(pr_key(pr), M.items(pr, current_view()), {
		border_color = config.options.menu.border_color,
		focus = function(item)
			return item.label == split_label
		end,
	})
end

---Visual `y`: the PRs of the selected rows, one a line, in the register; the cursor goes to the
---first row, as `y` does.
function M.copy_selection()
	local view, id = view_of_win(vim.api.nvim_get_current_win())
	local first, last = vim.fn.line("v"), vim.fn.line(".")
	if first > last then
		first, last = last, first
	end
	vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
	if not (view and id) then
		return
	end
	local prs = {}
	for row = first, last do
		local pr = shown_of(id)[row]
		if pr and not pr.context then
			table.insert(prs, pr)
		end
	end
	pcall(vim.api.nvim_win_set_cursor, section_win(view, id), { first, 0 })
	copy(prs)
end

---For the `dashboard.keys` mappings and the `<Plug>(prs-dashboard-{action})` ones.
---@param id string one of `config.DASHBOARD_ACTIONS`
function M.run(id)
	local action = M.ACTIONS[id]
	if not action then
		notify.notify("Unknown Action", string.format('no dashboard action "%s"', id), vim.log.levels.ERROR)
		return
	end
	local pr, section = target_at_cursor()
	if action.global then
		local view = current_view()
		if view then
			action.run(nil, view, nil)
		end
		return
	end
	if action.section then
		section = select(2, view_of_win(vim.api.nvim_get_current_win()))
		local _, strip = strip_of_win(vim.api.nvim_get_current_win())
		if strip and vim.tbl_contains({ "fold_column", "raise_column", "isolate_column" }, id) then
			section = "column:" .. strip
		end
		if not section then
			notify.notify("No Section", "no dashboard section under the cursor", vim.log.levels.INFO)
			return
		end
	elseif not pr then
		notify.notify("No PR", "no PR under the cursor", vim.log.levels.INFO)
		return
	elseif pr.context and action.enabled and not action.enabled(pr) then
		return
	end
	action.run(pr, current_view() --[[@as LegolarView]], section)
end

local HELP = {
	" PR dashboard",
	"",
	" <CR>            actions menu of the PR (on a dimmed parent: go to its row)",
	" K               comments of the PR",
	" gb              open the PR in a split to the right",
	" yy              copy the PR (see dashboard.copy_format)",
	" y (visual)      copy the selected PRs, one a line",
	" za              fold the repo group, or unfold the section",
	" -               one level down: isolated -> open -> folded",
	" =               one level up: folded -> open -> isolated",
	" P               show or hide the preview",
	" go              open the PR in the browser",
	" gp              go to a PR linked with this one",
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
	open_float("Help", HELP)
end

---@param count integer
---@return string
local function count_prefix(count)
	return count > 0 and tostring(count) or ""
end

---The keys of a strip: `=` to unfold or isolate, the menu, and the few that need no PR. The moves are legolar's.
---@param buf integer
function set_strip_keymaps(buf)
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
	end
	map("<CR>", M.menu, "Column actions")
	map("=", function()
		M.run("raise_column")
	end, "Unfold the column")
	map("-", function()
		M.run("fold_column")
	end, "Fold the column")
	map("P", function()
		M.run("preview")
	end, "Toggle the preview")
	map("R", M.refresh, "Refresh the dashboard")
	map("q", M.close, "Close the dashboard")
	map("?", M.help, "Dashboard help")
end

---@param buf integer
function set_section_keymaps(buf)
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
	end
	map("<CR>", M.menu, "PR actions")
	map("K", function()
		M.run("comments")
	end, "Comments of the PR")
	map("gb", function()
		M.run("split")
	end, "Open the PR in a split to the right")
	map("go", function()
		M.run("browser")
	end, "Open the PR in the browser")
	map("gp", function()
		M.run("goto_linked")
	end, "Go to a PR linked with this one")
	map("yy", function()
		M.run("url")
	end, "Copy the PR URL")
	map("za", function()
		M.run("fold_repo")
	end, "Fold the repo group")
	map("=", function()
		M.run("raise_column")
	end, "Open or isolate the column")
	map("-", function()
		M.run("fold_column")
	end, "Fold the column")
	map("P", function()
		M.run("preview")
	end, "Toggle the preview")
	vim.keymap.set("x", "y", M.copy_selection, { buffer = buf, nowait = true, desc = "Copy the selected PRs" })
	map("R", M.refresh, "Refresh the dashboard")
	map("q", M.close, "Close the dashboard")
	map("?", M.help, "Dashboard help")
	for action, lhs in pairs(config.options.dashboard.keys) do
		map(lhs, function()
			M.run(action)
		end, M.ACTIONS[action].label)
	end
	---`<C-i>` is `<Tab>` in most terminals: mapping it would break the user's `<Tab>` maps.
	vim.keymap.set("n", "<C-o>", function()
		local view, count = current_view(), vim.v.count
		if view then
			model.host:in_host(function()
				vim.cmd("normal! " .. count_prefix(count) .. "\15")
			end, view)
		end
	end, { buffer = buf, desc = "Jump of the dashboard window" })
end

---@param state PrsDashboardState
local function stop_timer(state)
	if state.timer then
		state.timer:stop()
		state.timer:close()
		state.timer = nil
	end
end

---Keeps the header's age fresh and refreshes when the data is older than `dashboard.refresh` minutes.
function M._tick()
	if not model or not model.host or next(model.host.views) == nil then
		return model and stop_timer(model)
	end
	render_header()
	local minutes = config.options.dashboard.refresh
	if minutes > 0 and can_auto_refresh() and os.time() - (model.updated_at or 0) >= minutes * 60 then
		M.refresh({ silent = true })
	end
end

---Runs while a window shows the dashboard, never while it is hidden.
local function start_timer()
	if model and not model.timer then
		model.timer = assert(vim.uv.new_timer())
		model.timer:start(M.TICK_MS, M.TICK_MS, vim.schedule_wrap(M._tick))
	end
end

---The buffer is gone, or the host closed: nothing of the dashboard is left to run.
local function cleanup()
	local dying = model
	if not dying then
		return
	end
	model = nil
	stop_timer(dying)
	if dying.cancel then
		dying.cancel()
	end
	pcall(vim.api.nvim_del_augroup_by_name, GROUP)
	if vim.api.nvim_buf_is_valid(dying.preview_buf) then
		pcall(vim.api.nvim_buf_delete, dying.preview_buf, { force = true })
	end
end

local function destroy_model()
	local dying = model
	if dying and dying.host and not dying.host.closed then
		dying.host:close()
	end
	cleanup()
end

---Shows the previous buffer in the window again, like closing any buffer view does, and deletes the
---dashboard buffer when no window shows it any more.
---@param view LegolarView
local function leave(view)
	local host, win, buf = model.host, view.win, model.buf
	local current = vim.api.nvim_get_current_win()
	local was_current = current == win or (host.floats[current] ~= nil and host.floats[current].view == view)
	local insert = host.origin ~= nil and host.origin.win == win and host.origin.mode == "i"
	host:leave_window(win)
	host:redraw()
	if #vim.fn.win_findbuf(buf) == 0 then
		destroy_model()
	end
	if was_current and vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_set_current_win(win)
		if insert and not host.closed then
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
	local wins = vim.tbl_keys(model.host.views)
	table.sort(wins)
	for _, win in ipairs(wins) do
		if model and model.host.views[win] then
			leave(model.host.views[win])
		end
	end
end

---@param win integer?
---@return boolean
local function in_dashboard(win)
	if not model or not win or not vim.api.nvim_win_is_valid(win) then
		return false
	end
	return legolar_host.find(win) == model.host
end

---Refreshes quietly when the data is older than `dashboard.focus_refresh` minutes.
local function refresh_if_stale()
	local minutes = config.options.dashboard.focus_refresh
	if minutes <= 0 or not model or not model.host or not next(model.host.views) or not can_auto_refresh() then
		return
	end
	if model.updated_at and os.time() - model.updated_at < minutes * 60 then
		return
	end
	M.refresh({ silent = true })
end

---The cursor came in from another window: look at the age of the data. A section also feeds the preview.
---@param ctx LegolarEnter
local function on_enter(ctx)
	if not model then
		return
	end
	if ctx.from_outside then
		vim.schedule(refresh_if_stale)
	end
	if ctx.id and is_section(ctx.id) then
		schedule_preview()
	end
end

---@return PrsDashboardState
local function new_model()
	local preview_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[preview_buf].bufhidden = "hide"
	vim.bo[preview_buf].buftype = "nofile"
	vim.bo[preview_buf].swapfile = false
	vim.bo[preview_buf].modifiable = false
	vim.bo[preview_buf].filetype = M.FILETYPE
	ui.highlight_markdown(preview_buf)
	model = {
		preview_buf = preview_buf,
		preview_wait = 0,
		plans = {},
		version = 0,
		sources = {},
		raw = {},
		viewer = "",
		sections = inbox.classify({}, ""),
		generation = 0,
		previews = {},
		folds = { sections = {}, repos = {}, columns = {} },
		seen_fresh = seen.is_fresh(),
		badges = {},
		discussions = {},
		pending = {},
	}
	for _, section in ipairs(inbox.sections()) do
		if section.folded then
			model.folds.sections[section.id] = true
		end
	end
	for _, request in ipairs(inbox.requests()) do
		model.sources[request] = { status = "loading" }
	end
	local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
	vim.api.nvim_create_autocmd("FocusGained", {
		group = group,
		callback = function()
			if in_dashboard(vim.api.nvim_get_current_win()) then
				refresh_if_stale()
			end
		end,
	})
	return model
end

---Shows the dashboard buffer in the current window, or goes to the window of the tab that already
---shows it, and refreshes.
function M.open()
	local fresh = not is_open()
	if fresh then
		destroy_model()
		new_model()
	end
	local current = vim.api.nvim_get_current_win()
	local win = is_normal(current) and current
		or vim.tbl_filter(is_normal, vim.api.nvim_tabpage_list_wins(vim.api.nvim_get_current_tabpage()))[1]
	if fresh then
		local host = legolar.open({
			name = M.NAME,
			filetype = M.FILETYPE,
			top = 1,
			win = win,
			tree = build_tree(),
			options = adapter.legolar_options(),
			win_options = adapter.WINDOW_OPTIONS,
			on_buffer = on_buffer,
			on_enter = on_enter,
			on_show = start_timer,
			on_hide = function()
				if model then
					stop_timer(model)
				end
			end,
		})
		model.host, model.buf = host, host.buf
		local closed = host.on_close
		host.on_close = function(closing)
			if closed then
				closed(closing)
			end
			if model and model.host == closing then
				cleanup()
			end
		end
		vim.keymap.set("n", "q", M.close, { buffer = host.buf, nowait = true, desc = "Close the dashboard" })
		vim.keymap.set("n", "R", M.refresh, { buffer = host.buf, nowait = true, desc = "Refresh the dashboard" })
		vim.keymap.set("n", "?", M.help, { buffer = host.buf, nowait = true, desc = "Dashboard help" })
		render_header()
	else
		model.host:show(win)
	end
	M.refresh()
end

---@return uv.uv_timer_t?
function M._timer()
	return model and model.timer or nil
end

---@return PrsDashboardState?
function M._state()
	return model
end

---@return LegolarView?
function M._view()
	return current_view() or (model and model.host and select(2, next(model.host.views))) or nil
end

---@return LegolarView[]
function M._views()
	return model and model.host and vim.tbl_values(model.host.views) or {}
end

---@param id string
---@return PrsInboxPr[] the PR of each line of a section, none for a message
function M._shown(id)
	return model and shown_of(id) or {}
end

function M._sync()
	if model and model.host then
		model.host:redraw()
	end
end

function M._reset()
	if model and model.buf and vim.api.nvim_buf_is_valid(model.buf) then
		pcall(vim.api.nvim_buf_delete, model.buf, { force = true })
	end
	destroy_model()
	inbox._reset()
	queue.extras:clear()
	ratelimit._reset()
end

return M
