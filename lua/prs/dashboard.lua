local airtable = require("prs.airtable")
local config = require("prs.config")
local discussion = require("prs.discussion")
local emoji = require("prs.emoji")
local files = require("prs.files")
local honcho = require("honcho")
local hover = require("prs.hover")
local inbox = require("prs.inbox")
local layout = require("prs.dashboard_layout")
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
---@field rects PrsRect[] the sections that are open
---@field nav PrsRect[] the sections that are open or on one line: where `<C-hjkl>` can go
---@field accordion boolean? a section is on one line because there is no room to hold them all open
---@field want_focus string? the section the focus is going to: it opens in the next drawing
---@field column_focus table<string, string> the last section of each column the cursor was in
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

local UNICODE_ICONS = {
	ci = { success = style.CHECKS.success.icon, failure = style.CHECKS.failure.icon, pending = style.CHECKS.pending.icon },
	review = { approved = "✔", changes = "✘", required = "○" },
	state = { open = "●", draft = "◌", merged = "◆", closed = "✖" },
	new = "●",
	badge = "↩",
	warn = "⚠",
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
	airtable = "@",
	linked = "&",
}
local REVIEW_HL = { approved = "DiagnosticOk", changes = "DiagnosticError", required = "DiagnosticWarn" }

---The icon of a row: the one of `dashboard.icons`, else the default (ASCII with `dashboard.ascii`).
---@param group 'ci'|'review'|'state'|'new'|'badge'|'warn'|'airtable'|'linked'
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
---@field new boolean? the PR changed since it was last seen
---@field author string? shown after the title
---@field badge integer? comments waiting on me
---@field position integer? place in the stack
---@field total integer? size of the stack
---@field blocked boolean? a child: its parent is still open
---@field warn boolean? approved while its parent is not
---@field airtable boolean? the description links an Airtable record; nil: no column (no airtable.nvim)
---@field linked boolean? a PR is linked with this one; nil: no column (no row of the section has one)

---The title (the repo is in the header above its PRs, the number in the preview), the author of
---a PR of someone else and its place in a stack, then the dot of a change, the CI state, the
---review decision, the comments waiting on me, the open threads and the age, which stay whole
---when the title is cut.
---@param pr PrsInboxPr
---@param width integer display cells
---@param now integer? Unix time, for tests
---@param opts PrsDashboardRowOptions?
---@return PrsDashboardRow
function M.format_row(pr, width, now, opts)
	opts = opts or {}
	local prefix = opts.prefix or ""
	local ci = pr.ci and style.CHECKS[pr.ci]
	local threads = pr.open_threads > 0 and (style.THREAD_COUNT_ICON .. pr.open_threads) or ""
	local review = review_key(pr)
	local badge_icon = icon("badge")
	local badge = (opts.badge or 0) > 0 and (badge_icon .. opts.badge) or ""

	local right_parts = {
		{ pad_right(opts.new and icon("new") or "", vim.fn.strdisplaywidth(icon("new"))), "PrsDashboardNew" },
		{ pad_right(ci and icon("ci", pr.ci) or "", icon_width("ci")), ci and ci.hl },
		{ pad_right(review and icon("review", review) or "", icon_width("review")), review and REVIEW_HL[review] },
		{ pad_left(badge, vim.fn.strdisplaywidth(badge_icon) + 2), "DiagnosticInfo" },
		{ pad_left(threads, THREADS_WIDTH), "DiagnosticWarn" },
		{ pad_left(inbox.age(pr.created_at, now), AGE_WIDTH), "Comment" },
	}
	if opts.airtable ~= nil then
		local mark = opts.airtable and icon("airtable") or ""
		table.insert(right_parts, 6, { pad_right(mark, vim.fn.strdisplaywidth(icon("airtable"))), "PrsDashboardAirtable" })
	end
	if opts.linked ~= nil then
		local mark = opts.linked and icon("linked") or ""
		table.insert(right_parts, #right_parts, { pad_right(mark, vim.fn.strdisplaywidth(icon("linked"))), "PrsDashboardLinked" })
	end
	local right, right_spans = "", {}
	for _, part in ipairs(right_parts) do
		right = right .. " "
		if part[2] and vim.trim(part[1]) ~= "" then
			table.insert(right_spans, { #right, #right + #part[1], part[2] })
		end
		right = right .. part[1]
	end

	local suffix = {}
	if not opts.context then
		if opts.author then
			table.insert(suffix, { "@" .. opts.author, "Comment", 2 })
		end
		if opts.total then
			table.insert(suffix, { string.format("%d/%d", opts.position, opts.total), "Comment", 4 })
		end
		if opts.blocked then
			table.insert(suffix, { "blocked by parent", "Comment", 1 })
		end
		if opts.warn then
			table.insert(suffix, { icon("warn") .. " approved before its parent", "PrsDashboardWarn", 3 })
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
local view_of_win

---The rendering and the column of a strip of a folded column.
---@param win integer
---@return PrsDashboardView? view
---@return string? name the column
local function strip_of_win(win)
	for _, view in pairs(model and model.views or {}) do
		for id, label in pairs(view.labels) do
			if label.win == win and vim.startswith(id, "strip:") then
				return view, id:sub(#"strip:" + 1)
			end
		end
	end
end

function view_of_win(win)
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
	local strip = id:match("^column:(.+)$")
	if strip then
		local label = view.labels["strip:" .. strip]
		return label and vim.api.nvim_win_is_valid(label.win) and label.win or nil
	end
	local win = view.wins[id]
	return win and vim.api.nvim_win_is_valid(win) and win or nil
end

---@param view PrsDashboardView
---@param id string
---@return PrsInboxPr? nil on a context row: it is there to show a stack, not to act on
local function pr_in_section(view, id)
	local win = section_win(view, id)
	local pr = win and view.shown[id] and view.shown[id][vim.api.nvim_win_get_cursor(win)[1]]
	return pr and not pr.context and pr or nil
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
local function section_plan(id, now)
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
	if model.folds.sections[id] then
		return message_content(fit(string.format("▸ %s (%d)", section_def(id).title, #section_prs(id)), inner), "Comment")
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
	for i, pr in ipairs(ordered) do
		local entry = entries[i]
		if entry.folded then
			local text = fit(string.format("▸ %s (%d)", pr.repo:match("[^/]+$") or pr.repo, pr.count), inner)
			rows[i] = { text = text, spans = { { 0, #text, "PrsDashboardRepo" } } }
		else
			rows[i] = M.format_row(pr, inner, nil, {
				prefix = entry.prefix,
				context = entry.context,
				new = track and not entry.context and seen.is_unseen(pr),
				author = (not is_me(pr.author)) and pr.author or nil,
				badge = entry.context and 0 or badge_of(pr),
				position = entry.position,
				total = entry.total,
				blocked = entry.parent ~= nil,
				warn = entry.parent ~= nil and inbox.decision(pr) == "APPROVED" and inbox.decision(entry.parent) ~= "APPROVED",
				airtable = has_airtable and #airtable.links(pr.body) > 0 or nil,
				linked = any_linked and (marked[i] or false) or nil,
			})
		end
		lines[i] = rows[i].text
	end
	above = layout.strip(above, height)
	local hidden, fitting = layout.overflow(above, height)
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
local set_strip_keymaps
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
		if label.kind == "collapsed" then
			text, hl = label.text .. (label.note or ""), "PrsDashboardFolded"
		elseif label.kind == "empty" or label.kind == "hidden" then
			hl = "PrsDashboardGroup"
		elseif label.kind == "group" then
			text = text .. " " .. string.rep("─", math.max(0, label.width - vim.fn.strdisplaywidth(text) - 1))
			hl = "PrsDashboardGroup"
		end
		set_lines(entry.buf, { text })
		vim.api.nvim_buf_clear_namespace(entry.buf, NS, 0, -1)
		vim.api.nvim_buf_set_extmark(entry.buf, NS, 0, 0, { end_col = #text, hl_group = hl })
		if label.kind == "collapsed" and label.note then
			vim.api.nvim_buf_set_extmark(entry.buf, NS, 0, #label.text, { end_col = #text, hl_group = "PrsDashboardNew" })
		end
	end
	for _, id in ipairs(vim.tbl_keys(view.labels)) do
		if not keep[id] and not vim.startswith(id, "strip:") then
			remove_label(view, id)
		end
	end
end

---The strips of the folded columns: floats on the rows of the columns that nobody can enter.
---They live in `view.labels`, under `strip:<name>`.
---@param view PrsDashboardView
---@param strips PrsStrip[]
---@param stats_of fun(name: string): PrsColumnStats
local function place_strips(view, strips, stats_of)
	local keep = {}
	for _, strip in ipairs(strips) do
		local id = "strip:" .. strip.name
		keep[id] = true
		local open_config = {
			relative = "win",
			win = view.host_win,
			row = strip.row,
			col = strip.col,
			width = math.max(1, strip.width),
			height = math.max(1, strip.height),
			zindex = M.ZINDEX,
		}
		local entry = view.labels[id]
		if not (entry and vim.api.nvim_win_is_valid(entry.win)) then
			remove_label(view, id)
			local buf = scratch()
			local win = vim.api.nvim_open_win(
				buf,
				false,
				vim.tbl_extend("force", open_config, { style = "minimal", focusable = true })
			)
			window_options(win, { winhighlight = "NormalFloat:Normal" })
			set_strip_keymaps(buf)
			entry = { win = win, buf = buf }
			view.labels[id] = entry
		else
			vim.api.nvim_win_set_config(entry.win, open_config)
		end
		local lines = M.strip_lines(strip.name, stats_of(strip.name), strip.width, strip.height)
		set_lines(entry.buf, vim.tbl_map(function(line)
			return line.text
		end, lines))
		vim.api.nvim_buf_clear_namespace(entry.buf, NS, 0, -1)
		for row, line in ipairs(lines) do
			if line.text ~= "" then
				vim.api.nvim_buf_set_extmark(entry.buf, NS, row - 1, 0, { end_col = #line.text, hl_group = line.hl })
			end
		end
	end
	for _, id in ipairs(vim.tbl_keys(view.labels)) do
		if vim.startswith(id, "strip:") and not keep[id] then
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

---Remembers that the PR was looked at, so its dot goes away.
---@param pr PrsInboxPr
local function mark_seen(pr)
	if model and config.options.dashboard.seen and seen.mark(pr) then
		model.version = model.version + 1
		vim.schedule(function()
			if model then
				sync()
			end
		end)
	end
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
	mark_seen(pr)
	view.preview_key = key
	local cached = model.previews[key]
	if cached then
		set_preview(view, hover.preview_layout(cached))
		return
	end
	set_preview(view, { "Loading " .. key .. "…" })
	local generation = model.generation
	queue.extra(function(cb)
		pr_api.fetch(pr.repo, pr.number, cb)
	end, function(full, err)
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
	end, function()
		return model ~= nil and model.generation == generation and view.preview_key == key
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

---The sections that open first when a column cannot hold them all: the one the cursor is in (or is
---going to), else the last one visited, and the last one of each column.
---@param view PrsDashboardView
---@param sections PrsInboxSection[]
---@return string[]
local function focus_of(view, sections)
	local column = {}
	for _, section in ipairs(sections) do
		column[section.id] = section.column
	end
	local win_view, win_id = view_of_win(vim.api.nvim_get_current_win())
	local first = view.want_focus or (win_view == view and win_id) or view.last_section
	if first and column[first] then
		view.column_focus[column[first]] = first
	end
	local focus = { first }
	for _, name in ipairs(column_order(sections)) do
		local id = view.column_focus[name]
		if id and id ~= first then
			table.insert(focus, id)
		end
	end
	return focus
end

---@return string[] the folded columns, sorted
local function folded_names()
	local names = vim.tbl_keys(model.folds.columns)
	table.sort(names)
	return names
end

---Where the focus goes when the section it was in is gone because its column folded: a section of
---the nearest open column (the one before first), the last one the cursor was in if it is open.
---@param view PrsDashboardView
---@param sections PrsInboxSection[]
---@param geometry PrsGeometry
---@param placed table<string, boolean> the sections that have a float
---@param current integer the window that lost its section
---@return string?
local function nearest_open_section(view, sections, geometry, placed, current)
	local own, column_of = nil, {}
	for _, section in ipairs(sections) do
		column_of[section.id] = section.column
		if view.wins[section.id] == current then
			own = section.column
		end
	end
	local at
	for i, column in ipairs(geometry.columns) do
		if column.name == own then
			at = i
		end
	end
	local function open_in(name)
		local remembered = view.column_focus[name]
		if remembered and placed[remembered] and column_of[remembered] == name then
			return remembered
		end
		for _, section in ipairs(sections) do
			if section.column == name and placed[section.id] then
				return section.id
			end
		end
	end
	for distance = 0, #geometry.columns do
		for _, i in ipairs({ (at or 0) - distance, (at or 0) + distance }) do
			local column = geometry.columns[i]
			local id = column and not column.folded and open_in(column.name)
			if id then
				return id
			end
		end
	end
	return geometry.sections[1] and geometry.sections[1].id
end

---Lays the floats of one rendering out again from the data and the host window's size.
---@param view PrsDashboardView
---@param force boolean? even when neither the size nor the data changed
local function render_view(view, force)
	if not is_open() or not vim.api.nvim_win_is_valid(view.host_win) then
		return
	end
	local width, height = vim.api.nvim_win_get_width(view.host_win), vim.api.nvim_win_get_height(view.host_win)
	local sections = inbox.sections()
	local focus = focus_of(view, sections)
	local preview = config.options.dashboard.preview
	local stamp = string.format(
		"%d:%d:%d:%s:%s:%d:%s:%s",
		width,
		height,
		model.version,
		table.concat(focus, ","),
		tostring(model.preview_force),
		preview.min_height,
		tostring(preview.hide_when_small),
		table.concat(folded_names(), ",")
	)
	if view.stamp == stamp and not force then
		return
	end
	view.stamp = stamp
	local current = vim.api.nvim_get_current_win()
	local order = column_order(sections)
	local by_name, columns = {}, {}
	for _, name in ipairs(order) do
		local folded = model.folds.columns[name] or nil
		by_name[name] = {
			name = name,
			slots = {},
			folded = folded,
			strip_width = folded and M.strip_width(name, column_stats(name, sections)) or nil,
		}
		table.insert(columns, by_name[name])
	end
	local last_group = {}
	local counted = {}
	for _, section in ipairs(sections) do
		local column = by_name[section.column].slots
		counted[section.column] = counted[section.column] or 0
		local status = section_status(section.id)
		if status == "ok" and #section_prs(section.id) == 0 then
			table.insert(column, { id = section.id, wanted = 1, empty = string.format("%s (0)", section.title) })
		else
			local rows = 1
			if status == "ok" and not model.folds.sections[section.id] then
				rows = layout.screen_rows(select(2, section_plan(section.id)))
			end
			local slot = { id = section.id, wanted = rows + 2 }
			slot.collapsed_text, slot.collapsed_note = collapsed_line(section.id)
			slot.column_title = counted[section.column] == 0 and (COLUMN_TITLES[section.column] or section.column) or nil
			counted[section.column] = counted[section.column] + 1
			if last_group[section.column] ~= section.group then
				slot.group_title = (not section.query) and GROUP_TITLES[section.group] or nil
				last_group[section.column] = section.group
			end
			table.insert(column, slot)
		end
	end
	local geometry = layout.compute(width, height, columns, {
		stack_below = config.options.dashboard.stack_below,
		min_width = config.options.dashboard.columns.min_width,
		folded_width = config.options.dashboard.columns.folded_width,
		stacked = view.stacked,
		focus = focus,
		preview = {
			min_height = preview.min_height,
			hide_when_small = preview.hide_when_small,
			force = model.preview_force,
		},
	})
	view.stacked = geometry.stacked
	view.accordion = geometry.accordion

	local placed, focus_lost = {}, false
	for _, rect in ipairs(geometry.sections) do
		placed[rect.id] = true
	end
	for _, rect in ipairs(geometry.sections) do
		place_section(view, rect.id, rect)
	end
	view.rects = geometry.sections
	view.nav = vim.list_extend(
		vim.list_extend(vim.list_extend(vim.list_extend({}, geometry.sections), geometry.collapsed), geometry.hidden),
		geometry.strips
	)
	local want = view.want_focus and section_win(view, view.want_focus)
	view.want_focus = nil
	for _, section in ipairs(sections) do
		if not placed[section.id] and view.wins[section.id] then
			focus_lost = focus_lost or view.wins[section.id] == current
		end
	end
	if want then
		vim.api.nvim_set_current_win(want)
	elseif focus_lost then
		local id = nearest_open_section(view, sections, geometry, placed, current)
		if id then
			vim.api.nvim_set_current_win(view.wins[id])
		end
	end
	for _, section in ipairs(sections) do
		if not placed[section.id] and view.wins[section.id] then
			remove_section(view, section.id)
		end
	end
	place_labels(view, geometry.labels)
	place_strips(view, geometry.strips, function(name)
		return column_stats(name, sections)
	end)
	if not vim.api.nvim_win_is_valid(current) and not want and not focus_lost then
		focus_section(view)
	end
	if geometry.preview then
		place_preview(view, geometry.preview)
	else
		remove_preview(view)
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
	local now = vim.uv.now()
	if next(model.pending) ~= nil and model.refreshed_at and now - model.refreshed_at < M.REFRESH_DEBOUNCE_MS then
		return
	end
	if model.cancel then
		model.cancel()
		model.cancel = nil
	end
	---A forced try while rate limited must not wipe what is shown if it fails.
	local silent = (type(opts) == "table" and opts.silent == true) or ratelimit.active()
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
		for _, view in pairs(model.views) do
			view.preview_key = nil
		end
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

---Between sections and the strips of folded columns; past the edge of the dashboard, on to the
---window beside it. A strip stays folded: only `=` opens it.
---@param direction PrsDirection
function M.move(direction)
	local view, id = view_of_win(vim.api.nvim_get_current_win())
	if not id then
		local name
		view, name = strip_of_win(vim.api.nvim_get_current_win())
		id = name and "column:" .. name
	end
	if not view or not id then
		return
	end
	local nav = #view.nav > 0 and view.nav or view.rects
	local target = layout.neighbor(nav, id, direction)
	local column_of = {}
	for _, section in ipairs(inbox.sections()) do
		column_of[section.id] = section.column
	end
	for _ = 1, #nav do
		local folded = target and column_of[target] and model.folds.columns[column_of[target]]
		if not (folded and not section_win(view, target)) then
			break
		end
		target = layout.neighbor(nav, target, direction)
	end
	local target_win = target and section_win(view, target)
	if target_win then
		vim.api.nvim_set_current_win(target_win)
		if vim.startswith(target, "column:") then
			vim.api.nvim_win_set_cursor(target_win, { 1, 0 })
		end
		return
	end
	if target then
		view.want_focus = target
		render_view(view, true)
		view.want_focus = nil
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

---The PR buffer of a PR: beside the dashboard, in the window of another PR buffer when there is one.
---@param view PrsDashboardView
---@param pr PrsInboxPr
---@param extra table? more options of `view.open`
local function open_in_view(view, pr, extra)
	local win = view_window(view)
	require("prs.view").open(
		pr.repo,
		pr.number,
		vim.tbl_extend("force", { win = win or view.host_win, split = win == nil }, extra or {})
	)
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

---@param prs PrsInboxPr[]
local function copy(prs)
	if #prs == 0 then
		return
	end
	local text = M.copy_text(prs)
	vim.fn.setreg("+", text)
	vim.fn.setreg('"', text)
	notify.notify("Copied", #prs == 1 and text or string.format("%d PRs", #prs), vim.log.levels.INFO)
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
	for row, pr in ipairs(view.shown[id] or {}) do
		if repo == nil or pr.repo == repo then
			vim.api.nvim_win_set_cursor(win, { row, 0 })
			break
		end
	end
end

---@param id string section id
local function fold_section(id)
	model.folds.sections[id] = not model.folds.sections[id] or nil
	redraw_fold(id)
end

---Folds the column of a section to a strip (side by side) or to one line a section (stacked), or
---opens it again. The last open column does not fold.
---An unfolded column takes the focus on its first section.
---@param id string a section of the column, or `column:<name>` for its strip
---@param view PrsDashboardView?
local function fold_column(id, view)
	local sections = inbox.sections()
	local name = id:match("^column:(.+)$")
	for _, section in ipairs(sections) do
		if section.id == id then
			name = section.column
		end
	end
	if not name then
		return
	end
	local folds = model.folds.columns
	if folds[name] and view then
		for _, section in ipairs(sections) do
			if section.column == name then
				view.want_focus = view.want_focus or section.id
			end
		end
	end
	if not folds[name] then
		local open = 0
		for _, other in ipairs(column_order(sections)) do
			open = open + (folds[other] and 0 or 1)
		end
		if open <= 1 then
			notify.notify("Last Column", "the last open column does not fold", vim.log.levels.INFO)
			return
		end
	end
	folds[name] = not folds[name] or nil
	model.version = model.version + 1
	render()
end

---The repo group under the cursor; on a folded section, unfolds the section.
---@param view PrsDashboardView
---@param id string section id
local function fold_repo(view, id)
	if model.folds.sections[id] then
		return fold_section(id)
	end
	local win = section_win(view, id)
	local row = win and view.shown[id] and view.shown[id][vim.api.nvim_win_get_cursor(win)[1]]
	if row then
		local key = repo_fold_key(id, row.repo)
		model.folds.repos[key] = not model.folds.repos[key] or nil
		redraw_fold(id, row.repo)
	end
end

---Puts the cursor on the row of a PR the dashboard holds, opening what hides it: the folded column,
---section and repo group, and the section an accordion keeps on one line. The first section that
---holds it, in the order of the dashboard, wins.
---@param view PrsDashboardView
---@param target PrsInboxPr
---@return boolean found false when no section shows the PR (or has room for it)
local function reveal(view, target)
	local id, column
	for _, section in ipairs(inbox.sections()) do
		if not id and section_status(section.id) == "ok" then
			for _, pr in ipairs(section_prs(section.id)) do
				if pr.url == target.url then
					id, column = section.id, section.column
					break
				end
			end
		end
	end
	if not id then
		return false
	end
	local folds, repo_key = model.folds, repo_fold_key(id, target.repo)
	if folds.sections[id] or folds.repos[repo_key] or folds.columns[column] then
		folds.sections[id], folds.repos[repo_key], folds.columns[column] = nil, nil, nil
		model.version = model.version + 1
	end
	view.want_focus = id
	render_view(view, true)
	view.want_focus = nil
	local win = section_win(view, id)
	if not win then
		return false
	end
	for row, pr in ipairs(view.shown[id] or {}) do
		if pr.url == target.url and not pr.context then
			vim.api.nvim_set_current_win(win)
			vim.api.nvim_win_set_cursor(win, { row, 0 })
			return true
		end
	end
	return false
end

---The row of a linked PR when the dashboard shows it, else its PR buffer in a split to the right.
---@param view PrsDashboardView
---@param link PrsLink
local function go_to(view, link)
	if link.pr and reveal(view, link.pr) then
		return
	end
	require("prs.view").open(link.repo, link.number, { win = view.host_win, split = true })
end

---Shows or hides the preview of this dashboard, whatever the size of the window.
---@param view PrsDashboardView
local function toggle_preview(view)
	local shown = view.preview_win ~= nil and vim.api.nvim_win_is_valid(view.preview_win)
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
---@field run fun(pr: PrsInboxPr?, view: PrsDashboardView, section: string?)

---By id: the keys of `config.DASHBOARD_ACTIONS`.
---@type table<string, PrsDashboardAction>
M.ACTIONS = {
	view = {
		icon = style.ICONS.pr,
		label = "Open in PR buffer",
		color = "accent",
		desc = "beside the dashboard",
		run = function(pr, view)
			mark_seen(pr)
			open_in_view(view, pr)
		end,
	},
	split = {
		icon = style.ICONS.columns,
		label = "Open in a split to the right",
		color = "accent",
		desc = "of the dashboard",
		run = function(pr, view)
			mark_seen(pr)
			require("prs.view").open(pr.repo, pr.number, { win = view.host_win, split = true })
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
			copy(prs)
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
				require("prs.view").open(link.repo, link.number, { win = view.host_win, split = true })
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
	run = function(_, view, id)
		fold_column(id, view)
	end,
}

---The comments of a PR in a float: a loading line first, then the lists. <CR> on an entry goes to
---that comment in the PR buffer (the PR buffer's own cursor jump), or opens its URL when the buffer
---does not show it.
---@param pr PrsInboxPr
---@param view PrsDashboardView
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
					open_in_view(view, pr, { comment = { id = entry.id, url = entry.url } })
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
	{ name = "Open", ids = { "view", "split", "browser", "linked", "goto_linked" } },
	{ name = "Copy", ids = { "url", "copy_section", "airtable_copy" } },
	{ name = "Review", ids = { "comments", "rerequest", "approve", "checkout" } },
	{ name = "Airtable", ids = { "airtable" } },
	{ name = "View", ids = { "fold_repo", "fold_section", "fold_column", "description", "preview" } },
}

---@param pr PrsInboxPr
---@param view PrsDashboardView the rendering the PR is in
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
---@param view PrsDashboardView
---@param name string the column
---@return HonchoItem[]
function M.strip_items(view, name)
	local unfold, preview = M.ACTIONS.fold_column, M.ACTIONS.preview
	return {
		honcho.separator("View"),
		{
			icon = unfold.icon,
			label = "Unfold the column",
			color = unfold.color,
			action = function()
				fold_column("column:" .. name, view)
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
	local pr = M.pr_at_cursor()
	if not pr then
		return
	end
	honcho.menu(pr_key(pr), M.items(pr, current_view()), {
		border_color = config.options.menu.border_color,
		remember = "prs_dashboard",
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
		local pr = view.shown[id] and view.shown[id][row]
		if pr and not pr.context then
			table.insert(prs, pr)
		end
	end
	pcall(vim.api.nvim_win_set_cursor, view.wins[id], { first, 0 })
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
	local pr, section = M.pr_at_cursor()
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
		if strip and id == "fold_column" then
			section = "column:" .. strip
		end
		if not section then
			notify.notify("No Section", "no dashboard section under the cursor", vim.log.levels.INFO)
			return
		end
	elseif not pr then
		notify.notify("No PR", "no PR under the cursor", vim.log.levels.INFO)
		return
	end
	action.run(pr, current_view() --[[@as PrsDashboardView]], section)
end

local HELP = {
	" PR dashboard",
	"",
	" <CR>            actions menu of the PR",
	" K               comments of the PR",
	" gb              open the PR in a split to the right",
	" yy              copy the PR (see dashboard.copy_format)",
	" y (visual)      copy the selected PRs, one a line",
	" za              fold the repo group, or unfold the section",
	" =               fold the column; on a folded one, unfold it",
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

---The keys of a strip: the moves, `=` to unfold, the menu, and the few that need no PR.
---@param buf integer
function set_strip_keymaps(buf)
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
	end
	map("<CR>", M.menu, "Column actions")
	map("=", function()
		M.run("fold_column")
	end, "Unfold the column")
	map("P", function()
		M.run("preview")
	end, "Toggle the preview")
	map("R", M.refresh, "Refresh the dashboard")
	map("q", M.close, "Close the dashboard")
	map("?", M.help, "Dashboard help")
	for _, direction in ipairs({ "h", "j", "k", "l" }) do
		map("<C-" .. direction .. ">", function()
			M.move(direction)
		end, "Move to the section on the " .. direction .. " side")
	end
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
		M.run("fold_column")
	end, "Fold the column")
	map("P", function()
		M.run("preview")
	end, "Toggle the preview")
	vim.keymap.set("x", "y", M.copy_selection, { buffer = buf, nowait = true, desc = "Copy the selected PRs" })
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
		nav = {},
		column_focus = {},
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

local function stop_timer()
	if model and model.timer then
		model.timer:stop()
		model.timer:close()
		model.timer = nil
	end
end

---Keeps the header's age fresh and refreshes when the data is older than `dashboard.refresh` minutes.
function M._tick()
	if not model or next(model.views) == nil then
		return stop_timer()
	end
	render_header()
	local minutes = config.options.dashboard.refresh
	if minutes > 0 and can_auto_refresh() and os.time() - (model.updated_at or 0) >= minutes * 60 then
		M.refresh({ silent = true })
	end
end

---Runs while a window shows the dashboard, never while it is hidden.
local function sync_timer()
	if not model then
		return
	end
	if next(model.views) == nil then
		return stop_timer()
	end
	if not model.timer then
		model.timer = assert(vim.uv.new_timer())
		model.timer:start(M.TICK_MS, M.TICK_MS, vim.schedule_wrap(M._tick))
	end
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
	sync_timer()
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
	stop_timer()
	if dying.cancel then
		dying.cancel()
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

---@param win integer?
---@return boolean
local function in_dashboard(win)
	if not model or not win or not vim.api.nvim_win_is_valid(win) then
		return false
	end
	if model.views[win] and vim.api.nvim_win_get_buf(win) == model.buf then
		return true
	end
	return strip_of_win(win) ~= nil or view_of_win(win) ~= nil
end

---Refreshes quietly when the data is older than `dashboard.focus_refresh` minutes.
local function refresh_if_stale()
	local minutes = config.options.dashboard.focus_refresh
	if minutes <= 0 or not model or not next(model.views) or not can_auto_refresh() then
		return
	end
	if model.updated_at and os.time() - model.updated_at < minutes * 60 then
		return
	end
	M.refresh({ silent = true })
end

local function on_win_enter()
	if not model then
		return
	end
	local win = vim.api.nvim_get_current_win()
	if not in_dashboard(left) and in_dashboard(win) then
		vim.schedule(refresh_if_stale)
	end
	local host_view = model.views[win]
	if host_view and not host_view.hosting and vim.api.nvim_win_get_buf(win) == model.buf then
		if focus_section(host_view) then
			return
		end
	end
	local strip_view = strip_of_win(win)
	if strip_view then
		point_previous_at_host(strip_view, win)
		return highlight_borders()
	end
	local view, id = view_of_win(win)
	if view and id then
		local changed = view.last_section ~= id
		view.last_section = id
		point_previous_at_host(view, win)
		schedule_preview(view)
		if changed and view.accordion then
			schedule_sync()
		end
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
	vim.api.nvim_create_autocmd("FocusGained", {
		group = group,
		callback = function()
			if in_dashboard(vim.api.nvim_get_current_win()) then
				refresh_if_stale()
			end
		end,
	})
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
		folds = { sections = {}, repos = {}, columns = {} },
		seen_fresh = seen.is_fresh(),
		badges = {},
		discussions = {},
		pending = {},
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

---@return uv.uv_timer_t?
function M._timer()
	return model and model.timer or nil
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
	queue.extras:clear()
	ratelimit._reset()
end

return M
