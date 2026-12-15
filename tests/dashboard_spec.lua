local dashboard = require("prs.dashboard")
local helpers = require("tests.helpers")
local inbox = require("prs.inbox")
local pr_api = require("prs.pr")

local ME = "maxdlr"

---@param overrides table?
---@return PrsInboxPr
local function inbox_pr(overrides)
	return vim.tbl_extend("force", {
		repo = "acme/api",
		number = 1,
		title = "Fix login",
		url = "https://github.com/acme/api/pull/1",
		author = ME,
		is_draft = false,
		head = "fix-login",
		head_oid = "head2",
		created_at = "2026-12-01T10:00:00Z",
		updated_at = "2026-12-02T10:00:00Z",
		review_decision = nil,
		mergeable = "MERGEABLE",
		ci = nil,
		open_threads = 0,
		reviews = {},
		reviewers = {},
		requested = {},
	}, overrides or {})
end

---@param number integer
---@param overrides table?
---@return PrsInboxPr
local function numbered(number, overrides)
	return inbox_pr(vim.tbl_extend("force", {
		number = number,
		url = "https://github.com/acme/api/pull/" .. number,
		title = "PR " .. number,
	}, overrides or {}))
end

---@return integer
local function tab_count()
	return #vim.api.nvim_list_tabpages()
end

---@return PrsDashboardState
local function state()
	return assert(dashboard._state())
end

---@param id string
---@return string[]
local function section_lines(id)
	return vim.api.nvim_buf_get_lines(state().bufs[id], 0, -1, false)
end

---@param id string
---@return string
local function section_title(id)
	return vim.api.nvim_win_get_config(state().wins[id]).title[1][1]
end

---@return string[]
local function preview_lines()
	return vim.api.nvim_buf_get_lines(state().preview_buf, 0, -1, false)
end

---@param keys string
local function press(keys)
	vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

describe("dashboard", function()
	local restores, deliver, fetches, preview_fetches, old_size, notified

	---Answers the requests of the last fetch, as GitHub would.
	---@param request string
	---@param sources PrsInboxSources?
	---@param err PrsError?
	local function answer(request, sources, err)
		fetches[#fetches](request, sources, (not err) and ME or nil, err)
	end

	local function answer_all()
		answer("mine", {
			mine = {
				numbered(10, { review_decision = "CHANGES_REQUESTED", ci = "failure", open_threads = 2 }),
				numbered(11, { review_decision = "REVIEW_REQUIRED" }),
				numbered(12, { is_draft = true }),
			},
		})
		answer("others", {
			requested = {
				numbered(20, { author = "alice", repo = "acme/web", url = "https://github.com/acme/web/pull/20" }),
			},
			reviewed = {},
		})
		answer("mentions", { mentions = {} })
	end

	before_each(function()
		helpers.setup()
		inbox._reset()
		notified = nil
		local _, restore_notify = helpers.capture_notifications()
		old_size = { vim.o.lines, vim.o.columns }
		vim.o.lines, vim.o.columns = 50, 140
		fetches, preview_fetches = {}, {}
		dashboard.PREVIEW_DELAY_MS = 0
		restores = {
			restore_notify,
			helpers.stub(inbox, {
				fetch = function(on_request)
					table.insert(fetches, on_request)
				end,
			}),
			helpers.stub(pr_api, {
				fetch = function(repo, number, cb)
					table.insert(preview_fetches, { repo = repo, number = number, cb = cb })
				end,
			}),
		}
	end)

	after_each(function()
		dashboard._reset()
		if tab_count() > 1 then
			vim.cmd("tabonly")
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
		vim.o.lines, vim.o.columns = old_size[1], old_size[2]
	end)

	describe("opening", function()
		it("opens in a new tab, with a loading line in every section", function()
			local tabs = tab_count()
			dashboard.open()
			assert.equals(tabs + 1, tab_count())
			assert.equals(1, #fetches)
			for _, section in ipairs(inbox.SECTIONS) do
				assert.same({ "Loading…" }, section_lines(section.id))
				assert.is_truthy(section_title(section.id):find(section.title, 1, true))
			end
			assert.is_truthy(vim.api.nvim_buf_get_lines(state().host_buf, 0, 1, false)[1]:find("loading", 1, true))
		end)

		it("focuses the first section", function()
			dashboard.open()
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
		end)

		it("anchors every float to the host window", function()
			dashboard.open()
			for _, win in pairs(state().wins) do
				local config = vim.api.nvim_win_get_config(win)
				assert.equals("win", config.relative)
				assert.equals(state().host_win, config.win)
			end
			assert.equals(state().host_win, vim.api.nvim_win_get_config(state().preview_win).win)
		end)

		it("puts the border box of each float on its rectangle", function()
			dashboard.open()
			answer_all()
			for _, rect in ipairs(state().rects) do
				local config = vim.api.nvim_win_get_config(state().wins[rect.id])
				assert.same(
					{ rect.row, rect.col, rect.width - 2, rect.height - 2 },
					{ config.row, config.col, config.width, config.height }
				)
			end
		end)

		it("goes back to the open dashboard instead of opening a second one, and refreshes", function()
			dashboard.open()
			local tabs = tab_count()
			vim.cmd("tabprevious")
			dashboard.open()
			assert.equals(tabs, tab_count())
			assert.equals(state().tab, vim.api.nvim_get_current_tabpage())
			assert.equals(2, #fetches)
		end)

		it("is reachable from the launcher and as a public function", function()
			local opened = 0
			local restore = helpers.stub(dashboard, {
				open = function()
					opened = opened + 1
				end,
			})
			require("prs.launcher").run("dashboard")
			require("prs").dashboard()
			restore()
			assert.equals(2, opened)
		end)
	end)

	describe("data", function()
		it("hides the empty sections and counts the others", function()
			dashboard.open()
			answer_all()
			assert.is_nil(state().wins.ready)
			assert.is_nil(state().wins.back_to_me)
			assert.is_nil(state().wins.mentioned)
			assert.equals(" To act (1) ", section_title("to_act"))
			assert.equals(" Waiting review (1) ", section_title("waiting_review"))
			assert.equals(" Drafts (1) ", section_title("drafts"))
			assert.equals(" To review (1) ", section_title("to_review"))
		end)

		it("writes the repo, number, title, CI, threads and age of each row", function()
			dashboard.open()
			answer_all()
			local line = section_lines("to_act")[1]
			assert.is_truthy(line:find("api#10 PR 10", 1, true))
			assert.is_truthy(line:find("✗", 1, true))
			assert.is_truthy(line:find(require("prs.style").THREAD_COUNT_ICON .. "2", 1, true))
			assert.is_truthy(section_lines("to_review")[1]:find("web#20", 1, true))
		end)

		it("carries the totals in the header", function()
			dashboard.open()
			answer_all()
			local header = vim.api.nvim_buf_get_lines(state().host_buf, 0, 1, false)[1]
			assert.is_truthy(header:find("1 to act · 1 to review", 1, true))
			assert.is_truthy(header:find("R refresh", 1, true))
		end)

		it("says so when nothing waits for you", function()
			dashboard.open()
			answer("mine", { mine = {} })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local header = vim.api.nvim_buf_get_lines(state().host_buf, 0, 1, false)[1]
			assert.is_truthy(header:find("nothing waiting", 1, true))
			assert.is_nil(state().wins.to_act)
		end)

		it("shows the sections of a request while another still loads", function()
			dashboard.open()
			answer("mine", { mine = { numbered(10, { review_decision = "CHANGES_REQUESTED" }) } })
			assert.is_truthy(section_lines("to_act")[1]:find("api#10", 1, true))
			assert.same({ "Loading…" }, section_lines("to_review"))
			assert.same({ "Loading…" }, section_lines("mentioned"))
		end)

		it("shows a failed request in its sections, and the others as usual", function()
			dashboard.open()
			answer("mine", nil, { category = "gh", message = "HTTP 502:\nbad gateway" })
			answer("others", { requested = { numbered(20, { author = "alice" }) }, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.same({ "HTTP 502: bad gateway" }, section_lines("to_act"))
			assert.same({ "HTTP 502: bad gateway" }, section_lines("drafts"))
			assert.is_truthy(section_title("to_act"):find("error", 1, true))
			assert.is_truthy(section_lines("to_review")[1]:find("api#20", 1, true))
			assert.same({ "HTTP 502: bad gateway" }, section_lines("mentioned"))
		end)

		it("remembers the counts for the statusline once everything is in", function()
			dashboard.open()
			answer("mine", { mine = { numbered(10, { review_decision = "CHANGES_REQUESTED" }) } })
			assert.equals("", require("prs").dashboard_status())
			answer("others", { requested = { numbered(20, { author = "alice" }) }, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals("1 to act · 1 to review", require("prs").dashboard_status())
		end)
	end)

	describe("refresh", function()
		it("shows the loading lines again and fetches again on R", function()
			dashboard.open()
			answer_all()
			press("R")
			assert.equals(2, #fetches)
			assert.same({ "Loading…" }, section_lines("to_act"))
		end)

		it("ignores the answers of a refresh that was superseded", function()
			dashboard.open()
			local first = fetches[1]
			press("R")
			first("mine", { mine = { numbered(99, { review_decision = "CHANGES_REQUESTED" }) } }, ME, nil)
			assert.same({ "Loading…" }, section_lines("to_act"))
		end)

		it("puts the cursor back on the same PR", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12, { created_at = "2026-12-03T00:00:00Z" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			press("R")
			answer("mine", { mine = { numbered(12, { created_at = "2026-12-03T00:00:00Z" }), numbered(11) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
			assert.is_truthy(section_lines("waiting_review")[2]:find("api#12", 1, true))
		end)

		it("moves focus to a section that remains when the focused one empties", function()
			dashboard.open()
			answer_all()
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
			press("R")
			answer("mine", { mine = { numbered(11) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
		end)
	end)

	describe("navigation", function()
		it("moves between sections with <C-j>, <C-k>, <C-l> and <C-h>", function()
			dashboard.open()
			answer_all()
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
			press("<C-j>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			press("<C-j>")
			assert.equals(state().wins.drafts, vim.api.nvim_get_current_win())
			press("<C-k>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			press("<C-l>")
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			press("<C-h>")
			assert.is_true(
				vim.tbl_contains(
					{ state().wins.to_act, state().wins.waiting_review, state().wins.drafts },
					vim.api.nvim_get_current_win()
				)
			)
		end)

		it("stays put at the edges", function()
			dashboard.open()
			answer_all()
			press("<C-k>")
			press("<C-h>")
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
		end)

		it("keeps the cursor of the section it leaves", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = { numbered(20, { author = "alice" }) }, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			press("<C-l>")
			press("<C-h>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
		end)
	end)

	describe("closing", function()
		local origin_win

		before_each(function()
			vim.cmd("enew")
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two three", "four" })
			vim.api.nvim_win_set_cursor(0, { 2, 4 })
			origin_win = vim.api.nvim_get_current_win()
		end)

		local function floats_in_dashboard()
			return vim.tbl_filter(function(win)
				return vim.api.nvim_win_get_config(win).relative ~= ""
			end, vim.api.nvim_list_wins())
		end

		it("closes every float and the tab with q, and gives back the window and cursor", function()
			local tabs = tab_count()
			dashboard.open()
			answer_all()
			press("q")
			assert.equals(tabs, tab_count())
			assert.same({}, floats_in_dashboard())
			assert.is_nil(dashboard._state())
			assert.equals(origin_win, vim.api.nvim_get_current_win())
			assert.same({ 2, 4 }, vim.api.nvim_win_get_cursor(0))
		end)

		it("closes with q from the host window too", function()
			dashboard.open()
			vim.api.nvim_set_current_win(state().host_win)
			press("q")
			assert.is_nil(dashboard._state())
			assert.same({}, floats_in_dashboard())
		end)

		it("goes back to insert mode when it was opened from it", function()
			local started = 0
			vim.cmd.startinsert = function()
				started = started + 1
			end
			local restore_mode = helpers.stub(vim.api, {
				nvim_get_mode = function()
					return { mode = "i", blocking = false }
				end,
			})
			dashboard.open()
			restore_mode()
			started = 0
			press("q")
			vim.cmd.startinsert = nil
			assert.equals(1, started)
			assert.equals(origin_win, vim.api.nvim_get_current_win())
			assert.same({ 2, 4 }, vim.api.nvim_win_get_cursor(0))
		end)

		it("does not start insert mode when it was opened from normal mode", function()
			local started = 0
			vim.cmd.startinsert = function()
				started = started + 1
			end
			dashboard.open()
			press("q")
			vim.cmd.startinsert = nil
			assert.equals(0, started)
		end)

		it("closes the floats when the tab is closed some other way", function()
			dashboard.open()
			answer_all()
			vim.cmd("tabclose")
			helpers.wait_for(function()
				return dashboard._state() == nil
			end)
			assert.same({}, floats_in_dashboard())
		end)

		it("leaves the focus alone when closed from another tab", function()
			dashboard.open()
			vim.cmd("tabprevious")
			local before = vim.api.nvim_get_current_win()
			dashboard.close()
			assert.equals(before, vim.api.nvim_get_current_win())
			assert.is_nil(dashboard._state())
		end)
	end)

	describe("preview", function()
		it("shows the PR under the cursor once fetched", function()
			dashboard.open()
			answer_all()
			helpers.wait_for(function()
				return #preview_fetches == 1
			end)
			assert.equals(10, preview_fetches[1].number)
			assert.same({ "Loading acme/api#10…" }, preview_lines())
			preview_fetches[1].cb(helpers.pr({ title = "Fix login flow", number = 10 }), nil)
			assert.is_truthy(table.concat(preview_lines(), "\n"):find("Fix login flow", 1, true))
		end)

		it("follows the cursor to another section, and serves a seen PR from memory", function()
			dashboard.open()
			answer_all()
			helpers.wait_for(function()
				return #preview_fetches == 1
			end)
			preview_fetches[1].cb(helpers.pr({ title = "First one", number = 10 }), nil)
			press("<C-j>")
			helpers.wait_for(function()
				return #preview_fetches == 2
			end)
			assert.equals(11, preview_fetches[2].number)
			preview_fetches[2].cb(helpers.pr({ title = "Second one", number = 11 }), nil)
			assert.is_truthy(table.concat(preview_lines(), "\n"):find("Second one", 1, true))
			press("<C-k>")
			helpers.wait_for(function()
				return table.concat(preview_lines(), "\n"):find("First one", 1, true) ~= nil
			end)
			assert.equals(2, #preview_fetches)
		end)

		it("follows the cursor inside a section", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12, { created_at = "2026-12-03T00:00:00Z" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			press("j")
			helpers.wait_for(function()
				return preview_fetches[#preview_fetches] and preview_fetches[#preview_fetches].number == 12
			end)
			assert.equals(12, preview_fetches[#preview_fetches].number)
		end)

		it("ignores the answer for a PR the cursor has left", function()
			dashboard.open()
			answer_all()
			helpers.wait_for(function()
				return #preview_fetches == 1
			end)
			press("<C-j>")
			helpers.wait_for(function()
				return #preview_fetches == 2
			end)
			preview_fetches[1].cb(helpers.pr({ title = "Late", number = 10 }), nil)
			assert.is_nil(table.concat(preview_lines(), "\n"):find("Late", 1, true))
		end)

		it("shows a fetch error in the preview, not as a crash", function()
			dashboard.open()
			answer_all()
			helpers.wait_for(function()
				return #preview_fetches == 1
			end)
			preview_fetches[1].cb(nil, { category = "gh", message = "rate limited" })
			assert.same({ "acme/api#10: rate limited" }, preview_lines())
		end)

		it("is not focusable, so navigation never lands in it", function()
			dashboard.open()
			assert.is_false(vim.api.nvim_win_get_config(state().preview_win).focusable)
		end)
	end)

	describe("menu", function()
		local menus, restore_honcho

		before_each(function()
			menus = {}
			restore_honcho = helpers.stub(require("honcho"), {
				menu = function(title, items, opts)
					table.insert(menus, { title = title, items = items, opts = opts })
				end,
			})
		end)

		after_each(function()
			restore_honcho()
		end)

		local function labels(items)
			return vim.tbl_map(function(item)
				return item.label
			end, items)
		end

		it("opens on <CR> with the actions of the PR under the cursor", function()
			dashboard.open()
			answer_all()
			press("<CR>")
			assert.equals("acme/api#10", menus[1].title)
			assert.same(
				{ "Open in PR buffer", "Open in browser", "Copy URL", "Checkout branch" },
				labels(menus[1].items)
			)
			assert.equals("fix-login", menus[1].items[4].desc)
		end)

		it("leaves the window, cursor and mode where they were", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			press("<CR>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(0))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("offers to re-request a reviewer on my PR only", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, { reviewers = { { login = "alice", state = "CHANGES_REQUESTED" } } }),
				},
			})
			answer("others", {
				requested = {
					numbered(20, { author = "bob", reviewers = { { login = "alice", state = "APPROVED" } } }),
				},
				reviewed = {},
			})
			answer("mentions", { mentions = {} })
			press("<CR>")
			assert.is_truthy(vim.tbl_contains(labels(menus[1].items), "Re-request review"))
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("<CR>")
			assert.is_false(vim.tbl_contains(labels(menus[2].items), "Re-request review"))
		end)

		it("does nothing on a loading line", function()
			dashboard.open()
			press("<CR>")
			assert.same({}, menus)
		end)

		it("has an action for every id of the config, and none more", function()
			local ids = vim.tbl_keys(dashboard.ACTIONS)
			table.sort(ids)
			local accepted = vim.deepcopy(require("prs.config").DASHBOARD_ACTIONS)
			table.sort(accepted)
			assert.same(accepted, ids)
		end)

		it("opens the PR buffer in a split beside the dashboard, then reuses it", function()
			local view = require("prs.view")
			local opened = {}
			local restore_view = helpers.stub(view, {
				open = function(repo, number, opts)
					table.insert(opened, { repo = repo, number = number, opts = opts })
				end,
				session = function()
					return nil
				end,
			})
			dashboard.open()
			answer_all()
			dashboard.run("view")
			restore_view()
			assert.equals(10, opened[1].number)
			assert.equals(state().host_win, opened[1].opts.win)
			assert.is_true(opened[1].opts.split)
		end)

		it("opens the PR buffer in the window of the previous one", function()
			local view = require("prs.view")
			local opened = {}
			dashboard.open()
			answer_all()
			vim.cmd("vsplit")
			local beside = vim.api.nvim_get_current_win()
			vim.api.nvim_set_current_win(state().wins.to_act)
			local restore_view = helpers.stub(view, {
				open = function(_, _, opts)
					table.insert(opened, opts)
				end,
				session = function(buf)
					return buf == vim.api.nvim_win_get_buf(beside) and {} or nil
				end,
			})
			dashboard.run("view")
			restore_view()
			assert.equals(beside, opened[1].win)
			assert.is_false(opened[1].split)
		end)

		it("copies the URL and opens the browser", function()
			dashboard.open()
			answer_all()
			dashboard.run("url")
			assert.equals("https://github.com/acme/api/pull/10", vim.fn.getreg("+"))
			local opened
			local restore = helpers.stub(vim.ui, {
				open = function(url)
					opened = url
				end,
			})
			dashboard.run("browser")
			restore()
			assert.equals("https://github.com/acme/api/pull/10", opened)
		end)

		it("checks the branch out through the PR actions", function()
			local checked
			local restore = helpers.stub(require("prs.files"), {
				checkout = function(pr)
					checked = pr
				end,
			})
			dashboard.open()
			answer_all()
			dashboard.run("checkout")
			restore()
			assert.same({ repo = "acme/api", number = 10, head = "fix-login" }, checked)
		end)

		it("re-requests the only reviewer without asking", function()
			local requested
			local restore = helpers.stub(pr_api, {
				request_review = function(repo, number, login, cb)
					requested = { repo, number, login }
					cb(true, nil)
				end,
			})
			dashboard.open()
			answer("mine", { mine = { numbered(11, { reviewers = { { login = "alice", state = "COMMENTED" } } }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			dashboard.run("rerequest")
			restore()
			assert.same({ "acme/api", 11, "alice" }, requested)
		end)

		it("asks which reviewer when there are several", function()
			local choices
			local restore = helpers.stub(require("honcho"), {
				choose = function(_, list)
					choices = list
				end,
			})
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, {
						reviewers = { { login = "alice", state = "COMMENTED" }, { login = "bob", state = "APPROVED" } },
					}),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			dashboard.run("rerequest")
			restore()
			assert.same(
				{ "@alice", "@bob" },
				vim.tbl_map(function(choice)
					return choice.label
				end, choices)
			)
		end)

		it("says so when there is no PR under the cursor", function()
			local notes, restore_notes = helpers.capture_notifications()
			dashboard.open()
			dashboard.run("url")
			restore_notes()
			assert.equals("no PR under the cursor", notes[1].message)
		end)
	end)

	describe("real menu", function()
		before_each(function()
			helpers.snacks()
		end)

		after_each(function()
			helpers.close_pickers()
		end)

		local function open_menu_on_second_row()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			press("<CR>")
			return assert(helpers.picker())
		end

		it("gives the section, its cursor and the normal mode back when cancelled", function()
			local picker = open_menu_on_second_row()
			local win = state().wins.waiting_review
			picker:close()
			vim.wait(100)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("gives them back after an action ran too", function()
			local picker = open_menu_on_second_row()
			local win = state().wins.waiting_review
			helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, "Copy URL")
			helpers.picker_action(picker, "confirm")
			vim.wait(100)
			assert.equals("https://github.com/acme/api/pull/12", vim.fn.getreg("+"))
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)
	end)

	describe("keys", function()
		it("maps the actions the user binds, in the dashboard buffers only", function()
			helpers.setup({ dashboard = { keys = { url = "gy" } } })
			dashboard.open()
			answer_all()
			local map = vim.fn.maparg("gy", "n", false, true)
			assert.equals(1, map.buffer)
			assert.equals(0, #vim.tbl_filter(function(m)
				return m.lhs == "gy"
			end, vim.api.nvim_get_keymap("n")))
			press("gy")
			assert.equals("https://github.com/acme/api/pull/10", vim.fn.getreg("+"))
		end)

		it("defines a <Plug> mapping per action, and no default key for any of them", function()
			vim.g.loaded_prs = nil
			vim.cmd("runtime plugin/prs.lua")
			for _, action in ipairs(require("prs.config").DASHBOARD_ACTIONS) do
				assert.is_truthy(vim.fn.maparg("<Plug>(prs-dashboard-" .. action .. ")", "n") ~= "")
			end
			dashboard.open()
			local keys = {}
			for _, map in ipairs(vim.api.nvim_buf_get_keymap(state().bufs.to_act, "n")) do
				keys[map.lhs] = true
			end
			assert.is_nil(keys.gy)
			assert.is_true(keys["<CR>"] and keys.K and keys.R and keys.q and keys.go)
		end)

		it("warns about an unknown action in dashboard.keys", function()
			local notes, restore_notes = helpers.capture_notifications()
			helpers.setup({ dashboard = { keys = { nope = "gz" } } })
			restore_notes()
			assert.is_truthy(notes[1].message:find("nope", 1, true))
			assert.same({}, require("prs.config").options.dashboard.keys)
		end)
	end)

	describe("help", function()
		it("opens a centered float on ?, and gives the focus and cursor back on q", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			local win = vim.api.nvim_get_current_win()
			press("?")
			local help = vim.api.nvim_get_current_win()
			assert.are_not.equal(win, help)
			assert.equals("editor", vim.api.nvim_win_get_config(help).relative)
			press("q")
			assert.is_false(vim.api.nvim_win_is_valid(help))
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.is_not_nil(dashboard._state())
		end)
	end)

	describe("layout", function()
		it("narrows the floats when a PR buffer opens beside the dashboard", function()
			dashboard.open()
			answer_all()
			local before = vim.api.nvim_win_get_width(state().wins.to_act)
			vim.cmd("rightbelow vsplit")
			vim.api.nvim_exec_autocmds("WinResized", {})
			helpers.wait_for(function()
				return vim.api.nvim_win_get_width(state().wins.to_act) < before
			end)
			assert.is_true(vim.api.nvim_win_get_width(state().wins.to_act) < before)
			assert.equals(
				vim.api.nvim_win_get_width(state().host_win),
				vim.api.nvim_win_get_width(state().preview_win) + 2
			)
		end)

		it("shows every section even in a small window by dropping what cannot fit", function()
			vim.o.lines = 14
			dashboard.open()
			assert.is_not_nil(state().wins.to_act)
			assert.is_true(vim.api.nvim_win_is_valid(state().wins.to_act))
		end)
	end)

	describe("format_row", function()
		local style = require("prs.style")
		local now = os.time({ year = 2026, month = 12, day = 3, hour = 12 })

		it("fills the width exactly, with the right part last", function()
			local row = dashboard.format_row(inbox_pr({ ci = "success", open_threads = 3 }), 60, now)
			assert.equals(60, vim.fn.strdisplaywidth(row.text))
			assert.is_truthy(row.text:find("api#1 Fix login", 1, true))
			assert.is_truthy(row.text:find("✓%s+" .. style.THREAD_COUNT_ICON .. "3%s+2d$"))
		end)

		it("cuts a long title but keeps the CI, threads and age", function()
			local row = dashboard.format_row(
				inbox_pr({ title = string.rep("long ", 30), ci = "failure", open_threads = 12 }),
				50,
				now
			)
			assert.equals(50, vim.fn.strdisplaywidth(row.text))
			assert.is_truthy(row.text:find("…", 1, true))
			assert.is_truthy(row.text:find("✗%s+" .. style.THREAD_COUNT_ICON .. "12%s+2d$"))
		end)

		it("shows no CI mark and no threads when there are none", function()
			local row = dashboard.format_row(inbox_pr(), 40, now)
			assert.is_nil(row.text:find(style.THREAD_COUNT_ICON, 1, true))
			assert.is_nil(row.text:find("[✓✗●]"))
		end)

		it("keeps every highlight inside the text", function()
			local row = dashboard.format_row(inbox_pr({ ci = "pending", open_threads = 1 }), 45, now)
			for _, span in ipairs(row.spans) do
				assert.is_true(span[1] >= 0 and span[1] <= span[2] and span[2] <= #row.text)
			end
		end)

		it("survives a width smaller than the right part", function()
			local row = dashboard.format_row(inbox_pr({ ci = "success", open_threads = 1 }), 5, now)
			assert.is_string(row.text)
		end)
	end)
end)
