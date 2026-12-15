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

---@class PrsDashboardOrigin
---@field tab integer
---@field win integer
---@field cursor integer[]
---@field mode string

---@class PrsDashboardSource
---@field status 'loading'|'ok'|'error'
---@field err PrsError?

---@class PrsDashboardState
---@field tab integer
---@field host_win integer
---@field host_buf integer
---@field origin PrsDashboardOrigin
---@field wins table<string, integer> section id -> window
---@field bufs table<string, integer>
---@field shown table<string, PrsInboxPr[]> what the lines of each section stand for
---@field placed table<string, string> last geometry and title of each float, to skip no-op moves
---@field rects PrsRect[]
---@field sources table<string, PrsDashboardSource>
---@field raw PrsInboxSources
---@field viewer string
---@field sections table<string, PrsInboxPr[]>
---@field generation integer
---@field preview_win integer?
---@field preview_buf integer
---@field preview_key string? the PR the preview shows
---@field preview_wait integer
---@field previews table<string, PrsPullRequest>
---@field last_section string?
---@field restore { url: string, section: string }? the row to go back to after a refresh
---@field closing boolean

---Nil while closed: every entry point checks `is_open()` first.
---@type PrsDashboardState
local state

---@return boolean
local function is_open()
	return state ~= nil and vim.api.nvim_win_is_valid(state.host_win) and vim.api.nvim_buf_is_valid(state.host_buf)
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

---`api#123 title`, then the CI state, the open threads and the age, which stay whole
---when the title is cut.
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

	local ref = string.format("%s#%d", pr.repo:match("[^/]+$") or pr.repo, pr.number)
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
	for _, section in ipairs(inbox.SECTIONS) do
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
		local source = state.sources[request]
		if source.status == "loading" then
			return "loading", nil
		end
		failure = failure or source.err
	end
	return failure and "error" or "ok", failure
end

---@return boolean
local function is_loading()
	for _, source in pairs(state.sources) do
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

---@return integer buf
local function scratch()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = M.FILETYPE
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

---@param id string
---@return integer? win
local function section_win(id)
	local win = state.wins[id]
	return win and vim.api.nvim_win_is_valid(win) and win or nil
end

---@param win integer
---@return string? id
local function section_of_win(win)
	for id, section_win_id in pairs(state.wins) do
		if section_win_id == win then
			return id
		end
	end
end

---@param id string
---@return PrsInboxPr?
local function pr_in_section(id)
	local win = section_win(id)
	return win and state.shown[id] and state.shown[id][vim.api.nvim_win_get_cursor(win)[1]] or nil
end

---The PR under the cursor of the current window, when it is one of the sections.
---@return PrsInboxPr?
---@return string? section id
function M.pr_at_cursor()
	if not is_open() then
		return nil
	end
	local id = section_of_win(vim.api.nvim_get_current_win())
	return id and pr_in_section(id), id
end

---@param pr PrsInboxPr|PrsPullRequest
---@return string
local function pr_key(pr)
	return string.format("%s#%d", pr.repo, pr.number)
end

---@param buf integer
---@param rows PrsDashboardRow[]
local function paint(buf, rows)
	vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
	for i, row in ipairs(rows) do
		for _, span in ipairs(row.spans) do
			pcall(vim.api.nvim_buf_set_extmark, buf, NS, i - 1, span[1], { end_col = span[2], hl_group = span[3] })
		end
	end
end

---@param message string
---@param hl string
---@return string[] lines
---@return PrsDashboardRow[] rows
local function message_content(message, hl)
	return { message }, { { text = message, spans = { { 0, #message, hl } } } }
end

---@param id string
---@param inner integer width of the window
---@return string[] lines
---@return PrsDashboardRow[] rows
---@return PrsInboxPr[] shown the PR of each line, none for a message
local function section_content(id, inner)
	local status, err = section_status(id)
	if status == "loading" then
		local lines, rows = message_content("Loading…", "Comment")
		return lines, rows, {}
	end
	if status == "error" then
		local message = ((err and err.message) or "failed"):gsub("%s+", " ")
		local text = fit(message, inner)
		local lines, rows = message_content(text, "DiagnosticError")
		return lines, rows, {}
	end
	local lines, rows = {}, {}
	for i, pr in ipairs(state.sections[id]) do
		rows[i] = M.format_row(pr, inner)
		lines[i] = rows[i].text
	end
	return lines, rows, state.sections[id]
end

---@param id string
---@return boolean
local function is_visible(id)
	return section_status(id) ~= "ok" or #state.sections[id] > 0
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
	return string.format(" %s (%d) ", title, #state.sections[id])
end

---The focused section stands out.
local function highlight_borders()
	if not is_open() then
		return
	end
	local current = vim.api.nvim_get_current_win()
	for _, win in pairs(state.wins) do
		if vim.api.nvim_win_is_valid(win) then
			window_options(win, { winhighlight = win == current and "FloatBorder:Title,FloatTitle:Title" or "" })
		end
	end
end

---@param rect PrsRect
---@return table nvim_open_win config of the float whose border box is the rectangle
local function float_config(rect)
	return {
		relative = "win",
		win = state.host_win,
		row = rect.row,
		col = rect.col,
		width = math.max(1, rect.width - 2),
		height = math.max(1, rect.height - 2),
		zindex = M.ZINDEX,
	}
end

local update_preview
local set_section_keymaps

local function schedule_preview()
	state.preview_wait = state.preview_wait + 1
	local wait = state.preview_wait
	vim.defer_fn(function()
		if is_open() and state.preview_wait == wait then
			update_preview()
		end
	end, M.PREVIEW_DELAY_MS)
end

---@param id string
---@param rect PrsRect
local function place_section(id, rect)
	local open_config = float_config(rect)
	local lines, rows, shown = section_content(id, open_config.width)
	local title = section_title(id)
	local win = section_win(id)
	if not win then
		local buf = scratch()
		win = vim.api.nvim_open_win(
			buf,
			false,
			vim.tbl_extend("force", open_config, {
				style = "minimal",
				border = "rounded",
				focusable = true,
				title = { { title, "FloatTitle" } },
				title_pos = "left",
			})
		)
		window_options(win, { cursorline = true, wrap = false, winfixbuf = true })
		state.wins[id], state.bufs[id] = win, buf
		set_section_keymaps(buf)
		vim.api.nvim_create_autocmd("CursorMoved", { group = GROUP, buffer = buf, callback = schedule_preview })
	else
		local key = vim.inspect(open_config) .. title
		if state.placed[id] ~= key then
			vim.api.nvim_win_set_config(
				win,
				vim.tbl_extend("force", open_config, { title = { { title, "FloatTitle" } }, title_pos = "left" })
			)
		end
	end
	state.placed[id] = vim.inspect(open_config) .. title
	set_lines(state.bufs[id], lines)
	paint(state.bufs[id], rows)
	state.shown[id] = shown
end

---@param id string
local function remove_section(id)
	local win = section_win(id)
	if win then
		pcall(vim.api.nvim_win_close, win, true)
	end
	state.wins[id], state.bufs[id], state.shown[id], state.placed[id] = nil, nil, nil, nil
end

---@param rect PrsRect
local function place_preview(rect)
	local open_config = float_config(rect)
	if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		vim.api.nvim_win_set_config(state.preview_win, open_config)
		return
	end
	state.preview_win = vim.api.nvim_open_win(
		state.preview_buf,
		false,
		vim.tbl_extend("force", open_config, {
			style = "minimal",
			border = "rounded",
			focusable = false,
			title = { { " Preview ", "FloatTitle" } },
			title_pos = "left",
		})
	)
	window_options(state.preview_win, { wrap = true, linebreak = true, conceallevel = 2 })
end

local function remove_preview()
	if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		pcall(vim.api.nvim_win_close, state.preview_win, true)
	end
	state.preview_win = nil
end

---@param lines string[]
---@param extmarks { line: integer, col: integer, opts: table }[]?
local function set_preview(lines, extmarks)
	set_lines(state.preview_buf, lines)
	vim.api.nvim_buf_clear_namespace(state.preview_buf, PREVIEW_NS, 0, -1)
	require("prs.render").apply_extmarks(state.preview_buf, PREVIEW_NS, extmarks or {})
end

---Follows the PR under the cursor, of the current section or else the last one visited.
function update_preview()
	if not is_open() or not (state.preview_win and vim.api.nvim_win_is_valid(state.preview_win)) then
		return
	end
	local id = section_of_win(vim.api.nvim_get_current_win()) or state.last_section
	local pr = id and pr_in_section(id)
	if not pr then
		state.preview_key = nil
		set_preview({ "" })
		return
	end
	local key = pr_key(pr)
	if state.preview_key == key then
		return
	end
	state.preview_key = key
	local cached = state.previews[key]
	if cached then
		set_preview(hover.preview_layout(cached))
		return
	end
	set_preview({ "Loading " .. key .. "…" })
	local generation = state.generation
	pr_api.fetch(pr.repo, pr.number, function(full, err)
		if not is_open() or state.generation ~= generation or state.preview_key ~= key then
			return
		end
		if err then
			state.preview_key = nil
			set_preview({ key .. ": " .. err.message })
			return
		end
		state.previews[key] = full
		set_preview(hover.preview_layout(full))
	end)
end

---@return string text
---@return integer hint_col byte
local function header_text()
	local left = " PRs"
	local summary = inbox.summary(state.sections)
	if summary ~= "" then
		left = left .. " · " .. summary
	elseif is_loading() then
		left = left .. " · loading…"
	else
		left = left .. " · nothing waiting for you"
	end
	local gap = vim.api.nvim_win_get_width(state.host_win) - vim.fn.strdisplaywidth(left) - vim.fn.strdisplaywidth(HINT)
	local text = left .. string.rep(" ", math.max(1, gap))
	return text .. HINT, #text
end

---Lays every float out again from the data and the host window's size.
local function render()
	if not is_open() then
		return
	end
	local current = vim.api.nvim_get_current_win()
	local columns = { mine = {}, others = {} }
	for _, section in ipairs(inbox.SECTIONS) do
		if is_visible(section.id) then
			local rows = section_status(section.id) == "ok" and #state.sections[section.id] or 1
			table.insert(columns[section.column], { id = section.id, wanted = rows + 2 })
		end
	end
	local geometry =
		layout.compute(vim.api.nvim_win_get_width(state.host_win), vim.api.nvim_win_get_height(state.host_win), columns)

	local placed, focus_lost = {}, false
	for _, rect in ipairs(geometry.sections) do
		placed[rect.id] = true
	end
	for _, section in ipairs(inbox.SECTIONS) do
		if not placed[section.id] and state.wins[section.id] then
			focus_lost = focus_lost or state.wins[section.id] == current
			remove_section(section.id)
		end
	end
	for _, rect in ipairs(geometry.sections) do
		place_section(rect.id, rect)
	end
	state.rects = geometry.sections
	if geometry.preview then
		place_preview(geometry.preview)
	else
		remove_preview()
	end
	if focus_lost and geometry.sections[1] then
		vim.api.nvim_set_current_win(state.wins[geometry.sections[1].id])
	end

	local text, hint_col = header_text()
	set_lines(state.host_buf, { text })
	vim.api.nvim_buf_clear_namespace(state.host_buf, NS, 0, -1)
	vim.api.nvim_buf_set_extmark(state.host_buf, NS, 0, 0, { end_col = hint_col, hl_group = "Title" })
	vim.api.nvim_buf_set_extmark(state.host_buf, NS, 0, hint_col, { end_col = #text, hl_group = "Comment" })
	highlight_borders()
	update_preview()
end

---Back on the row of the PR the cursor was on before a refresh.
local function restore_row()
	local target = state.restore
	if not target or is_loading() then
		return
	end
	state.restore = nil
	local win = section_win(target.section)
	for row, pr in ipairs(state.shown[target.section] or {}) do
		if win and pr.url == target.url then
			vim.api.nvim_win_set_cursor(win, { row, 0 })
			return
		end
	end
end

---@param request string
---@param generation integer
---@param sources PrsInboxSources?
---@param viewer string?
---@param err PrsError?
local function on_request(request, generation, sources, viewer, err)
	if not is_open() or state.generation ~= generation then
		return
	end
	if err then
		state.sources[request] = { status = "error", err = err }
	else
		state.sources[request] = { status = "ok" }
		for name, prs in pairs(sources or {}) do
			state.raw[name] = prs
		end
		state.viewer = viewer or state.viewer
	end
	state.sections = inbox.classify(state.raw, state.viewer)
	if not is_loading() and state.sources.mine.status == "ok" and state.sources.others.status == "ok" then
		inbox.remember(state.sections)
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
	state.restore = pr and { url = pr.url, section = id } or state.restore
	state.generation = state.generation + 1
	local generation = state.generation
	state.raw, state.previews, state.preview_key = {}, {}, nil
	state.sections = inbox.classify({}, "")
	for _, request in ipairs({ "mine", "others", "mentions" }) do
		state.sources[request] = { status = "loading" }
	end
	render()
	inbox.fetch(function(request, sources, viewer, err)
		on_request(request, generation, sources, viewer, err)
	end)
end

---@param direction PrsDirection
function M.move(direction)
	if not is_open() then
		return
	end
	local id = section_of_win(vim.api.nvim_get_current_win())
	local target = id and layout.neighbor(state.rects, id, direction)
	if target and section_win(target) then
		vim.api.nvim_set_current_win(state.wins[target])
	end
end

---@return integer? win a PR buffer already open in the dashboard's tab
local function view_window()
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(state.tab)) do
		if
			win ~= state.host_win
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
	return login ~= nil and state ~= nil and login:lower() == (state.viewer or ""):lower()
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
---@field run fun(pr: PrsInboxPr)

---By id: the keys of `config.DASHBOARD_ACTIONS`.
---@type table<string, PrsDashboardAction>
M.ACTIONS = {
	view = {
		icon = style.ICONS.pr,
		label = "Open in PR buffer",
		color = style.MENU.navigate,
		desc = "beside the dashboard",
		run = function(pr)
			local win = view_window()
			require("prs.view").open(pr.repo, pr.number, { win = win or state.host_win, split = win == nil })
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
---@return HonchoItem[]
function M.items(pr)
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
					action.run(pr)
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
	honcho.menu(pr_key(pr), M.items(pr), { border_color = config.options.menu.border_color })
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
	action.run(pr)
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
	local buf = scratch()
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
end

---@param origin PrsDashboardOrigin
local function restore_origin(origin)
	if not vim.api.nvim_tabpage_is_valid(origin.tab) then
		return
	end
	vim.api.nvim_set_current_tabpage(origin.tab)
	if not vim.api.nvim_win_is_valid(origin.win) then
		return
	end
	vim.api.nvim_set_current_win(origin.win)
	pcall(vim.api.nvim_win_set_cursor, origin.win, origin.cursor)
	if origin.mode:match("^[it]") then
		vim.cmd.startinsert()
	end
end

---Closes every float and the tab, and gives back the window, cursor and mode the
---dashboard was opened from. A PR buffer opened beside it stays, in its tab.
function M.close()
	if not state or state.closing then
		return
	end
	local closing = state
	closing.closing = true
	local was_current = vim.api.nvim_get_current_tabpage() == closing.tab
	pcall(vim.api.nvim_del_augroup_by_name, GROUP)
	for id in pairs(closing.wins) do
		remove_section(id)
	end
	remove_preview()
	if vim.api.nvim_win_is_valid(closing.host_win) then
		local others = vim.tbl_filter(function(win)
			return win ~= closing.host_win
		end, vim.api.nvim_tabpage_list_wins(closing.tab))
		if #others > 0 then
			pcall(vim.api.nvim_win_close, closing.host_win, true)
		elseif #vim.api.nvim_list_tabpages() > 1 then
			pcall(vim.api.nvim_command, string.format("%dtabclose", vim.api.nvim_tabpage_get_number(closing.tab)))
		else
			vim.api.nvim_win_set_buf(closing.host_win, vim.api.nvim_create_buf(true, false))
		end
	end
	---@diagnostic disable-next-line: cast-local-type
	state = nil
	if was_current then
		restore_origin(closing.origin)
	end
end

local function set_autocmds()
	local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		pattern = tostring(state.host_win),
		callback = function()
			vim.schedule(M.close)
		end,
	})
	vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
		group = group,
		callback = function()
			vim.schedule(render)
		end,
	})
	vim.api.nvim_create_autocmd("WinEnter", {
		group = group,
		callback = function()
			if not is_open() then
				return
			end
			local id = section_of_win(vim.api.nvim_get_current_win())
			state.last_section = id or state.last_section
			highlight_borders()
			if id then
				schedule_preview()
			end
		end,
	})
end

local function focus_first_section()
	local id = state.last_section and section_win(state.last_section) and state.last_section
		or (state.rects[1] and state.rects[1].id)
	if id then
		vim.api.nvim_set_current_win(state.wins[id])
	end
end

---Opens the dashboard in a new tab, or goes back to the one already open, which
---refreshes.
function M.open()
	if is_open() then
		vim.api.nvim_set_current_tabpage(state.tab)
		focus_first_section()
		M.refresh()
		return
	end
	---@diagnostic disable-next-line: cast-local-type
	state = nil

	local origin = {
		tab = vim.api.nvim_get_current_tabpage(),
		win = vim.api.nvim_get_current_win(),
		cursor = vim.api.nvim_win_get_cursor(0),
		mode = vim.api.nvim_get_mode().mode,
	}
	vim.cmd.stopinsert()
	vim.cmd("tabnew")
	local host_win = vim.api.nvim_get_current_win()
	local host_buf = vim.api.nvim_get_current_buf()
	vim.bo[host_buf].buftype = "nofile"
	vim.bo[host_buf].bufhidden = "wipe"
	vim.bo[host_buf].swapfile = false
	vim.bo[host_buf].modifiable = false
	vim.bo[host_buf].filetype = M.FILETYPE
	pcall(vim.api.nvim_buf_set_name, host_buf, "PRs dashboard")
	window_options(host_win, {
		number = false,
		relativenumber = false,
		signcolumn = "no",
		foldcolumn = "0",
		cursorline = false,
		list = false,
		statuscolumn = "",
		fillchars = "eob: ",
	})

	state = {
		tab = vim.api.nvim_get_current_tabpage(),
		host_win = host_win,
		host_buf = host_buf,
		origin = origin,
		wins = {},
		bufs = {},
		shown = {},
		placed = {},
		rects = {},
		sources = {},
		raw = {},
		viewer = "",
		sections = inbox.classify({}, ""),
		generation = 0,
		preview_buf = scratch(),
		preview_wait = 0,
		previews = {},
		closing = false,
	}
	ui.highlight_markdown(state.preview_buf)
	vim.keymap.set("n", "q", M.close, { buffer = host_buf, nowait = true, desc = "Close the dashboard" })
	vim.keymap.set("n", "R", M.refresh, { buffer = host_buf, nowait = true, desc = "Refresh the dashboard" })
	vim.keymap.set("n", "?", M.help, { buffer = host_buf, nowait = true, desc = "Dashboard help" })
	set_autocmds()
	M.refresh()
	focus_first_section()
end

---@return PrsDashboardState?
function M._state()
	return state
end

function M._reset()
	M.close()
	---@diagnostic disable-next-line: cast-local-type
	state = nil
	inbox._reset()
end

return M
