local dashboard = require("prs.dashboard")
local helpers = require("tests.helpers")
local inbox = require("prs.inbox")
local layout = require("prs.dashboard_rows")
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

---The rendering of the current window (else the first one), with the data of the buffer.
---@return PrsDashboardView|PrsDashboardState
local function state()
	return helpers.dashboard_state(assert(dashboard._state()), assert(dashboard._view()))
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

---The virtual lines drawn above the rows of a section, by row.
---@param id string
---@return table<integer, table[]> chunks of the first line above each row
local function virt_lines_above(id)
	local above = {}
	for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs[id], -1, 0, -1, { details = true })) do
		if mark[4].virt_lines and mark[4].virt_lines_above then
			above[mark[2] + 1] = mark[4].virt_lines[1]
		end
	end
	return above
end

---Every virtual line above the rows of a section, by row.
---@param id string
---@return table<integer, table[][]>
local function all_virt_lines(id)
	local above = {}
	for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs[id], -1, 0, -1, { details = true })) do
		if mark[4].virt_lines and mark[4].virt_lines_above then
			above[mark[2] + 1] = mark[4].virt_lines
		end
	end
	return above
end

---@return string left the scope, at the left of the header
---@return string right the totals and the hint, as virtual text
local function header()
	local buf = state().host_buf
	local mark = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })[1]
	local chunks = vim.tbl_map(function(chunk)
		return chunk[1]
	end, mark[4].virt_text)
	return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], table.concat(chunks)
end

---@return string[]
local function preview_lines()
	return vim.api.nvim_buf_get_lines(state().preview_buf, 0, -1, false)
end

---@param keys string
local function press(keys)
	vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function copied()
	return vim.fn.getreg("+")
end

---Picks `label` in the open copy menu and confirms it.
---@param label string
local function confirm_copy(label)
	local picker = assert(helpers.picker())
	helpers.pick_item(picker, function(item)
		return item.text
	end, label)
	helpers.picker_action(picker, "confirm")
	vim.wait(100)
end

describe("dashboard", function()
	local restores, deliver, fetches, preview_fetches, old_size, notified, seen_file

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
		_G.prs_test_clipboard.reset()
		inbox._reset()
		seen_file = vim.fn.tempname()
		require("prs.seen").file = function()
			return seen_file
		end
		require("prs.seen")._reset()
		notified = nil
		local _, restore_notify = helpers.capture_notifications()
		old_size = { vim.o.lines, vim.o.columns }
		vim.o.lines, vim.o.columns = 50, 140
		fetches, preview_fetches = {}, {}
		dashboard.PREVIEW_DELAY_MS = 0
		dashboard.REFRESH_DEBOUNCE_MS = 0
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
		vim.fn.delete(seen_file)
		if tab_count() > 1 then
			vim.cmd("tabonly")
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
		vim.o.lines, vim.o.columns = old_size[1], old_size[2]
	end)

	describe("look, as before the move to legolar", function()
		it("maps only the border and the title in the section windows: the float background stays", function()
			dashboard.open()
			answer_all()
			local focused = vim.api.nvim_get_current_win()
			local other
			for _, win in pairs(state().wins) do
				if win ~= focused then
					other = win
				end
			end
			assert.equals(
				"FloatBorder:PrsDashboardBorderActive,FloatTitle:PrsDashboardBorderActive",
				vim.wo[focused].winhighlight
			)
			assert.equals("FloatBorder:PrsDashboardBorder,FloatTitle:PrsDashboardBorder", vim.wo[other].winhighlight)
			for id, label in pairs(state().labels) do
				if vim.startswith(id, "group:") or vim.startswith(id, "column:") then
					assert.equals("NormalFloat:Normal", vim.wo[label.win].winhighlight)
				end
			end
		end)

		it("draws the preview border with the default float highlights", function()
			dashboard.open()
			answer_all()
			assert.is_not_nil(state().preview_win)
			assert.equals("", vim.wo[state().preview_win].winhighlight)
			vim.api.nvim_set_current_win(state().wins.to_act)
			assert.equals("", vim.wo[state().preview_win].winhighlight)
		end)

		it("writes the header as the scope on the left, the totals and the hint on the right, and keeps it", function()
			dashboard.open()
			answer_all()
			local left, right = header()
			assert.equals(" all of GitHub", left)
			assert.is_truthy(right:find("R refresh · ? help ", 1, true))
			assert.is_truthy(right:find("updated just now · ", 1, true))
			local mark = vim.api.nvim_buf_get_extmarks(state().host_buf, -1, 0, -1, { details = true })[1]
			assert.equals("right_align", mark[4].virt_text_pos)
			assert.equals("Title", mark[4].hl_group)
			assert.equals(1, vim.api.nvim_buf_line_count(state().host_buf))
			vim.o.columns = 100
			dashboard._sync()
			local again_left, again_right = header()
			assert.equals(left, again_left)
			assert.equals(right, again_right)
			assert.equals(1, vim.api.nvim_buf_line_count(state().host_buf))
		end)
	end)

	describe("opening", function()
		it("opens in the current window, with a loading line in every section", function()
			local tabs, win = tab_count(), vim.api.nvim_get_current_win()
			dashboard.open()
			assert.equals(tabs, tab_count())
			assert.equals(win, state().host_win)
			assert.equals(dashboard.NAME, vim.fn.bufname(state().host_buf))
			assert.equals(1, #fetches)
			for _, section in ipairs(inbox.SECTIONS) do
				assert.same({ "Loading…" }, section_lines(section.id))
				assert.is_truthy(section_title(section.id):find(section.title, 1, true))
			end
			assert.is_truthy(select(2, header()):find("loading", 1, true))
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
			assert.equals(" Review requested (1) ", section_title("to_review"))
		end)

		it("writes the repo, number, title, CI, threads and age of each row", function()
			dashboard.open()
			answer_all()
			local line = section_lines("to_act")[1]
			assert.is_truthy(line:find("PR 10", 1, true))
			assert.is_nil(line:find("#10", 1, true))
			assert.is_truthy(line:find("✗", 1, true))
			assert.is_truthy(line:find(require("prs.style").THREAD_COUNT_ICON .. "2", 1, true))
			assert.is_truthy(section_lines("to_review")[1]:find("PR 20", 1, true))
		end)

		it("draws a faint line between the rows of a section, not after the last, and makes room for it", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(10, { review_decision = "REVIEW_REQUIRED" }),
					numbered(11, { review_decision = "REVIEW_REQUIRED" }),
					numbered(12, { review_decision = "REVIEW_REQUIRED" }),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local above = virt_lines_above("waiting_review")
			assert.equals(3, vim.tbl_count(above))
			assert.equals("PrsDashboardRule", above[1][2][2])
			assert.equals("PrsDashboardRule", above[2][1][2])
			assert.equals("PrsDashboardRule", above[3][1][2])
			assert.equals(6, vim.api.nvim_win_get_height(state().wins.waiting_review))
			assert.is_false(vim.api.nvim_get_hl(0, { name = "PrsDashboardRule", link = false }).italic == true)
		end)

		it("puts a repo header above the first PR of each repo and groups the rows by repo", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, { review_decision = "REVIEW_REQUIRED", created_at = "2026-12-01T00:00:00Z" }),
					numbered(12, {
						review_decision = "REVIEW_REQUIRED",
						repo = "acme/web",
						created_at = "2026-12-02T00:00:00Z",
					}),
					numbered(13, { review_decision = "REVIEW_REQUIRED", created_at = "2026-12-03T00:00:00Z" }),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local above = virt_lines_above("waiting_review")
			assert.equals("api (2) ", above[1][1][1])
			assert.equals("PrsDashboardRepo", above[1][1][2])
			assert.equals("PrsDashboardRule", above[2][1][2])
			assert.same({ "", "Normal" }, above[3][1])
			assert.equals("web (1) ", all_virt_lines("waiting_review")[3][2][1][1])
			assert.equals("PrsDashboardRepo", all_virt_lines("waiting_review")[3][2][1][2])
			assert.is_nil(above[4])
			assert.same(
				{ 11, 13, 12 },
				vim.tbl_map(function(pr)
					return pr.number
				end, state().shown.waiting_review)
			)
			assert.is_truthy(section_lines("waiting_review")[3]:find("PR 12", 1, true))
			assert.is_nil(section_lines("waiting_review")[3]:find("web", 1, true))
		end)

		it("keeps pr_at_cursor on the PR of the row after the regrouping", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, { review_decision = "REVIEW_REQUIRED", created_at = "2026-12-01T00:00:00Z" }),
					numbered(12, {
						review_decision = "REVIEW_REQUIRED",
						repo = "acme/web",
						created_at = "2026-12-02T00:00:00Z",
					}),
					numbered(13, { review_decision = "REVIEW_REQUIRED", created_at = "2026-12-03T00:00:00Z" }),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("jj")
			assert.equals(3, vim.api.nvim_win_get_cursor(0)[1])
			assert.equals(12, dashboard.pr_at_cursor().number)
			press("k")
			assert.equals(13, dashboard.pr_at_cursor().number)
		end)

		it("counts every virtual line in the wanted height of a section", function()
			dashboard.open()
			answer("mine", { mine = {} })
			answer("others", {
				requested = {
					numbered(20, { author = "alice" }),
					numbered(21, { author = "alice", repo = "acme/web" }),
				},
				reviewed = {},
			})
			answer("mentions", { mentions = {} })
			assert.equals(2 + 3 + 2, vim.api.nvim_win_get_height(state().wins.to_review) + 2)
		end)

		it("shows how many rows a short section cuts off, under the last row that fits", function()
			vim.o.lines = 16
			dashboard.open()
			local requested = {}
			for i = 1, 20 do
				table.insert(requested, numbered(100 + i, { author = "alice" }))
			end
			answer("mine", { mine = {} })
			answer("others", { requested = requested, reviewed = {} })
			answer("mentions", { mentions = {} })
			local height = vim.api.nvim_win_get_height(state().wins.to_review)
			local hidden, shown = require("legolar.fit").overflow(
				layout.plan(vim.tbl_map(function(pr)
					return { repo = pr.repo, old = false }
				end, state().shown.to_review)),
				height,
				"line"
			)
			assert.is_true(hidden > 0)
			local footer
			for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs.to_review, -1, 0, -1, { details = true })) do
				local lines = mark[4].virt_lines
				if lines and not mark[4].virt_lines_above then
					footer = { row = mark[2], text = lines[1][1][1] }
				end
			end
			assert.same({ row = shown - 1, text = string.format(" +%d more", hidden) }, footer)
		end)

		it("shows no footer when every row fits", function()
			dashboard.open()
			answer_all()
			for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs.to_act, -1, 0, -1, { details = true })) do
				assert.is_nil(mark[4].virt_lines and not mark[4].virt_lines_above and true or nil)
			end
		end)

		it("shows the whole list, the repo header above the first PR included", function()
			dashboard.open()
			answer_all()
			local win = state().wins.to_act
			local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
			assert.equals(1, view.topline)
			assert.is_true(view.topfill >= 1)
			assert.equals(vim.api.nvim_win_text_height(win, {}).all, vim.api.nvim_win_get_height(win))
		end)

		it("colors the borders of the sections, the focused one apart", function()
			dashboard.open()
			answer_all()
			local focused = vim.api.nvim_get_current_win()
			for _, win in pairs(state().wins) do
				local expected = win == focused and "PrsDashboardBorderActive" or "PrsDashboardBorder"
				assert.is_truthy(
					vim.wo[win].winhighlight:find("FloatBorder:" .. expected, 1, true),
					vim.wo[win].winhighlight
				)
			end
		end)

		it("carries the totals in the header", function()
			dashboard.open()
			answer_all()
			local _, right = header()
			assert.is_truthy(right:find("1 to act · 1 to review", 1, true))
			assert.is_truthy(right:find("R refresh", 1, true))
		end)

		it("shows the scope at the left of the header", function()
			dashboard.open()
			assert.equals(" all of GitHub", (header()))
			require("prs.config").setup({ dashboard = { scope = { orgs = { "betakorn" }, repos = { "a/b" } } } })
			dashboard.refresh()
			assert.equals(" betakorn, a/b", (header()))
		end)

		it("says so when nothing waits for you", function()
			dashboard.open()
			answer("mine", { mine = {} })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.is_truthy(select(2, header()):find("nothing waiting", 1, true))
			assert.is_nil(state().wins.to_act)
		end)

		it("shows the sections of a request while another still loads", function()
			dashboard.open()
			answer("mine", { mine = { numbered(10, { review_decision = "CHANGES_REQUESTED" }) } })
			assert.is_truthy(section_lines("to_act")[1]:find("PR 10", 1, true))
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
			assert.is_truthy(section_lines("to_review")[1]:find("PR 20", 1, true))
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

	describe("custom sections", function()
		local team =
			{ name = "Team PRs", query = 'is:pr (repo:a/b OR repo:c/d) "x"', column = "others", group = "wait" }

		before_each(function()
			require("prs.config").setup({ dashboard = { sections = { team } } })
		end)

		it("shows a loading line, then the PRs of its own request, with the same rows", function()
			dashboard.open()
			assert.same({ "Loading…" }, section_lines("custom_1"))
			assert.is_truthy(section_title("custom_1"):find("Team PRs", 1, true))
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			assert.is_truthy(section_lines("custom_1")[1]:find("PR 30", 1, true))
			assert.equals(" Team PRs (1) ", section_title("custom_1"))
		end)

		it("opens folded with `folded = true`, and open without it", function()
			dashboard.open()
			assert.is_nil(state().folds.sections.custom_1)
			dashboard.close()
			require("prs.config").setup({ dashboard = { sections = { vim.tbl_extend("force", team, { folded = true }) } } })
			dashboard.open()
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			assert.is_true(state().folds.sections.custom_1)
			assert.is_nil(state().wins.custom_1)
			local label = assert(state().labels["collapsed:custom_1"])
			assert.is_truthy(vim.api.nvim_buf_get_lines(label.buf, 0, 1, false)[1]:find("▸ Team PRs (1)", 1, true))
		end)

		it("comes after the built-in sections of its column and group, and before the next group", function()
			dashboard.open()
			answer_all()
			answer("others", {
				requested = {},
				reviewed = {
					numbered(21, {
						author = "alice",
						reviews = { { login = ME, state = "CHANGES_REQUESTED", oid = "head2" } },
						head_oid = "head2",
					}),
				},
			})
			answer("mentions", { mentions = { numbered(22, { author = "alice" }) } })
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			local order = vim.tbl_map(function(rect)
				return rect.id
			end, state().rects)
			local function at(id)
				return vim.tbl_contains(order, id) and vim.fn.index(order, id) or nil
			end
			assert.is_true(at("waiting_author") < at("custom_1"))
			assert.is_true(at("custom_1") < at("mentioned"))
		end)

		it("keeps the PRs of a built-in section too", function()
			dashboard.open()
			answer_all()
			local duplicate =
				numbered(20, { author = "alice", repo = "acme/web", url = "https://github.com/acme/web/pull/20" })
			answer("custom_1", { custom_1 = { duplicate } })
			assert.is_truthy(section_lines("to_review")[1]:find("PR 20", 1, true))
			assert.is_truthy(section_lines("custom_1")[1]:find("PR 20", 1, true))
		end)

		it("breaks only its own section when its request fails", function()
			dashboard.open()
			answer_all()
			answer("custom_1", nil, { category = "GraphQL Error", message = "Could not parse the search" })
			assert.same({ "Could not parse the search" }, section_lines("custom_1"))
			assert.is_truthy(section_title("custom_1"):find("error", 1, true))
			assert.is_truthy(section_lines("to_act")[1]:find("PR 10", 1, true))
		end)

		it("is hidden when it is empty", function()
			dashboard.open()
			answer_all()
			answer("custom_1", { custom_1 = {} })
			assert.is_nil(state().wins.custom_1)
		end)

		it("sorts oldest first and puts the age step before the first PR under a week old", function()
			dashboard.open()
			local fresh = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 86400)
			local old = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 20 * 86400)
			answer_all()
			answer("custom_1", {
				custom_1 = {
					numbered(31, { author = "bob", created_at = fresh }),
					numbered(32, { author = "bob", created_at = old }),
					numbered(33, { author = "bob", created_at = old, title = "later" }),
					numbered(34, { author = "bob", created_at = fresh }),
				},
			})
			assert.same(
				{ 32, 33, 31, 34 },
				vim.tbl_map(function(pr)
					return pr.number
				end, state().shown.custom_1)
			)
			local above = virt_lines_above("custom_1")
			assert.equals("PrsDashboardRule", above[2][1][2])
			assert.equals("newer than a week", vim.trim(above[3][1][1]))
			assert.equals(1, #above[3])
			assert.equals("PrsDashboardRule", above[4][1][2])
			assert.equals(vim.api.nvim_win_get_width(state().wins.custom_1), vim.fn.strdisplaywidth(above[3][1][1]))
		end)

		it("keeps the branch of a stack going through the age step, at the tree column", function()
			dashboard.open()
			local fresh = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 86400)
			local old = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 20 * 86400)
			answer_all()
			answer("custom_1", {
				custom_1 = {
					numbered(51, { author = "bob", created_at = old, head = "a", base = "main" }),
					numbered(52, { author = "bob", created_at = fresh, head = "b", base = "a" }),
					numbered(53, { author = "bob", created_at = fresh, head = "c", base = "b" }),
				},
			})
			local above = virt_lines_above("custom_1")
			local lines = all_virt_lines("custom_1")
			assert.is_truthy(vim.api.nvim_buf_get_lines(state().bufs.custom_1, 1, 2, false)[1]:find("└─", 1, true))
			assert.equals("│", above[2][1][1])
			assert.equals("PrsDashboardRule", above[2][1][2])
			assert.equals("newer than a week", vim.trim(above[2][2][1]))
			assert.equals(1, #lines[2])
			local width = vim.api.nvim_win_get_width(state().wins.custom_1)
			assert.equals(width, vim.fn.strdisplaywidth(above[2][1][1] .. above[2][2][1]))
		end)

		it("shows no group title of its own, and the built-in sections keep theirs", function()
			dashboard.open()
			answer_all()
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			assert.is_nil(state().labels["group:custom_1"])
			assert.is_truthy(state().labels["group:to_review"])
		end)

		it("asks for one more request per custom section on refresh", function()
			dashboard.open()
			assert.same({ "mine", "others", "mentions", "custom_1" }, inbox.requests())
			assert.equals("loading", state().sources.custom_1.status)
		end)
	end)

	describe("titles", function()
		---@param id string
		---@return string
		local function label(id)
			local entry = assert(state().labels[id], "no label " .. id)
			return vim.api.nvim_buf_get_lines(entry.buf, 0, -1, false)[1]
		end

		it("draws the column titles and the group titles of the visible sections", function()
			dashboard.open()
			answer_all()
			assert.equals(" My PRs", label("column:to_act"))
			assert.equals(" Others' PRs", label("column:to_review"))
			assert.is_truthy(label("group:to_act"):find("^ To do ─"))
			assert.is_truthy(label("group:waiting_review"):find("^ Waiting ─"))
			assert.is_truthy(label("group:drafts"):find("^ The rest ─"))
			assert.is_truthy(label("group:to_review"):find("^ To do ─"))
		end)

		it("shows no title for an empty group", function()
			dashboard.open()
			answer_all()
			assert.is_nil(state().labels["group:waiting_author"])
			assert.is_nil(state().labels["group:mentioned"])
			assert.is_nil(state().labels["column:ready"])
		end)

		it("is made of floats nothing can enter, and leaves the focus where it was", function()
			dashboard.open()
			local before = vim.api.nvim_get_current_win()
			answer_all()
			assert.equals(before, vim.api.nvim_get_current_win())
			for _, entry in pairs(state().labels) do
				assert.is_false(vim.api.nvim_win_get_config(entry.win).focusable)
			end
		end)

		it("sits on the row above its section, in the section's column", function()
			dashboard.open()
			answer_all()
			local rect = vim.iter(state().rects):find(function(r)
				return r.id == "to_act"
			end)
			local config = vim.api.nvim_win_get_config(state().labels["group:to_act"].win)
			assert.same({ rect.row - 1, rect.col }, { config.row, config.col })
			local column = vim.api.nvim_win_get_config(state().labels["column:to_act"].win)
			assert.equals(rect.row - 2, column.row)
		end)

		it("goes away with the dashboard", function()
			dashboard.open()
			answer_all()
			local wins = vim.tbl_map(function(entry)
				return entry.win
			end, vim.tbl_values(state().labels))
			dashboard.close()
			for _, win in ipairs(wins) do
				assert.is_false(vim.api.nvim_win_is_valid(win))
			end
		end)

		it("keeps the cursor on the PRs only: j goes from PR to PR", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, { review_decision = "REVIEW_REQUIRED" }),
					numbered(12, { review_decision = "REVIEW_REQUIRED", repo = "acme/web" }),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			assert.equals(2, vim.api.nvim_buf_line_count(state().bufs.waiting_review))
			press("j")
			assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
			assert.equals(12, dashboard.pr_at_cursor().number)
		end)
	end)

	describe("one column", function()
		before_each(function()
			vim.o.columns = 100
		end)

		it("stacks the columns under dashboard.stack_below, My PRs first, full width", function()
			dashboard.open()
			answer_all()
			local rects = {}
			for _, rect in ipairs(state().rects) do
				rects[rect.id] = rect
			end
			assert.is_true(state().stacked)
			assert.equals(0, rects.to_act.col)
			assert.equals(0, rects.to_review.col)
			assert.equals(rects.to_act.width, rects.to_review.width)
			assert.is_true(rects.to_review.row > rects.drafts.row)
			assert.is_truthy(
				vim.api.nvim_buf_get_lines(state().labels["column:to_review"].buf, 0, -1, false)[1]:find("Others")
			)
		end)

		it("moves with <C-j> and <C-k> through the visual order", function()
			dashboard.open()
			answer_all()
			vim.api.nvim_set_current_win(state().wins.to_act)
			local visited = { state().last_section }
			for _ = 1, 4 do
				dashboard.move("j")
				table.insert(visited, select(2, dashboard.pr_at_cursor()))
			end
			assert.same({ "to_act", "waiting_review", "drafts", "to_review", "to_review" }, {
				visited[1] or "to_act",
				visited[2],
				visited[3],
				visited[4],
				visited[5],
			})
			dashboard.move("k")
			assert.equals(state().wins.drafts, vim.api.nvim_get_current_win())
		end)

		it("draws two columns again on a wide window, and stays stacked 2 columns past the breakpoint", function()
			require("prs.config").setup({ dashboard = { stack_below = 100 } })
			dashboard.open()
			answer_all()
			assert.is_false(state().stacked)
			vim.o.columns = 99
			dashboard._sync()
			assert.is_true(state().stacked)
			vim.o.columns = 101
			dashboard._sync()
			assert.is_true(state().stacked)
			vim.o.columns = 102
			dashboard._sync()
			assert.is_false(state().stacked)
		end)

		it("keeps the focus on the same section when the layout changes", function()
			dashboard.open()
			answer_all()
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.o.columns = 140
			dashboard._sync()
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
		end)
	end)

	describe("custom columns and folding", function()
		local sections = {
			{ name = "Bumps", query = "is:pr bumps", column = "bumps & ff cleans" },
			{ name = "FF", query = "is:pr ff", column = "bumps & ff cleans", group = "act" },
		}

		local function load_custom()
			dashboard.open()
			answer_all()
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			answer("custom_2", { custom_2 = { numbered(31, { author = "bob", ci = "failure" }) } })
		end

		---@return table<string, PrsRect>
		local function rects()
			local out = {}
			for _, rect in ipairs(state().rects) do
				out[rect.id] = rect
			end
			return out
		end

		---@param id string
		---@return string[]
		local function label_lines(id)
			return vim.api.nvim_buf_get_lines(state().labels[id].buf, 0, -1, false)
		end

		it("draws a column named by the config, titled with that exact name, after mine and others", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			local at = rects()
			assert.is_false(state().stacked)
			assert.is_true(at.to_act.col < at.to_review.col and at.to_review.col < at.custom_2.col)
			assert.equals(at.custom_1.col, at.custom_2.col)
			assert.is_true(at.custom_2.row < at.custom_1.row)
			assert.equals(70, at.custom_2.width)
			assert.same({ " bumps & ff cleans" }, label_lines("column:custom_2"))
			assert.is_nil(state().labels["column:custom_1"])
		end)

		it("gives a column of its own the border of the others", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			assert.equals(
				vim.api.nvim_win_get_config(state().wins.to_review).border[1],
				vim.api.nvim_win_get_config(state().wins.custom_2).border[1]
			)
			assert.equals(vim.wo[state().wins.to_review].winhighlight, vim.wo[state().wins.custom_2].winhighlight)
		end)

		it("stacks mine, others, then the custom columns when the open columns get too narrow", function()
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			local at = rects()
			assert.is_true(state().stacked)
			assert.is_true(at.drafts.row < at.to_review.row and at.to_review.row < at.custom_2.row)
		end)

		it("folds the column under the cursor to a strip with `=`, and the others share the width", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			local at = rects()
			assert.is_nil(state().wins.to_act)
			assert.is_true(state().folds.columns.mine)
			assert.is_true(vim.api.nvim_win_is_valid(state().labels["strip:mine"].win))
			assert.equals(10, vim.api.nvim_win_get_config(state().labels["strip:mine"].win).width)
			assert.equals(100, at.to_review.width)
			assert.equals(100, at.custom_2.width)
			assert.equals(10, at.to_review.col)
			local lines = label_lines("strip:mine")
			assert.is_truthy(lines[1]:find("▸ My PRs", 1, true))
			assert.is_truthy(lines[2]:find("3", 1, true))
		end)

		it("sizes the strip to the column name, never under folded_width", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections, layout = { folded_width = 14 } } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			assert.equals(14, vim.api.nvim_win_get_config(state().labels["strip:mine"].win).width)
		end)

		it("puts the focus in the nearest open column and keeps its cursor", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_review)
			vim.api.nvim_win_set_cursor(state().wins.to_review, { 1, 3 })
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			assert.same({ 1, 3 }, vim.api.nvim_win_get_cursor(state().wins.to_review))
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("-")
			assert.is_true(state().folds.columns.others)
			assert.equals(state().wins.custom_2, vim.api.nvim_get_current_win())
		end)

		it("lands on a folded strip without unfolding it, and goes on from there", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("<C-h>")
			local strip = state().labels["strip:mine"].win
			assert.equals(strip, vim.api.nvim_get_current_win())
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(strip))
			assert.is_true(state().folds.columns.mine)
			press("<C-l>")
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			assert.is_true(state().folds.columns.mine)
			press("<C-h>")
			press("<C-h>")
			assert.equals(strip, vim.api.nvim_get_current_win())
		end)

		it("crosses a folded column in the middle both ways, still folded", function()
			vim.o.columns = 260
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("-")
			local strip = state().labels["strip:others"].win
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("<C-l>")
			assert.equals(strip, vim.api.nvim_get_current_win())
			press("<C-l>")
			assert.equals(state().wins.custom_2, vim.api.nvim_get_current_win())
			press("<C-h>")
			assert.equals(strip, vim.api.nvim_get_current_win())
			press("<C-h>")
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
			assert.is_true(state().folds.columns.others)
		end)

		it("opens a collapsed column folded, and `=` opens it", function()
			vim.o.columns = 210
			require("prs.config").setup({
				dashboard = {
					columns = {
						{ id = "mine", sections = { "to_act" } },
						{ id = "others", collapsed = true, sections = { "to_review" } },
					},
				},
			})
			dashboard.open()
			answer_all()
			assert.is_true(state().folds.columns.others)
			assert.is_nil(state().folds.columns.mine)
			assert.is_not_nil(state().labels["strip:others"])
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("<C-l>")
			press("=")
			assert.is_nil(state().folds.columns.others)
			assert.is_nil(state().labels["strip:others"])
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
		end)

		it("keeps the first column open when every column is collapsed", function()
			vim.o.columns = 210
			require("prs.config").setup({
				dashboard = {
					columns = {
						{ id = "mine", collapsed = true, sections = { "to_act" } },
						{ id = "others", collapsed = true, sections = { "to_review" } },
					},
				},
			})
			dashboard.open()
			answer_all()
			assert.is_nil(state().folds.columns.mine)
			assert.is_true(state().folds.columns.others)
		end)

		it("draws the columns in the order written, with the title given", function()
			vim.o.columns = 210
			require("prs.config").setup({
				dashboard = {
					columns = {
						{ id = "others", title = "Theirs", sections = { "to_review" } },
						{ id = "mine", sections = { "to_act" } },
					},
				},
			})
			dashboard.open()
			answer_all()
			local at = rects()
			assert.is_true(at.to_review.col < at.to_act.col)
			assert.same({ " Theirs" }, label_lines("column:to_review"))
		end)

		it("unfolds a strip with `=` and focuses the first section of its column", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			press("<C-h>")
			press("=")
			assert.is_nil(state().folds.columns.mine)
			assert.is_nil(state().labels["strip:mine"])
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
		end)

		local function open_strip_menu()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			press("<C-h>")
			local strip = state().labels["strip:mine"].win
			assert.equals(strip, vim.api.nvim_get_current_win())
			press("<CR>")
			return strip, assert(helpers.picker())
		end

		it("gives the strip, its cursor and the normal mode back when its menu is cancelled", function()
			local strip, picker = open_strip_menu()
			picker:close()
			vim.wait(100)
			assert.equals(strip, vim.api.nvim_get_current_win())
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(strip))
			assert.equals("n", vim.api.nvim_get_mode().mode)
			assert.is_true(state().folds.columns.mine)
		end)

		it("gives the strip, its cursor and the normal mode back after a confirmed menu action", function()
			local strip, picker = open_strip_menu()
			local shown = state().preview_force
			helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, "Toggle the preview")
			helpers.picker_action(picker, "confirm")
			vim.wait(100)
			assert.not_equals(shown, state().preview_force)
			assert.equals(strip, state().labels["strip:mine"].win)
			assert.equals(strip, vim.api.nvim_get_current_win())
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(strip))
			assert.equals("n", vim.api.nvim_get_mode().mode)
			assert.is_true(state().folds.columns.mine)
		end)

		it("comes back to line 1 of a strip that is still folded after leaving it", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			press("<C-h>")
			local strip = state().labels["strip:mine"].win
			vim.api.nvim_win_set_cursor(strip, { 3, 0 })
			press("<C-l>")
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			press("<C-h>")
			assert.equals(strip, vim.api.nvim_get_current_win())
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(strip))
			assert.is_true(state().folds.columns.mine)
		end)

		it("offers Unfold the column, Isolate the column and the preview in the menu of a strip", function()
			vim.o.columns = 210
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			press("<C-h>")
			local view = vim.tbl_values(require("prs.dashboard")._state().host.views)[1]
			local labels = {}
			for _, item in ipairs(dashboard.strip_items(view, "mine")) do
				table.insert(labels, item.action and item.label or nil)
			end
			assert.same({ "Unfold the column", "Isolate the column", "Toggle the preview" }, labels)
			dashboard.strip_items(view, "mine")[4].action()
			assert.is_true(state().folds.columns.mine)
			dashboard.strip_items(view, "mine")[2].action()
			assert.is_nil(state().folds.columns.mine)
			dashboard.strip_items(view, "mine")[3].action()
			assert.is_nil(state().folds.columns.mine)
			assert.is_true(state().folds.columns.others)
		end)

		it("folds the sections of the column to one line each when stacked", function()
			vim.o.columns = 100
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			assert.is_true(state().stacked)
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("-")
			assert.is_nil(state().wins.to_review)
			assert.is_not_nil(state().labels["collapsed:to_review"])
			assert.is_not_nil(state().labels["collapsed:back_to_me"] or state().labels["empty:back_to_me"])
			assert.is_nil(state().labels["strip:others"])
			assert.is_true(vim.tbl_contains({ "to_act", "waiting_review", "drafts" }, select(2, dashboard.pr_at_cursor())))
			for _ = 1, 4 do
				dashboard.move("j")
			end
			assert.is_true(state().folds.columns.others)
			assert.is_nil(state().wins.to_review)
		end)

		it("does not fold the last open column", function()
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			assert.is_true(state().folds.columns.mine)
			vim.api.nvim_set_current_win(state().wins.to_review)
			press("-")
			assert.is_true(state().folds.columns.others)
			vim.api.nvim_set_current_win(state().wins.custom_2)
			press("-")
			assert.is_nil(state().folds.columns["bumps & ff cleans"])
		end)

		describe("levels", function()
			local function setup_wide()
				vim.o.columns = 260
				require("prs.config").setup({ dashboard = { sections = sections } })
				load_custom()
			end

			local function folded()
				return vim.tbl_keys(state().folds.columns)
			end

			it("walks folded -> open -> isolated -> open with the others back -> folded", function()
				setup_wide()
				local mine = state().wins.to_act
				vim.api.nvim_set_current_win(mine)
				press("-")
				assert.same({ "mine" }, folded())
				press("<C-h>")
				press("=")
				assert.same({}, folded())
				local section = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_cursor(section, { 1, 2 })
				press("=")
				table.sort(state().folds.columns)
				assert.is_true(state().folds.columns.others)
				assert.is_true(state().folds.columns["bumps & ff cleans"])
				assert.is_nil(state().folds.columns.mine)
				assert.equals(section, vim.api.nvim_get_current_win())
				assert.same({ 1, 2 }, vim.api.nvim_win_get_cursor(section))
				press("-")
				assert.same({}, folded())
				press("-")
				assert.same({ "mine" }, folded())
			end)

			it("does nothing with `=` at level 2 (an info) and `-` at level 0", function()
				setup_wide()
				local notes = {}
				local restore = helpers.stub(require("prs.notify"), {
					notify = function(title)
						table.insert(notes, title)
					end,
				})
				vim.api.nvim_set_current_win(state().wins.to_act)
				press("=")
				local before = vim.deepcopy(state().folds.columns)
				press("=")
				local after = vim.deepcopy(state().folds.columns)
				press("-")
				press("-")
				local folded_once = vim.deepcopy(state().folds.columns)
				press("<C-h>")
				press("-")
				local still = vim.deepcopy(state().folds.columns)
				restore()
				assert.same(before, after)
				assert.same({ "Isolated Column" }, notes)
				assert.same({ mine = true }, folded_once)
				assert.same({ mine = true }, still)
			end)

			it("does not fold the last open column with `-`", function()
				setup_wide()
				vim.api.nvim_set_current_win(state().wins.to_act)
				press("-")
				vim.api.nvim_set_current_win(state().wins.to_review)
				press("-")
				vim.api.nvim_set_current_win(state().wins.custom_2)
				press("-")
				assert.is_nil(state().folds.columns["bumps & ff cleans"])
			end)

			it("isolates and opens all from the View menu", function()
				setup_wide()
				local ids = require("prs.dashboard").MENU[5].ids
				assert.is_true(vim.tbl_contains(ids, "isolate_column"))
				assert.is_true(vim.tbl_contains(ids, "open_columns"))
				assert.equals("Collapse the other columns", dashboard.ACTIONS.isolate_column.label)
				assert.equals("Open all columns", dashboard.ACTIONS.open_columns.label)
				vim.api.nvim_set_current_win(state().wins.to_review)
				dashboard.run("isolate_column")
				assert.is_nil(state().folds.columns.others)
				assert.is_true(state().folds.columns.mine)
				assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
				dashboard.run("open_columns")
				assert.same({}, folded())
			end)

			it("acts on the column of the cursor when stacked", function()
				vim.o.columns = 100
				require("prs.config").setup({ dashboard = { sections = sections } })
				load_custom()
				assert.is_true(state().stacked)
				vim.api.nvim_set_current_win(state().wins.to_review)
				press("=")
				assert.is_nil(state().folds.columns.others)
				assert.is_true(state().folds.columns.mine)
				assert.is_not_nil(state().labels["collapsed:to_act"] or state().labels["collapsed:drafts"])
				press("-")
				assert.same({}, folded())
				press("-")
				assert.is_true(state().folds.columns.others)
			end)

			it("binds raise_column, isolate_column and open_columns through keys and <Plug>", function()
				vim.o.columns = 260
				require("prs.config").setup({
					dashboard = { keys = { raise_column = "gr", isolate_column = "gi" }, sections = sections },
				})
				load_custom()
				vim.api.nvim_set_current_win(state().wins.to_act)
				press("gi")
				assert.is_nil(state().folds.columns.mine)
				assert.is_true(state().folds.columns.others)
				dashboard.run("open_columns")
				assert.same({}, folded())
				press("gr")
				assert.is_nil(state().folds.columns.mine)
				assert.is_true(state().folds.columns.others)
			end)
		end)

		it("opens everything again at each launch", function()
			require("prs.config").setup({ dashboard = { sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("-")
			dashboard._reset()
			dashboard.open()
			assert.same({}, state().folds.columns)
		end)

		it("runs from the View menu and by action id", function()
			require("prs.config").setup({ dashboard = { sections = sections } })
			assert.is_true(vim.tbl_contains(require("prs.dashboard").MENU[5].ids, "fold_column"))
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			dashboard.run("fold_column")
			assert.is_true(state().folds.columns.mine)
		end)

		it("binds the action to a key of dashboard.keys", function()
			require("prs.config").setup({ dashboard = { keys = { fold_column = "gz" }, sections = sections } })
			load_custom()
			vim.api.nvim_set_current_win(state().wins.to_act)
			press("gz")
			assert.is_true(state().folds.columns.mine)
		end)
	end)

	describe("strip_lines", function()
		local stats = { count = 12, new = 2, badge = 3, failing = 1, approved = 4 }

		it("shows the marker and the whole name, then the count and the cues that are not zero", function()
			local lines = vim.tbl_map(function(line)
				return vim.trim(line.text)
			end, dashboard.strip_lines("Team x", stats, 12, 14))
			assert.same({ "▸ Team x", "12", "●2", "↩3", "✗1", "✔4" }, lines)
			assert.equals(10, dashboard.strip_width("Team x", stats))
		end)

		it("leaves out the cues that are zero", function()
			local lines = dashboard.strip_lines("ab", { count = 0, new = 0, badge = 0, failing = 0, approved = 0 }, 8, 10)
			assert.same({ "▸ ab", "0" }, vim.tbl_map(function(line)
				return vim.trim(line.text)
			end, lines))
		end)

		it("uses ASCII icons with dashboard.ascii", function()
			require("prs.config").setup({ dashboard = { ascii = true } })
			local lines = vim.tbl_map(function(line)
				return vim.trim(line.text)
			end, dashboard.strip_lines("a", stats, 8, 8))
			assert.same({ "> a", "12", "*2", "!3", "x1", "+4" }, lines)
		end)

		it("cuts the name with an ellipsis when the room is short, and never goes over the height", function()
			local lines = dashboard.strip_lines("abcdefgh", stats, 6, 10)
			assert.is_truthy(lines[1].text:find("…", 1, true))
			assert.equals(3, #dashboard.strip_lines("abcdefgh", stats, 6, 3))
		end)

		it("fits the width", function()
			for _, line in ipairs(dashboard.strip_lines("ab", { count = 123456, new = 0, badge = 0, failing = 0, approved = 0 }, 4, 10)) do
				assert.is_true(vim.fn.strdisplaywidth(line.text) <= 4)
			end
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

		describe("in a window shared by a split", function()
			for _, case in ipairs({
				{ "vsplit", "vsplit", 160, 50 },
				{ "vsplit small", "vsplit", 80, 25 },
				{ "split", "split", 160, 50 },
				{ "split small", "split", 80, 25 },
			}) do
				---@return integer host, integer other
				local function open_beside()
					vim.o.columns, vim.o.lines = case[3], case[4]
					dashboard.open()
					answer_all()
					local host = dashboard._view().win
					vim.cmd(case[2] .. " | enew")
					local other = vim.api.nvim_get_current_win()
					vim.wait(20)
					return host, other
				end

				it("refreshes on R from the host and every section after a " .. case[1], function()
					local host, other = open_beside()
					local wins = { host }
					for _, win in pairs(state().wins) do
						table.insert(wins, win)
					end
					for _, win in ipairs(wins) do
						if vim.api.nvim_win_is_valid(win) then
							vim.api.nvim_set_current_win(win)
							local before = #fetches
							press("R")
							assert.equals(before + 1, #fetches, "R from " .. vim.api.nvim_buf_get_name(0))
							answer_all()
						end
					end
					vim.api.nvim_win_close(other, true)
				end)

				it("shows the loading lines and fetches again on R after the cursor came back, " .. case[1], function()
					dashboard.REFRESH_DEBOUNCE_MS = 60000
					local host, other = open_beside()
					dashboard._state().updated_at = os.time() - 8 * 60
					helpers.setup({ dashboard = { focus_refresh = 7 } })
					vim.api.nvim_set_current_win(host)
					vim.wait(50)
					assert.equals(2, #fetches)
					vim.api.nvim_set_current_win(state().wins.to_act)
					press("R")
					assert.equals(3, #fetches)
					assert.same({ "Loading…" }, section_lines("to_act"))
					press("R")
					assert.equals(3, #fetches)
					vim.api.nvim_win_close(other, true)
				end)

				it("keeps ?, P and q working after a " .. case[1], function()
					local _, other = open_beside()
					local win = state().wins.to_act
					vim.api.nvim_set_current_win(win)
					press("?")
					local help = vim.api.nvim_get_current_win()
					assert.are_not.equal(win, help)
					press("q")
					assert.is_false(vim.api.nvim_win_is_valid(help))
					assert.equals(win, vim.api.nvim_get_current_win())
					local function shown()
						return state().preview_win ~= nil and vim.api.nvim_win_is_valid(state().preview_win)
					end
					local before = shown()
					press("P")
					if case[4] >= 50 then
						assert.are_not.equal(before, shown())
					end
					assert.equals(win, vim.api.nvim_get_current_win())
					press("q")
					assert.is_nil(dashboard._state())
					assert.is_true(vim.api.nvim_win_is_valid(other))
				end)
			end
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
			assert.is_truthy(section_lines("waiting_review")[2]:find("PR 12", 1, true))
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

		it("closes every float and the buffer with q, and gives back the window and cursor", function()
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
			vim.cmd("tabnew")
			dashboard.open()
			answer_all()
			vim.cmd("tabclose")
			helpers.wait_for(function()
				return #dashboard._views() == 0
			end)
			assert.same({}, floats_in_dashboard())
		end)

		it("leaves the focus alone when closed from another tab", function()
			vim.cmd("tabnew")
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
			local separator = require("honcho").separator
			assert.same({
				separator("Open").label,
				"Open in a split to the right",
				"Preview",
				"Open in browser",
				separator("Copy").label,
				"Copy URL",
				"Copy the section as a list",
				separator("Review").label,
				"Comments",
				"Checkout branch",
				separator("View").label,
				"Fold the repo group",
				"Fold the section",
				"Fold the column",
				"Open or isolate the column",
				"Collapse the other columns",
				"Open all columns",
				"Toggle the preview",
				"Search for stack",
			}, labels(menus[1].items))
			local checkout = vim.iter(menus[1].items):find(function(item)
				return item.label == "Checkout branch"
			end)
			assert.equals("fix-login", checkout.desc)
		end)

		it("is made of business sections, an empty one left out, each row with an icon and a palette color", function()
			dashboard.open()
			answer_all()
			press("<CR>")
			local palette = { accent = true, info = true, success = true, warning = true, danger = true, muted = true }
			local sections, current = {}, nil
			for _, item in ipairs(menus[1].items) do
				if item.action == false then
					current = item.label
					sections[current] = {}
				else
					assert.is_true(palette[item.color], item.label .. " has no palette color")
					assert.is_truthy(item.icon:find("^[\239\243]"), item.label .. " has no Nerd Font icon")
					table.insert(sections[current], item.label)
				end
			end
			for _, group in ipairs(dashboard.MENU) do
				local name = require("honcho").separator(group.name).label
				if group.name == "Airtable" then
					assert.is_nil(sections[name])
				else
					assert.is_true(#sections[name] > 0)
				end
			end
		end)

		it("puts every action of the config in one section, once", function()
			local seen_ids = {}
			for _, group in ipairs(dashboard.MENU) do
				for _, id in ipairs(group.ids) do
					assert.is_nil(seen_ids[id])
					seen_ids[id] = true
				end
			end
			local ids = vim.tbl_keys(seen_ids)
			table.sort(ids)
			local accepted = vim.deepcopy(require("prs.config").DASHBOARD_ACTIONS)
			table.sort(accepted)
			assert.same(accepted, ids)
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

		it("has no `Open in PR buffer`, and starts on the split item whatever was remembered", function()
			dashboard.open()
			answer_all()
			press("<CR>")
			local items = menus[1].items
			assert.is_nil(vim.iter(items):find(function(item)
				return item.label == "Open in PR buffer"
			end))
			assert.is_nil(menus[1].opts.remember)
			local focused = vim.iter(items):find(menus[1].opts.focus)
			assert.equals("Open in a split to the right", focused.label)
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

		describe("approve", function()
			local sent, restore_gh

			---@param overrides table?
			---@return PrsInboxPr
			local function load_other(overrides)
				dashboard.open()
				answer("mine", { mine = {} })
				answer("others", {
					requested = { numbered(20, vim.tbl_extend("force", { author = "alice" }, overrides or {})) },
					reviewed = {},
				})
				answer("mentions", { mentions = {} })
				vim.api.nvim_set_current_win(state().wins.to_review)
				return assert(dashboard.pr_at_cursor())
			end

			---@return table?
			local function approve_row()
				local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
				local in_review = false
				for _, item in ipairs(items) do
					if item.label == require("honcho").separator("Review").label then
						in_review = true
					elseif item.label == require("honcho").separator("Airtable").label then
						in_review = false
					elseif item.label == "Approve" then
						return vim.tbl_extend("force", item, { in_review = in_review })
					end
				end
			end

			before_each(function()
				sent = {}
				restore_gh = helpers.stub(require("prs.gh"), {
					graphql = function(query, variables, cb)
						table.insert(sent, { query = query, variables = variables })
						if query:find("addPullRequestReview", 1, true) then
							cb({ addPullRequestReview = { pullRequestReview = { id = "R" } } }, nil)
						else
							cb({ repository = { pullRequest = { id = "PR_20" } } }, nil)
						end
					end,
				})
			end)

			after_each(function()
				helpers.close_pickers()
				restore_gh()
			end)

			it("is a dashboard action, bindable and mapped", function()
				assert.is_true(vim.tbl_contains(require("prs.config").DASHBOARD_ACTIONS, "approve"))
				vim.g.loaded_prs = nil
				vim.cmd("runtime plugin/prs.lua")
				assert.is_truthy(vim.fn.maparg("<Plug>(prs-dashboard-approve)", "n") ~= "")
			end)

			it("is in the Review section of the menu for the PR of someone else", function()
				load_other()
				local row = assert(approve_row())
				assert.is_true(row.in_review)
				assert.equals("success", row.color)
				assert.is_nil(row.disabled)
			end)

			it("is hidden on my PR", function()
				dashboard.open()
				answer("mine", { mine = { numbered(30, { author = ME }) } })
				answer("others", { requested = {}, reviewed = {} })
				answer("mentions", { mentions = {} })
				for _, win in pairs(state().wins) do
					vim.api.nvim_set_current_win(win)
					if dashboard.pr_at_cursor() then
						break
					end
				end
				assert.equals(30, dashboard.pr_at_cursor().number)
				assert.is_nil(approve_row())
			end)

			it("is disabled once approved on the current commit, and back after a new one", function()
				load_other({ reviews = { { login = ME, state = "APPROVED", oid = "head2" } } })
				assert.equals("already approved", assert(approve_row()).disabled)
			end)

			it("is offered again when a commit came after the approval", function()
				load_other({ reviews = { { login = ME, state = "APPROVED", oid = "old" } } })
				assert.is_nil(assert(approve_row()).disabled)
			end)

			it("sends nothing when the confirm is cancelled, and gives the focus back", function()
				load_other()
				local win = vim.api.nvim_get_current_win()
				dashboard.run("approve")
				local confirm = assert(helpers.picker())
				assert.equals("Cancel", confirm:current().entry.label)
				confirm:close()
				vim.wait(100)
				assert.equals(0, #sent)
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end)

			it("approves after the confirm, refreshes the dashboard, and gives the focus back", function()
				load_other()
				local win = vim.api.nvim_get_current_win()
				local before = #fetches
				dashboard.run("approve")
				local confirm = assert(helpers.picker())
				helpers.pick_item(confirm, function(item)
					return item.entry and item.entry.label
				end, "Approve")
				helpers.picker_action(confirm, "confirm")
				vim.wait(100)
				assert.equals(2, #sent)
				assert.same({ owner = "acme", name = "api", number = 20 }, sent[1].variables)
				assert.matches("event: APPROVE", sent[2].query)
				assert.same({ id = "PR_20" }, sent[2].variables)
				assert.is_true(#fetches > before)
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end)

			it("sends nothing when run on a PR already approved", function()
				load_other({ reviews = { { login = ME, state = "APPROVED", oid = "head2" } } })
				dashboard.run("approve")
				assert.is_nil(helpers.picker())
				assert.equals(0, #sent)
			end)
		end)

		describe("update_branch", function()
			local sent, restore_gh

			---@param overrides table?
			---@return PrsInboxPr
			local function load_one(overrides)
				dashboard.open()
				answer("mine", { mine = { numbered(30, vim.tbl_extend("force", { can_update_branch = true }, overrides or {})) } })
				answer("others", { requested = {}, reviewed = {} })
				answer("mentions", { mentions = {} })
				for _, win in pairs(state().wins) do
					vim.api.nvim_set_current_win(win)
					if dashboard.pr_at_cursor() then
						break
					end
				end
				return assert(dashboard.pr_at_cursor())
			end

			---@return table?
			local function menu_row()
				local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
				return vim.iter(items):find(function(item)
					return item.label == "Update branch"
				end)
			end

			before_each(function()
				sent = {}
				restore_gh = helpers.stub(require("prs.gh"), {
					graphql = function(query, variables, cb)
						table.insert(sent, { query = query, variables = variables })
						if query:find("updatePullRequestBranch", 1, true) then
							cb({ updatePullRequestBranch = { pullRequest = { id = "PR_30" } } }, nil)
						else
							cb({ repository = { pullRequest = { id = "PR_30" } } }, nil)
						end
					end,
				})
			end)

			after_each(function()
				helpers.close_pickers()
				restore_gh()
			end)

			it("is a dashboard action, bindable and mapped", function()
				assert.is_true(vim.tbl_contains(require("prs.config").DASHBOARD_ACTIONS, "update_branch"))
				vim.g.loaded_prs = nil
				vim.cmd("runtime plugin/prs.lua")
				assert.is_truthy(vim.fn.maparg("<Plug>(prs-dashboard-update_branch)", "n") ~= "")
			end)

			it("is in the menu when mergeable and behind", function()
				load_one()
				assert.is_truthy(menu_row())
			end)

			it("is hidden on conflicts, an unknown mergeability and an up to date head", function()
				for _, overrides in ipairs({
					{ mergeable = "CONFLICTING" },
					{ mergeable = "UNKNOWN" },
					{ can_update_branch = false },
				}) do
					load_one(overrides)
					assert.is_nil(menu_row(), vim.inspect(overrides))
					dashboard.close()
				end
			end)

			it("merges at once with the head of the row, refreshes, and gives the focus back", function()
				load_one()
				local win = vim.api.nvim_get_current_win()
				local before = #fetches
				dashboard.run("update_branch")
				vim.wait(100)
				assert.equals(2, #sent)
				assert.same({ owner = "acme", name = "api", number = 30 }, sent[1].variables)
				assert.matches("updateMethod: MERGE", sent[2].query)
				assert.same({ id = "PR_30", oid = "head2" }, sent[2].variables)
				assert.is_true(#fetches > before)
				assert.is_nil(helpers.picker())
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end)

			it("sends nothing when run on a PR that can't be updated", function()
				load_one({ mergeable = "CONFLICTING" })
				dashboard.run("update_branch")
				assert.equals(0, #sent)
			end)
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
			require("prs.config").setup({ dashboard = { stack_below = 40, layout = { min_width = 10 } } })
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

	describe("one buffer", function()
		local host, other_file

		---@return integer[] floating windows of the current tab
		local function floats()
			return vim.tbl_filter(function(win)
				return vim.api.nvim_win_get_config(win).relative ~= ""
			end, vim.api.nvim_tabpage_list_wins(0))
		end

		---@return integer[] normal windows of the current tab
		local function normal_windows()
			return vim.tbl_filter(function(win)
				return vim.api.nvim_win_get_config(win).relative == ""
			end, vim.api.nvim_tabpage_list_wins(0))
		end

		local function settle()
			vim.wait(50)
			dashboard._sync()
		end

		---@param win integer
		---@return boolean
		local function is_section_float(win)
			return vim.api.nvim_win_get_config(win).relative ~= ""
				and dashboard._state().host.by_buf[vim.api.nvim_win_get_buf(win)] ~= nil
		end

		before_each(function()
			vim.cmd("enew")
			other_file = vim.api.nvim_get_current_buf()
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = { numbered(20, { author = "alice" }) }, reviewed = {} })
			answer("mentions", { mentions = {} })
			host = state().host_win
		end)

		describe("rule 1: floats follow the buffer", function()
			it("hides them when the host shows another buffer, and draws them again with the same state", function()
				vim.api.nvim_win_set_cursor(state().wins.waiting_review, { 2, 0 })
				vim.api.nvim_set_current_win(state().wins.to_review)
				local dashboard_buf = state().host_buf
				vim.api.nvim_win_set_buf(host, other_file)
				helpers.wait_for(function()
					return #floats() == 0
				end)
				assert.is_true(vim.api.nvim_buf_is_valid(dashboard_buf))
				assert.same({}, dashboard._views())

				vim.api.nvim_win_set_buf(host, dashboard_buf)
				helpers.wait_for(function()
					return #floats() > 0
				end)
				assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(state().wins.waiting_review))
				assert.equals("to_review", state().last_section)
			end)

			it("goes back with <C-o>, and the floats are drawn again", function()
				vim.api.nvim_win_call(host, function()
					vim.cmd("edit " .. vim.fn.tempname())
				end)
				helpers.wait_for(function()
					return #floats() == 0
				end)
				vim.api.nvim_set_current_win(host)
				press("<C-o>")
				helpers.wait_for(function()
					return #floats() > 0
				end)
				assert.equals(state().host_buf, vim.api.nvim_win_get_buf(host))
			end)

			it("hides them for `:b` and `:e` of any buffer, and draws them for `:b` of the dashboard", function()
				vim.api.nvim_set_current_win(host)
				vim.cmd("buffer " .. other_file)
				helpers.wait_for(function()
					return #floats() == 0
				end)
				vim.cmd("buffer " .. dashboard._state().buf)
				helpers.wait_for(function()
					return #floats() > 0
				end)
			end)

			it("draws them in any window that shows the buffer, and never over another buffer", function()
				vim.api.nvim_win_set_buf(host, other_file)
				helpers.wait_for(function()
					return #floats() == 0
				end)
				vim.cmd("vsplit")
				local second = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_buf(second, dashboard._state().buf)
				helpers.wait_for(function()
					return #floats() > 0
				end)
				for _, win in ipairs(floats()) do
					assert.equals(second, vim.api.nvim_win_get_config(win).win)
				end
			end)

			it("focuses a section when the buffer comes back in the current window", function()
				vim.api.nvim_win_set_buf(host, other_file)
				helpers.wait_for(function()
					return #floats() == 0
				end)
				vim.api.nvim_win_set_buf(host, dashboard._state().buf)
				helpers.wait_for(function()
					return is_section_float(vim.api.nvim_get_current_win())
				end)
			end)
		end)

		describe("rule 2: splits", function()
			it("splitting the host shows the dashboard in the new window, with its own floats", function()
				vim.api.nvim_win_call(host, function()
					vim.cmd("split")
				end)
				helpers.wait_for(function()
					return #dashboard._views() == 2
				end)
				for _, view in ipairs(dashboard._views()) do
					local own = helpers.dashboard_state(dashboard._state(), view)
					assert.equals(state().host_buf, vim.api.nvim_win_get_buf(own.host_win))
					for _, win in pairs(own.wins) do
						assert.equals(own.host_win, vim.api.nvim_win_get_config(win).win)
					end
				end
			end)

			it("splitting from a section float splits the host and never shows a section buffer", function()
				vim.api.nvim_set_current_win(state().wins.to_review)
				vim.cmd("vsplit")
				helpers.wait_for(function()
					return #dashboard._views() == 2
				end)
				local windows = normal_windows()
				assert.equals(2, #windows)
				for _, win in ipairs(windows) do
					assert.equals(state().host_buf, vim.api.nvim_win_get_buf(win))
				end
			end)

			it("splits with <C-w>s and <C-w>v from a float too", function()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("<C-w>v")
				helpers.wait_for(function()
					return #dashboard._views() == 2
				end)
				assert.equals(2, #normal_windows())
				for _, win in ipairs(normal_windows()) do
					assert.is_nil(dashboard._state().host.by_buf[vim.api.nvim_win_get_buf(win)])
				end
			end)

			it("replaces a section buffer that lands in a normal window", function()
				local buf = state().bufs.waiting_review
				vim.cmd("noautocmd vsplit")
				local win = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_buf(win, buf)
				settle()
				assert.equals(state().host_buf, vim.api.nvim_win_get_buf(win))
				vim.api.nvim_open_win(buf, false, { split = "below", win = host })
				settle()
				for _, normal in ipairs(normal_windows()) do
					assert.is_nil(dashboard._state().host.by_buf[vim.api.nvim_win_get_buf(normal)])
				end
			end)
		end)

		describe("rule 3: what opens from a section lands in the host", function()
			it("shows a file opened with :e in the host window, not in the float", function()
				local dashboard_buf = state().host_buf
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local path = vim.fn.tempname()
				vim.fn.writefile({ "hello" }, path)
				vim.cmd.edit(path)
				helpers.wait_for(function()
					return vim.api.nvim_win_get_buf(host) ~= dashboard_buf
				end)
				assert.equals(path, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(host)))
				assert.equals(host, vim.api.nvim_get_current_win())
				helpers.wait_for(function()
					return #floats() == 0
				end)
				assert.is_true(vim.api.nvim_buf_is_valid(dashboard_buf))
				assert.is_not_nil(dashboard._state())
			end)

			it("takes the buffer a plugin put in a float to the host, and gives the section back", function()
				local win = state().wins.waiting_review
				local section_buf = state().bufs.waiting_review
				vim.api.nvim_win_set_buf(win, other_file)
				helpers.wait_for(function()
					return vim.api.nvim_win_get_buf(host) == other_file
				end)
				assert.equals(host, vim.api.nvim_get_current_win())
				assert.same({}, vim.fn.win_findbuf(section_buf))
				assert.same({}, floats())
			end)
		end)

		describe("rule 4: window commands act on the host", function()
			local beside

			before_each(function()
				vim.api.nvim_set_current_win(host)
				vim.cmd("rightbelow vsplit")
				beside = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_buf(beside, other_file)
				dashboard._sync()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
			end)

			it("<C-w>c closes the dashboard window, and its floats with it", function()
				press("<C-w>c")
				assert.is_false(vim.api.nvim_win_is_valid(host))
				helpers.wait_for(function()
					return #floats() == 0
				end)
			end)

			it(":q closes the dashboard window", function()
				vim.cmd("quit")
				helpers.wait_for(function()
					return not vim.api.nvim_win_is_valid(host)
				end)
				helpers.wait_for(function()
					return #floats() == 0
				end)
			end)

			it("<C-w>o keeps the dashboard window only", function()
				press("<C-w>o")
				assert.is_false(vim.api.nvim_win_is_valid(beside))
				assert.is_true(vim.api.nvim_win_is_valid(host))
				assert.is_true(#floats() > 0)
			end)

			it("<C-w>T moves the dashboard to a tab of its own, and the floats follow", function()
				local tabs = tab_count()
				press("<C-w>T")
				assert.equals(tabs + 1, tab_count())
				helpers.wait_for(function()
					return #floats() > 0
						and vim.api.nvim_win_get_tabpage(floats()[1]) == vim.api.nvim_get_current_tabpage()
				end)
				assert.equals(vim.api.nvim_get_current_tabpage(), state().tab)
				assert.equals(state().host_win, vim.api.nvim_win_get_config(floats()[1]).win)
				vim.cmd("tabprevious")
				assert.same({}, floats())
			end)

			it("<C-w>w goes to the next window of the host, not to a float", function()
				press("<C-w>w")
				assert.equals(beside, vim.api.nvim_get_current_win())
			end)

			it("<C-w>h and <C-w>l move from the host", function()
				press("<C-w>l")
				assert.equals(beside, vim.api.nvim_get_current_win())
				press("<C-w>h")
				assert.is_true(is_section_float(vim.api.nvim_get_current_win()))
			end)

			it("a float is never the previous window", function()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("<C-w>l")
				assert.equals(host, vim.fn.win_getid(vim.fn.winnr("#")))
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				vim.api.nvim_set_current_win(beside)
				assert.equals(host, vim.fn.win_getid(vim.fn.winnr("#")))
			end)

			it("does not take the focus when the mouse or <C-w>w cycles", function()
				for _, win in pairs(state().wins) do
					assert.is_false(vim.api.nvim_win_get_config(win).focusable)
				end
				assert.is_false(vim.api.nvim_win_get_config(state().preview_win).focusable)
			end)

			it("entering the host from another window lands in a section", function()
				vim.api.nvim_set_current_win(beside)
				vim.cmd.wincmd("h")
				assert.is_true(is_section_float(vim.api.nvim_get_current_win()))
			end)
		end)

		describe("rule 5: <C-h/j/k/l> keep moving between sections and past the edge", function()
			local original

			before_each(function()
				original = package.loaded["smart-splits"]
			end)

			after_each(function()
				package.loaded["smart-splits"] = original
			end)

			it("continues to the window beside, through smart-splits when installed", function()
				local moved = {}
				package.loaded["smart-splits"] = {
					move_cursor_right = function()
						table.insert(moved, "right")
						vim.cmd.wincmd("l")
					end,
				}
				vim.api.nvim_set_current_win(host)
				vim.cmd("rightbelow vsplit")
				local beside = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_buf(beside, other_file)
				dashboard._sync()
				vim.api.nvim_set_current_win(state().wins.to_review)
				press("<C-l>")
				assert.same({ "right" }, moved)
				assert.equals(beside, vim.api.nvim_get_current_win())
			end)

			it("stays in the section when there is no window beyond the edge", function()
				vim.api.nvim_set_current_win(state().wins.to_review)
				press("<C-l>")
				assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			end)

			it("goes to the native neighbour without smart-splits", function()
				package.loaded["smart-splits"] = nil
				vim.api.nvim_set_current_win(host)
				vim.cmd("leftabove vsplit")
				local left = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_buf(left, other_file)
				dashboard._sync()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("<C-h>")
				assert.equals(left, vim.api.nvim_get_current_win())
			end)
		end)

		describe("rule 6: size and layers", function()
			it("draws the floats again when the host is resized, whatever the cause", function()
				local before = vim.api.nvim_win_get_width(state().wins.waiting_review)
				vim.o.columns = 100
				vim.api.nvim_exec_autocmds("VimResized", {})
				helpers.wait_for(function()
					return vim.api.nvim_win_get_width(state().wins.waiting_review) < before
				end)
				vim.cmd("rightbelow vsplit")
				vim.api.nvim_win_set_buf(0, other_file)
				local after_resize = vim.api.nvim_win_get_width(state().wins.waiting_review)
				helpers.wait_for(function()
					return vim.api.nvim_win_get_width(state().wins.waiting_review) < after_resize
				end)
				assert.is_true(vim.api.nvim_win_get_width(state().wins.waiting_review) < after_resize)
			end)

			it("keeps the floats inside the host when a gutter appears", function()
				vim.wo[host].signcolumn = "yes:2"
				vim.wo[host].number = true
				vim.api.nvim_exec_autocmds("WinResized", {})
				settle()
				local width = vim.api.nvim_win_get_width(host)
				for _, rect in ipairs(state().rects) do
					assert.is_true(rect.col + rect.width <= width)
				end
			end)

			it("sits under the floats of other plugins and over the host only", function()
				for _, win in ipairs(floats()) do
					local config = vim.api.nvim_win_get_config(win)
					assert.equals(dashboard.ZINDEX, config.zindex)
					assert.is_true(config.zindex < 40)
					assert.equals("win", config.relative)
				end
			end)
		end)

		describe("rule 7: keymaps, insert mode, closing", function()
			it("keeps the keys on the buffers of the dashboard only", function()
				for _, lhs in ipairs({ "<CR>", "q", "R", "?", "<C-w>c", "<C-o>" }) do
					assert.equals(1, vim.fn.maparg(lhs, "n", false, true).buffer, lhs)
				end
				assert.equals(0, #vim.tbl_filter(function(map)
					return map.lhs == "<CR>"
				end, vim.api.nvim_get_keymap("n")))
				assert.equals(1, vim.fn.maparg("q", "n", false, true).buffer)
			end)

			it("leaves <Tab> (<C-i>) alone, so a <Tab>h map of the user still runs", function()
				assert.same({}, vim.fn.maparg("<C-i>", "n", false, true))
				assert.same({}, vim.fn.maparg("<Tab>", "n", false, true))
				local fired = false
				vim.keymap.set("n", "<Tab>h", function()
					fired = true
				end)
				local ok, err = pcall(vim.api.nvim_feedkeys, vim.keycode("<Tab>h"), "xt", false)
				vim.keymap.del("n", "<Tab>h")
				assert.is_true(ok, err)
				assert.is_true(fired)
			end)

			it("cannot enter insert mode in a section", function()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("i")
				vim.wait(20)
				assert.equals("n", vim.api.nvim_get_mode().mode)
				assert.is_false(vim.bo[state().bufs.waiting_review].modifiable)
				press("ccx<Esc>")
				assert.same({ "PR 11" }, { section_lines("waiting_review")[1]:match("PR 11") })
			end)

			it("closes with q like a buffer view: same window, cursor and mode", function()
				vim.api.nvim_set_current_win(host)
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("q")
				assert.equals(host, vim.api.nvim_get_current_win())
				assert.equals(other_file, vim.api.nvim_win_get_buf(host))
				assert.same({}, floats())
				assert.is_nil(dashboard._state())
			end)

			it("frees everything when the buffer is deleted", function()
				local buf = dashboard._state().buf
				local section_bufs = vim.tbl_values(state().bufs)
				vim.api.nvim_win_call(host, function()
					vim.cmd("bdelete! " .. buf)
				end)
				assert.is_nil(dashboard._state())
				assert.same({}, floats())
				for _, section_buf in ipairs(section_bufs) do
					assert.is_false(vim.api.nvim_buf_is_valid(section_buf))
				end
				helpers.wait_for(function()
					return not vim.api.nvim_buf_is_valid(buf)
				end)
			end)

			it("frees everything too when :bd runs in a section", function()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				vim.cmd("bdelete")
				helpers.wait_for(function()
					return dashboard._state() == nil
				end)
				assert.same({}, floats())
				assert.is_true(vim.api.nvim_win_is_valid(host))
			end)

			it("reuses the dashboard that exists: goes to its window", function()
				vim.cmd("vsplit")
				vim.api.nvim_win_set_buf(0, other_file)
				local before = #fetches
				dashboard.open()
				assert.equals(1, #dashboard._views())
				assert.is_true(is_section_float(vim.api.nvim_get_current_win()))
				assert.equals(before + 1, #fetches)
			end)

			it("reuses it too when no window of the tab shows it: shows it in the current window", function()
				vim.cmd("tabnew")
				local win = vim.api.nvim_get_current_win()
				dashboard.open()
				assert.equals(dashboard._state().buf, vim.api.nvim_win_get_buf(win))
				assert.equals(2, #dashboard._views())
				vim.cmd("tabclose")
			end)
		end)
	end)

	---@param id string
	---@param group string
	---@return integer
	local function highlighted(id, group)
		local count = 0
		for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs[id], -1, 0, -1, { details = true })) do
			if mark[4].hl_group == group then
				count = count + 1
			end
		end
		return count
	end

	---Opens, and answers with `mine` in "Waiting review" and nothing else.
	---@param mine PrsInboxPr[]
	local function load_mine(mine)
		dashboard.open()
		answer("mine", { mine = mine })
		answer("others", { requested = {}, reviewed = {} })
		answer("mentions", { mentions = {} })
	end

	---@param overrides table?
	---@return PrsInboxPr
	local function waiting(number, overrides)
		return numbered(number, vim.tbl_extend("force", { review_decision = "REVIEW_REQUIRED" }, overrides or {}))
	end

	describe("copy and split keys", function()
		it("copies the URL of the row to the + and unnamed registers on yy, with a short notice", function()
			local notes, restore_notes = helpers.capture_notifications()
			dashboard.open()
			answer_all()
			vim.fn.setreg("+", "")
			vim.fn.setreg('"', "")
			press("yy")
			restore_notes()
			assert.equals("https://github.com/acme/api/pull/10", vim.fn.getreg("+"))
			assert.equals("https://github.com/acme/api/pull/10", vim.fn.getreg('"'))
			assert.is_truthy(notes[#notes].message:find("pull/10", 1, true))
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
		end)

		it("keeps the PR number out of the rows", function()
			dashboard.open()
			answer_all()
			assert.is_nil(section_lines("to_act")[1]:find("#", 1, true))
		end)

		it("opens the PR in a split to the right of the dashboard window on gb", function()
			local opened = {}
			local restore = helpers.stub(require("prs.view"), {
				open = function(repo, number, opts)
					table.insert(opened, { repo = repo, number = number, opts = opts })
				end,
			})
			dashboard.open()
			answer_all()
			press("gb")
			restore()
			assert.same({ { repo = "acme/api", number = 10, opts = { win = state().host_win, split = true } } }, opened)
		end)

		it("binds the split and comments actions through dashboard.keys", function()
			helpers.setup({ dashboard = { keys = { split = "gs", comments = "gc", url = "gy" } } })
			dashboard.open()
			answer_all()
			for _, lhs in ipairs({ "gs", "gc", "gy" }) do
				assert.equals(1, vim.fn.maparg(lhs, "n", false, true).buffer)
			end
		end)
	end)

	describe("repo headers", function()
		it("are bold in the color of Title, and defined for the user to override", function()
			local hl = vim.api.nvim_get_hl(0, { name = "PrsDashboardRepo", link = false })
			assert.is_true(hl.bold == true)
			assert.equals(vim.api.nvim_get_hl(0, { name = "Title", link = false }).fg, hl.fg)
		end)

		it("have an empty line above, except the first of the section", function()
			dashboard.open()
			answer("mine", {
				mine = {
					numbered(11, { review_decision = "REVIEW_REQUIRED" }),
					numbered(12, { review_decision = "REVIEW_REQUIRED", repo = "acme/web" }),
				},
			})
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local lines = all_virt_lines("waiting_review")
			assert.equals(1, #lines[1])
			assert.equals(2, #lines[2])
			assert.same({ "", "Normal" }, lines[2][1][1])
		end)
	end)

	describe("stacks", function()
		---@return PrsInboxPr[]
		local function stacked()
			return {
				numbered(41, { review_decision = "REVIEW_REQUIRED", head = "a", base = "main" }),
				numbered(42, { review_decision = "REVIEW_REQUIRED", head = "b", base = "a" }),
				numbered(43, { review_decision = "REVIEW_REQUIRED", head = "c", base = "b" }),
			}
		end

		it("draws a child under its parent with tree glyphs, nested levels included", function()
			dashboard.open()
			answer("mine", { mine = stacked() })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local lines = section_lines("waiting_review")
			assert.is_truthy(lines[1]:find("^PR 41"))
			assert.is_truthy(lines[2]:find("^└─ PR 42"))
			assert.is_truthy(lines[3]:find("^   └─ PR 43"))
			assert.is_nil(virt_lines_above("waiting_review")[2])
		end)

		it("puts a parent the section does not hold above its child, dimmed, without a preview", function()
			dashboard.open()
			local parent = numbered(41, { review_decision = "CHANGES_REQUESTED", head = "a", base = "main" })
			answer("mine", { mine = { parent, stacked()[2] } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local lines = section_lines("waiting_review")
			assert.is_truthy(lines[1]:find("^PR 41"))
			assert.is_truthy(lines[2]:find("^└─ PR 42"))
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			assert.is_nil(dashboard.pr_at_cursor())
			local marks = vim.api.nvim_buf_get_extmarks(
				state().bufs.waiting_review,
				-1,
				{ 0, 0 },
				{ 0, -1 },
				{ details = true }
			)
			assert.equals("Comment", marks[1][4].hl_group)
			assert.equals(
				"acme/api#41",
				state().shown.waiting_review[1].repo .. "#" .. state().shown.waiting_review[1].number
			)
			assert.is_true(state().shown.waiting_review[1].context)
			assert.equals(42, state().shown.waiting_review[2].number)
		end)

		---The parent 41 is a draft: a row of Drafts, a context row of Waiting review above 42 and 43.
		local function load_context()
			load_mine({
				numbered(41, { is_draft = true, head = "a", base = "main" }),
				waiting(42, { head = "b", base = "a" }),
				waiting(43, { head = "c", base = "b" }),
			})
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
		end

		local function open_stub(repo)
			local opened = {}
			return opened, helpers.stub(require("prs.view"), {
				open = function(repo_name, number, opts)
					table.insert(opened, { repo_name, number, opts })
				end,
			})
		end

		describe("a context row", function()
			it("answers the direct keys as any row does", function()
				load_context()
				local opened, restore_view = open_stub()
				local browsed = {}
				local restore_ui = helpers.stub(vim.ui, {
					open = function(url)
						table.insert(browsed, url)
					end,
				})
				local commented = {}
				local restore_comments = helpers.stub(dashboard, {
					comments = function(pr)
						table.insert(commented, pr.number)
					end,
				})
				press("gb")
				press("go")
				press("K")
				press("yy")
				restore_comments()
				restore_ui()
				restore_view()
				assert.same({ { "acme/api", 41, { win = state().host_win, split = true } } }, opened)
				assert.same({ "https://github.com/acme/api/pull/41" }, browsed)
				assert.same({ 41 }, commented)
				assert.equals("https://github.com/acme/api/pull/41", vim.fn.getreg("+"))
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			end)

			it("answers the <Plug> mappings and the dashboard.keys of the user", function()
				helpers.setup({ dashboard = { keys = { url = "gy", search_stack = "gs" } } })
				dashboard._reset()
				load_context()
				press("gy")
				assert.equals("https://github.com/acme/api/pull/41", vim.fn.getreg("+"))
				vim.fn.setreg("+", "")
				press("<Plug>(prs-dashboard-url)")
				assert.equals("https://github.com/acme/api/pull/41", vim.fn.getreg("+"))
			end)

			it("skips an action that does not apply to the PR", function()
				helpers.setup({ dashboard = { keys = { search_stack = "gs" } } })
				dashboard._reset()
				load_context()
				local updated = 0
				local restore = helpers.stub(require("prs.stack"), {
					update = function()
						updated = updated + 1
					end,
				})
				press("gs")
				restore()
				assert.equals(0, updated)
			end)

			it("is not a row of the section: no PR for the readers of the section, nothing in a selection", function()
				load_context()
				assert.is_nil(dashboard.pr_at_cursor())
				vim.api.nvim_win_set_cursor(0, { 1, 0 })
				press("Vj")
				press("y")
				assert.equals("https://github.com/acme/api/pull/42", vim.fn.getreg("+"))
				assert.is_true(state().shown.waiting_review[1].context)
			end)

			it("jumps to the real row on <CR>, the section opened, and the menu comes on the next one", function()
				helpers.setup({ dashboard = { keys = { fold_section = "gz" } } })
				dashboard._reset()
				load_context()
				vim.api.nvim_set_current_win(state().wins.drafts)
				press("gz")
				assert.is_true(state().folds.sections.drafts)
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				vim.wait(100, function()
					return state().wins.drafts == nil
				end)
				assert.is_not_nil(state().labels["collapsed:drafts"])
				vim.api.nvim_win_set_cursor(0, { 1, 0 })
				local menus = {}
				local restore = helpers.stub(require("honcho"), {
					menu = function(title)
						table.insert(menus, title)
					end,
				})
				press("<CR>")
				assert.same({}, menus)
				assert.is_true(state().folds.sections.drafts)
				assert.equals(state().wins.drafts, vim.api.nvim_get_current_win())
				assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
				assert.equals("n", vim.api.nvim_get_mode().mode)
				assert.equals(41, dashboard.pr_at_cursor().number)
				press("<CR>")
				restore()
				assert.same({ "acme/api#41" }, menus)
			end)

			describe("held by no section", function()
				local restore_sections

				before_each(function()
					helpers.snacks()
					load_context()
					local sections = require("prs.inbox").sections
					restore_sections = helpers.stub(inbox, {
						sections = function()
							return vim.tbl_filter(function(section)
								return section.id ~= "drafts"
							end, sections())
						end,
					})
				end)

				after_each(function()
					helpers.close_pickers()
					restore_sections()
				end)

				it("opens the menu right there, and gives the focus back when cancelled", function()
					local win = state().wins.waiting_review
					press("<CR>")
					local picker = assert(helpers.picker())
					assert.is_truthy(vim.iter(picker:items()):any(function(item)
						return item.entry and item.entry.label == "Copy URL"
					end))
					picker:close()
					vim.wait(100)
					assert.equals(win, vim.api.nvim_get_current_win())
					assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
					assert.equals("n", vim.api.nvim_get_mode().mode)
				end)

				it("gives the focus back after an action of that menu", function()
					local win = state().wins.waiting_review
					press("<CR>")
					local picker = assert(helpers.picker())
					helpers.pick_item(picker, function(item)
						return item.entry and item.entry.label
					end, "Copy URL")
					helpers.picker_action(picker, "confirm")
					vim.wait(100)
					assert.equals("https://github.com/acme/api/pull/41", vim.fn.getreg("+"))
					assert.equals(win, vim.api.nvim_get_current_win())
					assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
					assert.equals("n", vim.api.nvim_get_mode().mode)
				end)
			end)

			it("shows the section that holds the PR at its right, and drops it first when narrow", function()
				load_context()
				assert.is_truthy(section_lines("waiting_review")[1]:find(" in Drafts ", 1, true))
				assert.is_nil(section_lines("waiting_review")[2]:find(" in ", 1, true))
				local pr = numbered(41, { title = "A fairly long title for a narrow row" })
				local wide = dashboard.format_row(pr, 70, nil, { context = true, home = "Drafts" })
				local narrow = dashboard.format_row(pr, 30, nil, { context = true, home = "Drafts" })
				assert.is_truthy(wide.text:find("in Drafts", 1, true))
				assert.is_nil(narrow.text:find("in Drafts", 1, true))
				assert.equals(1, #wide.spans)
				assert.equals("Comment", wide.spans[1][3])
			end)
		end)
	end)

	describe("custom sections with a name and a description", function()
		local first = {
			name = "Team",
			description = "PRs of the team that wait on us, from every repo we own",
			query = "q1",
			group = "act",
		}
		local second = { title = "Old style", query = "q2", column = "mine" }

		before_each(function()
			require("prs.config").setup({ dashboard = { sections = { first, second } } })
		end)

		local function answered()
			dashboard.open()
			answer_all()
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			answer("custom_2", { custom_2 = { numbered(31, { author = "bob" }) } })
		end

		it("shows several of them, each with its own request, name and rows", function()
			answered()
			assert.same({ "mine", "others", "mentions", "custom_2", "custom_1" }, inbox.requests())
			assert.equals(" Team (1) ", section_title("custom_1"))
			assert.equals(" Old style (1) ", section_title("custom_2"))
			assert.is_truthy(section_lines("custom_1")[1]:find("PR 30", 1, true))
			assert.is_truthy(section_lines("custom_2")[1]:find("PR 31", 1, true))
		end)

		it("draws the description under the title, cut to the width with an ellipsis", function()
			answered()
			local width = vim.api.nvim_win_get_width(state().wins.custom_1)
			local text = all_virt_lines("custom_1")[1][1][1][1]
			assert.is_true(vim.fn.strdisplaywidth(text) <= width)
			assert.is_truthy(vim.trim(text):find("^PRs of the team"))
			assert.is_nil(text:find("…", 1, true))
		end)

		it("cuts a description that is wider than the section with an ellipsis", function()
			vim.o.columns = 40
			answered()
			local width = vim.api.nvim_win_get_width(state().wins.custom_1)
			local cut = all_virt_lines("custom_1")[1][1][1][1]
			assert.is_true(vim.fn.strdisplaywidth(cut) <= width)
			assert.is_truthy(cut:find("…$"))
		end)

		it("has no description line without a description", function()
			answered()
			assert.equals("PrsDashboardRepo", virt_lines_above("custom_2")[1][1][2])
		end)

		it("shows the whole description in a float from the menu, and gives the focus back", function()
			answered()
			local win = state().wins.custom_1
			vim.api.nvim_set_current_win(win)
			local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
			local item = vim.iter(items):find(function(entry)
				return entry.label == "Section description"
			end)
			assert.is_not_nil(item)
			item.action()
			local float = vim.api.nvim_get_current_win()
			assert.are_not.equal(win, float)
			local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), " ")
			assert.is_truthy(text:find("from every repo we own", 1, true))
			press("<Esc>")
			assert.is_false(vim.api.nvim_win_is_valid(float))
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("offers no description action on a section without one, nor on a built-in", function()
			answered()
			for _, id in ipairs({ "custom_2", "to_act" }) do
				vim.api.nvim_set_current_win(state().wins[id])
				local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
				assert.is_nil(vim.iter(items):find(function(entry)
					return entry.label == "Section description"
				end))
			end
		end)
	end)

	describe("comments float", function()
		local pending, opened

		before_each(function()
			pending, opened = nil, {}
			local restore_fetch = helpers.stub(require("prs.discussion"), {
				fetch = function(repo, number, cb)
					pending = { repo = repo, number = number, cb = cb }
				end,
			})
			local restore_open = helpers.stub(require("prs.view"), {
				open = function(repo, number, opts)
					table.insert(opened, { repo = repo, number = number, opts = opts })
				end,
			})
			table.insert(restores, restore_fetch)
			table.insert(restores, restore_open)
		end)

		local function discussion()
			local function entry(id, author, body)
				return {
					id = id,
					author = author,
					body = body,
					url = "https://x/" .. id,
					created_at = "",
					kind = "thread",
				}
			end
			return {
				others_open = { entry("C1", "alice", "Please rename this\nsecond line") },
				threads = { entry("C1", "alice", "Please rename this"), entry("C2", "me", "Mine") },
				comments = {},
				resolved = {},
				replies = {},
				answered = { vim.tbl_extend("force", entry("C2", "me", "Mine"), { note = "answered by @bob" }) },
			}
		end

		it("replaces the hover on K: a loading line first, then the lists with their counts", function()
			dashboard.open()
			answer_all()
			press("K")
			assert.equals("acme/api", pending.repo)
			assert.equals(10, pending.number)
			assert.same({ "Loading…" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
			pending.cb(discussion(), nil)
			local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
			assert.equals("By others, not resolved (1)", lines[1])
			assert.is_truthy(lines[2]:find("@alice  Please rename this", 1, true))
			assert.is_nil(lines[2]:find("second line", 1, true))
			assert.is_truthy(vim.tbl_contains(lines, "Review threads (2)"))
			assert.is_truthy(vim.tbl_contains(lines, "Plain comments (0)"))
			assert.is_truthy(vim.tbl_contains(lines, "Resolved threads (0)"))
			assert.is_truthy(vim.tbl_contains(lines, "Replies to my comments (0)"))
			assert.is_truthy(vim.tbl_contains(lines, "Mine, answered or resolved (1)"))
			assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
		end)

		it("asks GitHub once per PR and session, again when the PR changed or after R", function()
			local calls = 0
			local restore = helpers.stub(require("prs.discussion"), {
				fetch = function(_, _, cb)
					calls = calls + 1
					vim.schedule(function()
						cb(discussion(), nil)
					end)
				end,
			})
			load_mine({ waiting(11) })
			local function free_previews()
				for _, fetch in ipairs(preview_fetches) do
					fetch.cb(nil, { category = "gh", message = "skip" })
				end
				preview_fetches = {}
			end
			free_previews()
			for _ = 1, 2 do
				press("K")
				helpers.wait_for(function()
					return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] ~= "Loading…"
				end)
				press("q")
			end
			assert.equals(1, calls)
			dashboard.refresh()
			answer("mine", { mine = { waiting(11, { updated_at = "2026-12-09T00:00:00Z" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			free_previews()
			press("K")
			helpers.wait_for(function()
				return calls == 2
			end)
			press("q")
			restore()
			assert.equals(2, calls)
		end)

		it("shows the error of a failed fetch", function()
			dashboard.open()
			answer_all()
			press("K")
			pending.cb(nil, { category = "gh", message = "rate limited" })
			assert.same({ "rate limited" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
		end)

		it("goes to the comment in the PR buffer on <CR>, closing the float", function()
			dashboard.open()
			answer_all()
			press("K")
			pending.cb(discussion(), nil)
			local float = vim.api.nvim_get_current_win()
			press("<CR>")
			assert.is_false(vim.api.nvim_win_is_valid(float))
			assert.equals("acme/api", opened[1].repo)
			assert.equals(10, opened[1].number)
			assert.same({ id = "C1", url = "https://x/C1" }, opened[1].opts.comment)
			assert.is_true(opened[1].opts.split)
		end)

		it("does nothing on <CR> over a list title", function()
			dashboard.open()
			answer_all()
			press("K")
			pending.cb(discussion(), nil)
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			press("<CR>")
			assert.same({}, opened)
		end)

		it("gives the window, cursor and mode back on q and on <Esc>, while loading or loaded", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11), numbered(12) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local win = state().wins.waiting_review
			vim.api.nvim_set_current_win(win)
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			for _, key in ipairs({ "q", "<Esc>" }) do
				press("K")
				local float = vim.api.nvim_get_current_win()
				assert.are_not.equal(win, float)
				press(key)
				assert.is_false(vim.api.nvim_win_is_valid(float))
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end
			press("K")
			pending.cb(discussion(), nil)
			press("q")
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
		end)

		it("ignores an answer that comes after the float was closed", function()
			dashboard.open()
			answer_all()
			press("K")
			local late = pending.cb
			press("q")
			local win = vim.api.nvim_get_current_win()
			assert.has_no.errors(function()
				late(discussion(), nil)
			end)
			assert.equals(win, vim.api.nvim_get_current_win())
		end)
	end)

	describe("changed since last visit", function()
		it("shows no dot on the first load, a dot when a PR changes, and none once it is previewed", function()
			load_mine({ waiting(11), waiting(12) })
			assert.equals(0, highlighted("waiting_review", "PrsDashboardNew"))
			dashboard.refresh()
			answer("mine", { mine = { waiting(11), waiting(12, { updated_at = "2026-12-09T10:00:00Z" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals(1, highlighted("waiting_review", "PrsDashboardNew"))
			vim.api.nvim_win_set_cursor(state().wins.waiting_review, { 2, 0 })
			vim.api.nvim_exec_autocmds("CursorMoved", { buffer = state().bufs.waiting_review })
			helpers.wait_for(function()
				return highlighted("waiting_review", "PrsDashboardNew") == 0
			end)
			helpers.wait_for(require("prs.seen").is_idle)
			local saved = vim.json.decode(table.concat(vim.fn.readfile(seen_file), "\n"))
			assert.equals("2026-12-09T10:00:00Z", saved["acme/api#12"])
		end)

		it("shows a dot on a PR that was never seen, and clears it when the PR is opened", function()
			local restore = helpers.stub(require("prs.view"), { open = function() end })
			load_mine({ waiting(11) })
			dashboard.refresh()
			answer("mine", { mine = { waiting(11), waiting(13) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals(1, highlighted("waiting_review", "PrsDashboardNew"))
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			dashboard.run("split")
			helpers.wait_for(function()
				return highlighted("waiting_review", "PrsDashboardNew") == 0
			end)
			restore()
		end)

		it("does nothing and writes nothing with dashboard.seen = false", function()
			helpers.setup({ dashboard = { seen = false } })
			load_mine({ waiting(11) })
			dashboard.refresh()
			answer("mine", { mine = { waiting(11, { updated_at = "2026-12-09T10:00:00Z" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.equals(0, highlighted("waiting_review", "PrsDashboardNew"))
			assert.is_true(require("prs.seen").is_idle())
			vim.wait(300)
			assert.equals(0, vim.fn.filereadable(seen_file))
		end)
	end)

	describe("rows: icons, badge, author", function()
		local function thread_by(login, comments)
			return {
				comments = { nodes = {} },
				reviewThreads = {
					nodes = { { isResolved = false, comments = { nodes = comments or { { id = "c1", author = { login = login } } } } } },
				},
			}
		end

		it("shows the CI state and the review decision as icons, ASCII on request", function()
			load_mine({ waiting(11, { ci = "pending", review_decision = "APPROVED" }) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("● ✔", 1, true))
			dashboard._reset()
			helpers.setup({ dashboard = { ascii = true } })
			load_mine({ waiting(11, { ci = "pending", review_decision = "APPROVED" }) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("~ +", 1, true))
		end)

		it("takes the icons the user sets", function()
			helpers.setup({ dashboard = { icons = { ci = { failure = "F" }, review = { changes = "C" } } } })
			load_mine({ waiting(11, { ci = "failure", review_decision = "CHANGES_REQUESTED" }) })
			assert.is_truthy(section_lines("to_act")[1]:find("F C", 1, true))
		end)

		it("counts what waits on me: threads by others and replies to my comments", function()
			local with_threads = waiting(11, {
				discussion = vim.tbl_deep_extend("force", thread_by("alice"), {
					comments = { nodes = { { id = "p1", author = { login = "bob" } } } },
				}),
			})
			load_mine({ with_threads, waiting(12) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("↩2", 1, true))
			assert.is_nil(section_lines("waiting_review")[2]:find("↩", 1, true))
		end)

		it("takes the badge icon from dashboard.icons", function()
			helpers.setup({ dashboard = { icons = { badge = "💬" } } })
			load_mine({ waiting(11, { discussion = thread_by("alice") }) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("💬1", 1, true))
		end)

		it("shows the author of the PRs of others, not mine", function()
			dashboard.open()
			answer_all()
			assert.is_nil(section_lines("to_act")[1]:find("@", 1, true))
			assert.is_truthy(section_lines("to_review")[1]:find("@alice", 1, true))
		end)
	end)

	describe("copy", function()
		local function copied()
			return vim.fn.getreg("+")
		end

		it("puts the PR in the format of dashboard.copy_format", function()
			for format, expected in pairs({
				url = "https://github.com/acme/api/pull/11",
				markdown = "[PR 11](https://github.com/acme/api/pull/11)",
				title_url = "PR 11 -- https://github.com/acme/api/pull/11",
			}) do
				helpers.setup({ dashboard = { copy_format = format } })
				dashboard._reset()
				load_mine({ waiting(11) })
				press("yy")
				assert.equals(expected, copied())
			end
		end)

		it("falls back to url for a format it does not know", function()
			local _, restore = helpers.capture_notifications()
			helpers.setup({ dashboard = { copy_format = "nope" } })
			restore()
			assert.equals("url", require("prs.config").options.dashboard.copy_format)
		end)

		it("copies the selected rows on visual y, one a line, and leaves the cursor on the first", function()
			load_mine({ waiting(11), waiting(12), waiting(13) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			press("Vjy")
			assert.equals(
				"https://github.com/acme/api/pull/11\nhttps://github.com/acme/api/pull/12",
				copied()
			)
			assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
			assert.equals("n", vim.api.nvim_get_mode().mode)
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
		end)

		it("copies the whole stack of the row, bottom first, from the menu action", function()
			helpers.setup({ dashboard = { keys = { copy_stack = "gK" } } })
			dashboard._reset()
			load_mine({
				waiting(41, { head = "a", base = "main" }),
				waiting(42, { head = "b", base = "a" }),
				waiting(43, { head = "c", base = "b" }),
				waiting(44, { head = "z", base = "main" }),
			})
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 3, 0 })
			press("gK")
			confirm_copy("Links")
			assert.equals(
				"https://github.com/acme/api/pull/41\nhttps://github.com/acme/api/pull/42\nhttps://github.com/acme/api/pull/43",
				copied()
			)
		end)

		it("offers 'Copy the stack' only on a PR that is in a stack", function()
			load_mine({ waiting(41, { head = "a", base = "main" }), waiting(42, { head = "b", base = "a" }) })
			assert.equals(2, #dashboard.stack_of({ repo = "acme/api", number = 42 }))
			load_mine({ waiting(51, { head = "x", base = "main" }) })
			assert.same({ 51 }, vim.tbl_map(function(pr)
				return pr.number
			end, dashboard.stack_of({ repo = "acme/api", number = 51 })))
		end)

		it("offers 'Update stack' on a stack row and 'Search for stack' on the others, and runs the stack update", function()
			load_mine({ waiting(41, { head = "a", base = "main" }), waiting(42, { head = "b", base = "a" }), waiting(51, { head = "x", base = "main" }) })
			local in_stack, alone = { repo = "acme/api", number = 42 }, { repo = "acme/api", number = 51 }
			assert.is_true(dashboard.ACTIONS.update_stack.enabled(in_stack))
			assert.is_false(dashboard.ACTIONS.search_stack.enabled(in_stack))
			assert.is_true(dashboard.ACTIONS.search_stack.enabled(alone))
			assert.is_false(dashboard.ACTIONS.update_stack.enabled(alone))
			assert.is_true(vim.tbl_contains(dashboard.MENU[1].ids, "update_stack"))
			local asked
			local restore = helpers.stub(require("prs.stack"), {
				update = function(pr)
					asked = pr.number
				end,
			})
			local pr = { repo = "acme/api", number = 42 }
			dashboard.ACTIONS.update_stack.run(pr)
			dashboard.ACTIONS.search_stack.run({ repo = "acme/api", number = 51 })
			restore()
			assert.equals(51, asked)
			assert.is_function(dashboard.ACTIONS.update_stack.enabled)
		end)

		it("copies the whole section from the menu action, in the chosen format", function()
			helpers.setup({ dashboard = { copy_format = "markdown", keys = { copy_section = "gS" } } })
			dashboard._reset()
			load_mine({ waiting(11), waiting(12) })
			press("gS")
			confirm_copy("Links")
			assert.equals(
				"[PR 11](https://github.com/acme/api/pull/11)\n[PR 12](https://github.com/acme/api/pull/12)",
				copied()
			)
		end)
	end)

	describe("copy list choice", function()
		after_each(helpers.close_pickers)

		local function labels(picker)
			return vim.tbl_map(function(item)
				return item.text
			end, picker:items())
		end

		local function setup_section(titles)
			helpers.setup({ dashboard = { keys = { copy_section = "gS", copy_stack = "gK" } } })
			dashboard._reset()
			local prs = {}
			for i, title in ipairs(titles) do
				table.insert(prs, waiting(10 + i, { title = title }))
			end
			load_mine(prs)
		end

		it("offers Links first, then Titles and links, and copies links on Enter", function()
			setup_section({ "one", "two" })
			press("gS")
			local picker = assert(helpers.picker())
			assert.same({ "Links", "Titles and links" }, labels(picker))
			assert.equals("Links", picker:current().text)
			helpers.picker_action(picker, "confirm")
			vim.wait(100)
			assert.equals("https://github.com/acme/api/pull/11\nhttps://github.com/acme/api/pull/12", copied())
		end)

		it("copies title, URL and a blank line between PRs, none after the last", function()
			setup_section({ "short", "x" .. string.rep("y", 60), ":sparkles: shiny", "  padded  " })
			press("gS")
			confirm_copy("Titles and links")
			local cut = "x" .. string.rep("y", 38) .. "…"
			assert.equals(40, vim.fn.strdisplaywidth(cut))
			assert.equals(
				table.concat({
					"short\nhttps://github.com/acme/api/pull/11",
					cut .. "\nhttps://github.com/acme/api/pull/12",
					"✨ shiny\nhttps://github.com/acme/api/pull/13",
					"padded\nhttps://github.com/acme/api/pull/14",
				}, "\n\n"),
				copied()
			)
		end)

		it("counts display cells, not bytes, and leaves a 40-cell title alone", function()
			assert.equals(string.rep("é", 40), dashboard.titled_text({ { title = string.rep("é", 40), url = "" } }):match("^[^\n]+"))
			local wide = dashboard.titled_text({ { title = string.rep("世", 30), url = "" } }):match("^[^\n]+")
			assert.is_true(vim.fn.strdisplaywidth(wide) <= 40)
			assert.equals("…", wide:sub(-3))
		end)

		it("copies the stack as titles and links, bottom first", function()
			helpers.setup({ dashboard = { keys = { copy_stack = "gK" } } })
			dashboard._reset()
			load_mine({
				waiting(41, { head = "a", base = "main", title = "base" }),
				waiting(42, { head = "b", base = "a", title = "top" }),
			})
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			press("gK")
			confirm_copy("Titles and links")
			assert.equals(
				"base\nhttps://github.com/acme/api/pull/41\n\ntop\nhttps://github.com/acme/api/pull/42",
				copied()
			)
		end)

		local function preview_lines()
			for _, win in ipairs(vim.api.nvim_list_wins()) do
				local cfg = vim.api.nvim_win_get_config(win)
				local buf = vim.api.nvim_win_get_buf(win)
				if cfg.relative ~= "" and vim.bo[buf].filetype == "honcho_preview" then
					return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
				end
			end
		end

		it("previews what Enter copies, and follows the cursor", function()
			setup_section({ "one", "two" })
			press("gS")
			local picker = assert(helpers.picker())
			helpers.wait_for(function()
				return preview_lines() ~= nil
			end)
			assert.same({
				"https://github.com/acme/api/pull/11",
				"https://github.com/acme/api/pull/12",
			}, preview_lines())
			helpers.pick_item(picker, function(item)
				return item.text
			end, "Titles and links")
			helpers.wait_for(function()
				return preview_lines()[1] == "one"
			end)
			assert.same({
				"one",
				"https://github.com/acme/api/pull/11",
				"",
				"two",
				"https://github.com/acme/api/pull/12",
			}, preview_lines())
			picker:close()
		end)

		it("cuts a long preview and counts what is left", function()
			local titles = {}
			for i = 1, 30 do
				titles[i] = "t" .. i
			end
			setup_section(titles)
			press("gS")
			assert(helpers.picker())
			helpers.wait_for(function()
				return preview_lines() ~= nil
			end)
			local lines = preview_lines()
			assert.is_true(#lines <= 12)
			assert.equals(string.format("+%d more", 30 - (#lines - 1)), lines[#lines])
		end)

		it("closes the preview on Esc and on confirm", function()
			setup_section({ "one" })
			press("gS")
			local picker = assert(helpers.picker())
			helpers.wait_for(function()
				return preview_lines() ~= nil
			end)
			picker:close()
			helpers.wait_for(function()
				return preview_lines() == nil and vim.api.nvim_get_current_win() == state().wins.waiting_review
			end)
			press("gS")
			confirm_copy("Links")
			assert.is_nil(preview_lines())
		end)

		it("copies nothing on Esc and gives the exact focus back", function()
			setup_section({ "one", "two" })
			vim.fn.setreg("+", "before")
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			local win = vim.api.nvim_get_current_win()
			press("gS")
			local picker = assert(helpers.picker())
			picker:close()
			vim.wait(100)
			assert.equals("before", copied())
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("gives the exact focus back after a confirm", function()
			setup_section({ "one", "two" })
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			local win = vim.api.nvim_get_current_win()
			press("gS")
			confirm_copy("Titles and links")
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)
	end)

	describe("stacks, markers", function()
		local function chain()
			return {
				waiting(41, { head = "a", base = "main", review_decision = "REVIEW_REQUIRED" }),
				waiting(42, { head = "b", base = "a", review_decision = "APPROVED", ci = "pending" }),
				waiting(43, { head = "c", base = "b" }),
			}
		end

		it("shows the place in the stack and that a child waits for its parent", function()
			load_mine(chain())
			local lines = section_lines("waiting_review")
			assert.is_truthy(lines[1]:find("1/3", 1, true))
			assert.is_nil(lines[1]:find("⊘", 1, true))
			assert.is_truthy(lines[2]:find("2/3", 1, true))
			assert.is_truthy(lines[3]:find("3/3", 1, true))
			assert.is_truthy(lines[3]:find("⊘", 1, true))
		end)

		it("gives up the least useful markers first when the title would get too short", function()
			local row = dashboard.format_row(
				waiting(42),
				44,
				nil,
				{ author = "bob", position = 2, total = 3, blocked = true, warn = true }
			)
			assert.is_nil(row.text:find("⊘", 1, true))
			assert.is_truthy(row.text:find("2/3", 1, true))
			assert.equals(44, vim.fn.strdisplaywidth(row.text))
		end)

		it("shows nothing of a stack on a PR alone", function()
			load_mine({ waiting(11) })
			assert.is_nil(section_lines("waiting_review")[1]:find("/", 1, true))
		end)

		it("dims the titles of the children waiting on an open parent, not the parent", function()
			load_mine(chain())
			local rows = {}
			for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state().bufs.waiting_review, -1, 0, -1, { details = true })) do
				if mark[4].hl_group == "PrsDashboardBlocked" and mark[3] < 4 * 3 then
					rows[mark[2]] = true
				end
			end
			local lines = section_lines("waiting_review")
			assert.is_nil(rows[0])
			assert.is_true(rows[1])
			assert.is_true(rows[2])
			assert.is_truthy(lines[2]:find("2/3", 1, true))
			local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
			local blocked = vim.api.nvim_get_hl(0, { name = "PrsDashboardBlocked", link = false })
			if normal.fg then
				assert.are_not.equal(normal.fg, blocked.fg)
			end
		end)

		it("warns about a child approved while its parent is not", function()
			load_mine(chain())
			assert.equals(1, highlighted("waiting_review", "PrsDashboardWarn"))
			assert.is_truthy(section_lines("waiting_review")[2]:find("⚠", 1, true))
			assert.is_nil(section_lines("waiting_review")[2]:find("approved before its parent", 1, true))
			assert.equals("DiagnosticWarn", vim.api.nvim_get_hl(0, { name = "PrsDashboardWarn" }).link)
		end)

		it("does not warn when the parent is approved too", function()
			local parent = waiting(41, { head = "a", base = "main", review_decision = "APPROVED", ci = "pending" })
			load_mine({ parent, chain()[2] })
			assert.equals(0, highlighted("waiting_review", "PrsDashboardWarn"))
		end)
	end)

	describe("folding", function()
		---@return string[]
		local function lines()
			return section_lines("waiting_review")
		end

		it("folds the repo group under the cursor into one line with its count, and unfolds it", function()
			load_mine({ waiting(11), waiting(12), waiting(13, { repo = "acme/web" }) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("za")
			assert.equals(2, #lines())
			assert.equals("▸ api (2)", lines()[1])
			assert.is_nil(dashboard.pr_at_cursor())
			assert.equals(1, vim.api.nvim_win_get_cursor(0)[1])
			press("za")
			assert.equals(3, #lines())
			assert.is_truthy(lines()[1]:find("PR 11", 1, true))
		end)

		it("folds a section into one line once the focus leaves it, and opens it in full when it comes back", function()
			helpers.setup({ dashboard = { keys = { fold_section = "gz" } } })
			dashboard._reset()
			load_mine({ waiting(11), waiting(12), numbered(30, { is_draft = true }) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("gz")
			assert.is_true(state().folds.sections.waiting_review)
			assert.equals(2, #lines())
			press("<C-j>")
			assert.equals(state().wins.drafts, vim.api.nvim_get_current_win())
			vim.wait(100, function()
				return state().wins.waiting_review == nil
			end)
			assert.is_nil(state().wins.waiting_review)
			local label = assert(state().labels["collapsed:waiting_review"])
			local text = vim.api.nvim_buf_get_lines(label.buf, 0, -1, false)
			assert.equals(1, #text)
			assert.is_truthy(text[1]:find("▸ Waiting review (2)", 1, true))
			press("<C-k>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			assert.equals(2, #lines())
			assert.equals(2, #vim.api.nvim_buf_get_lines(0, 0, -1, false))
			press("gz")
			assert.is_nil(state().folds.sections.waiting_review)
		end)

		it("keeps za on the repo group of a section that folds to a line", function()
			load_mine({ waiting(11), waiting(12) })
			state().folds.sections.waiting_review = true
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("za")
			assert.equals("▸ api (2)", lines()[1])
			assert.is_true(state().folds.sections.waiting_review)
		end)

		it("keeps the state per dashboard", function()
			load_mine({ waiting(11), waiting(12) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("za")
			dashboard._reset()
			load_mine({ waiting(11), waiting(12) })
			assert.equals(2, #lines())
		end)

		it("keeps the window and the mode where they were", function()
			load_mine({ waiting(11), waiting(12) })
			local win = state().wins.waiting_review
			vim.api.nvim_set_current_win(win)
			press("za")
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("shows an empty section as one faint line instead of a float", function()
			dashboard.open()
			answer_all()
			local entry = assert(state().labels["empty:ready"])
			assert.equals(" Ready to merge (0)", vim.api.nvim_buf_get_lines(entry.buf, 0, -1, false)[1])
			assert.is_nil(state().wins.ready)
			assert.is_false(vim.api.nvim_win_get_config(entry.win).focusable)
			assert.is_nil(state().labels["empty:to_act"])
		end)
	end)

	describe("airtable", function()
		local REC = "recAAAAAAAAAAAAAA"
		local URL = "https://airtable.com/appX1/tblY2/" .. REC
		local fake

		before_each(function()
			require("prs.airtable")._reset()
			fake = { opened = {}, picks = {} }
			fake.parse_record_url = function(url)
				return url:match("(rec" .. ("%w"):rep(14) .. ")%f[%W]")
			end
			fake.open_record = function(target, opts)
				table.insert(fake.opened, { target = target, opts = opts })
			end
			fake.pick_record = function(opts, on_pick)
				table.insert(fake.picks, on_pick)
			end
			package.loaded.airtable = fake
		end)

		after_each(function()
			package.loaded.airtable = nil
			require("prs.airtable")._reset()
		end)

		it("marks the rows whose description links a record, in their own color", function()
			load_mine({ waiting(11, { body = "see " .. URL }), waiting(12) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("▦", 1, true))
			assert.is_nil(section_lines("waiting_review")[2]:find("▦", 1, true))
			assert.equals(1, highlighted("waiting_review", "PrsDashboardAirtable"))
			assert.equals(
				vim.fn.strdisplaywidth(section_lines("waiting_review")[1]),
				vim.fn.strdisplaywidth(section_lines("waiting_review")[2])
			)
		end)

		it("takes its icon from dashboard.icons, and shows no column without airtable.nvim", function()
			helpers.setup({ dashboard = { icons = { airtable = "AT" } } })
			load_mine({ waiting(11, { body = URL }) })
			assert.is_truthy(section_lines("waiting_review")[1]:find("AT", 1, true))
			dashboard._reset()
			package.loaded.airtable = nil
			package.preload.airtable = function()
				error("not installed")
			end
			load_mine({ waiting(11, { body = URL }) })
			package.preload.airtable = nil
			assert.is_nil(section_lines("waiting_review")[1]:find("AT", 1, true))
		end)

		it("offers both actions in the <CR> menu, and opens the record in a split", function()
			load_mine({ waiting(11, { body = URL }) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
			local by_label = {}
			for _, item in ipairs(items) do
				by_label[item.label] = item
			end
			assert.is_not_nil(by_label["Copy for Airtable"])
			by_label["Open Airtable record"].action()
			assert.same({ { target = URL, opts = { split = true } } }, fake.opened)
		end)

		it("has an Airtable section in the menu only for a PR that links a record", function()
			load_mine({ waiting(11, { body = URL }), waiting(12) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			local header = require("honcho").separator("Airtable").label
			local function labels_here()
				local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
				return vim.tbl_map(function(item)
					return item.label
				end, items)
			end
			assert.is_true(vim.tbl_contains(labels_here(), header))
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			assert.is_false(vim.tbl_contains(labels_here(), header))
		end)

		it("offers no Open Airtable record on a PR without a link", function()
			load_mine({ waiting(11) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
			assert.is_nil(vim.iter(items):find(function(item)
				return item.label == "Open Airtable record"
			end))
		end)

		it("binds both through dashboard.keys; the copy fills + and p", function()
			helpers.setup({ dashboard = { keys = { airtable = "gA", airtable_copy = "gC" } } })
			load_mine({ waiting(11, { body = URL }) })
			vim.api.nvim_set_current_win(state().wins.waiting_review)
			press("gA")
			assert.equals(1, #fake.opened)
			press("gC")
			fake.picks[1]("recBBBBBBBBBBBBBB", "https://airtable.com/appX1/tblY2/recBBBBBBBBBBBBBB")
			assert.equals("https://airtable.com/appX1/tblY2/recBBBBBBBBBBBBBB", vim.fn.getreg("+"))
			assert.equals("https://github.com/acme/api/pull/11", vim.fn.getreg("p"))
			assert.equals(2, #fake.opened)
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
		end)
	end)

	describe("linked PRs", function()
		local LINK_11 = "https://github.com/acme/api/pull/11"
		local opened, restore_view, restore_gh, graphql

		---@return string[] the labels of the <CR> menu of the row under the cursor
		local function menu_labels()
			local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
			return vim.tbl_map(function(item)
				return item.label
			end, items)
		end

		---@return { win: integer, cursor: integer[], mode: string }
		local function focus()
			return { win = vim.api.nvim_get_current_win(), cursor = vim.api.nvim_win_get_cursor(0), mode = vim.api.nvim_get_mode().mode }
		end

		---@return string the title of the PR under the cursor
		local function row_title()
			return assert(dashboard.pr_at_cursor()).title
		end

		---@param label string
		local function pick(label)
			local picker = assert(helpers.picker())
			assert(helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, label))
			helpers.picker_action(picker, "confirm")
			vim.wait(100)
		end

		before_each(function()
			require("prs.links")._reset()
			require("prs.linked")._reset()
			require("prs.queue").extras:clear()
			opened, graphql = {}, {}
			restore_view = helpers.stub(require("prs.view"), {
				open = function(repo, number, opts)
					table.insert(opened, { repo = repo, number = number, opts = opts })
				end,
			})
			restore_gh = helpers.stub(require("prs.gh"), {
				graphql = function(query, variables, cb)
					table.insert(graphql, { query = query, variables = variables })
					local data = {}
					for i = 1, #vim.tbl_keys(variables) / 3 do
						data["a" .. i] = { issueOrPullRequest = { __typename = "PullRequest", title = "Remote " .. variables["n" .. i] } }
					end
					cb(data, nil)
				end,
			})
		end)

		after_each(function()
			helpers.close_pickers()
			restore_view()
			restore_gh()
		end)

		describe("badge", function()
			it("marks the rows with a PR linked, in its own color, and nothing else", function()
				load_mine({ waiting(11, { body = "after " .. LINK_11:gsub("11$", "12") }), waiting(12), waiting(13, { body = "Closes #99" }) })
				local lines = section_lines("waiting_review")
				assert.is_truthy(lines[1]:find("⇄", 1, true))
				assert.is_truthy(lines[2]:find("⇄", 1, true))
				assert.is_nil(lines[3]:find("⇄", 1, true))
				assert.equals(2, highlighted("waiting_review", "PrsDashboardLinked"))
				assert.equals(vim.fn.strdisplaywidth(lines[1]), vim.fn.strdisplaywidth(lines[3]))
			end)

			it("counts #12 once the dashboard holds PR 12, and a stack both ways", function()
				load_mine({
					waiting(11, { body = "see #12" }),
					waiting(12),
					waiting(14, { head = "child", base = "parent" }),
					waiting(15, { head = "parent", base = "main" }),
					waiting(16),
				})
				local lines = section_lines("waiting_review")
				local marked = {}
				for _, line in ipairs(lines) do
					local title = line:match("PR (%d+)")
					marked[title] = line:find("⇄", 1, true) ~= nil
				end
				assert.same({ ["11"] = true, ["12"] = true, ["14"] = true, ["15"] = true, ["16"] = false }, marked)
			end)

			it("shows no column in a section where no row has a link", function()
				load_mine({ waiting(11), waiting(12) })
				assert.is_nil(section_lines("waiting_review")[1]:find("⇄", 1, true))
				assert.equals(0, highlighted("waiting_review", "PrsDashboardLinked"))
			end)

			it("takes its icon from dashboard.icons, and falls back to ASCII", function()
				helpers.setup({ dashboard = { icons = { linked = "LK" } } })
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				assert.is_truthy(section_lines("waiting_review")[1]:find("LK", 1, true))
				dashboard._reset()
				helpers.setup({ dashboard = { ascii = true } })
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				assert.is_truthy(section_lines("waiting_review")[1]:find("&", 1, true))
				assert.is_nil(section_lines("waiting_review")[1]:find("⇄", 1, true))
			end)

			it("defines its highlight group for the user to override", function()
				local hl = vim.api.nvim_get_hl(0, { name = "PrsDashboardLinked", link = true })
				assert.equals("Identifier", hl.link)
			end)
		end)

		describe("the <CR> menu", function()
			it("offers both actions in Open on a row with a link, and neither without", function()
				load_mine({ waiting(11, { body = "see #12" }), waiting(12, { body = "nothing" }), waiting(13) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				assert.is_true(vim.tbl_contains(menu_labels(), "Open linked PRs"))
				assert.is_true(vim.tbl_contains(menu_labels(), "Go to a linked PR"))
				vim.api.nvim_win_set_cursor(0, { 3, 0 })
				assert.is_false(vim.tbl_contains(menu_labels(), "Open linked PRs"))
				assert.is_false(vim.tbl_contains(menu_labels(), "Go to a linked PR"))
			end)

			it("counts the links in the description of the action", function()
				load_mine({ waiting(11, { body = "see #12 and #13" }), waiting(12), waiting(13) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local items = dashboard.items(assert(dashboard.pr_at_cursor()), assert(dashboard._view()))
				local item = assert(vim.iter(items):find(function(i)
					return i.label == "Open linked PRs"
				end))
				assert.equals("2 links", item.desc)
			end)

			it("sits in the Open section, after the browser", function()
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local labels = menu_labels()
				local open = vim.fn.index(labels, require("honcho").separator("Open").label)
				local browser = vim.fn.index(labels, "Open in browser")
				local linked = vim.fn.index(labels, "Open linked PRs")
				local copy = vim.fn.index(labels, require("honcho").separator("Copy").label)
				assert.is_true(open < browser and browser < linked and linked < copy)
			end)
		end)

		describe("Open linked PRs", function()
			it("opens the only link in a split to the right, without asking GitHub", function()
				load_mine({ waiting(11, { body = "see " .. LINK_11:gsub("11$", "12") }), waiting(12) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				dashboard.run("linked")
				assert.same({ { repo = "acme/api", number = 12, opts = { win = state().host_win, split = true } } }, opened)
				assert.equals(0, #graphql)
			end)

			it("asks one batched request about the #n the dashboard does not hold, and opens a PR", function()
				load_mine({ waiting(11, { body = "see #98" }) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				dashboard.run("linked")
				assert.equals(1, #graphql)
				assert.same({ o1 = "acme", r1 = "api", n1 = 98 }, graphql[1].variables)
				assert.equals(98, opened[1].number)
			end)

			it("lists several, the PRs that link here too, and opens the chosen one", function()
				load_mine({
					waiting(11, { body = "see #12" }),
					waiting(12),
					waiting(13, { body = "after #11" }),
				})
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				dashboard.run("linked")
				local picker = assert(helpers.picker())
				local descs = {}
				for _, item in ipairs(picker:items()) do
					descs[item.entry.label] = type(item.entry.desc) == "table"
						and table.concat(vim.tbl_map(function(chunk)
							return chunk[1]
						end, item.entry.desc))
					or item.entry.desc
				end
				assert.equals(dashboard.icon("review", "required"), descs["acme/api#12  PR 12"])
				local seps = {}
				for _, item in ipairs(picker:items()) do
					if item.entry.action == false then
						table.insert(seps, item.entry.label)
					end
				end
				assert.same({
					require("honcho").separator("Mentioned here").label,
					require("honcho").separator("Links here").label,
				}, seps)
				pick("acme/api#13  PR 13")
				assert.equals(13, opened[1].number)
				assert.is_true(opened[1].opts.split)
			end)

			it("gives the window, the cursor and the mode back after a cancel and after a confirm", function()
				load_mine({ waiting(11, { body = "see #12 #13" }), waiting(12), waiting(13) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local before = focus()
				dashboard.run("linked")
				assert(helpers.picker()):close()
				vim.wait(100)
				assert.same(before, focus())
				assert.same({}, opened)
				dashboard.run("linked")
				pick("acme/api#12  PR 12")
				assert.same(before, focus())
				assert.equals(12, opened[1].number)
			end)

			it("says so when the only #n is an issue", function()
				restore_gh()
				restore_gh = helpers.stub(require("prs.gh"), {
					graphql = function(_, _, cb)
						cb({ a1 = { issueOrPullRequest = { __typename = "Issue" } } }, nil)
					end,
				})
				local notes, restore_notes = helpers.capture_notifications()
				load_mine({ waiting(11, { body = "Closes #98" }) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				dashboard.run("linked")
				restore_notes()
				assert.same({}, opened)
				assert.equals("no PR is linked with this one", notes[#notes].message)
			end)
		end)

		describe("gp", function()
			it("is a default key of the sections, not of the strips", function()
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				assert.equals(1, vim.fn.maparg("gp", "n", false, true).buffer or 0)
				assert.equals(1, #vim.tbl_filter(function(m)
					return m.lhs == "gp"
				end, vim.api.nvim_buf_get_keymap(state().bufs.waiting_review, "n")))
			end)

			it("jumps to the row of the linked PR in the same section", function()
				load_mine({ waiting(11, { body = "see #13" }), waiting(12), waiting(13) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gp")
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
				assert.equals("PR 13", row_title())
				assert.equals("n", vim.api.nvim_get_mode().mode)
				assert.same({}, opened)
			end)

			it("jumps to the section that holds it", function()
				dashboard.open()
				answer("mine", {
					mine = {
						numbered(10, { review_decision = "CHANGES_REQUESTED", body = "see #11" }),
						waiting(11),
					},
				})
				answer("others", { requested = {}, reviewed = {} })
				answer("mentions", { mentions = {} })
				vim.api.nvim_set_current_win(state().wins.to_act)
				press("gp")
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
				assert.equals("PR 11", row_title())
				assert.same({}, opened)
			end)

			it("unfolds the repo group, the section and the column that hide it", function()
				helpers.setup({ dashboard = { keys = { fold_section = "gz", fold_column = "gc" } } })
				dashboard._reset()
				dashboard.open()
				answer("mine", { mine = { waiting(11), waiting(12) } })
				answer("others", {
					requested = { numbered(20, { author = "alice", body = "see " .. LINK_11 }) },
					reviewed = {},
				})
				answer("mentions", { mentions = {} })
				local function from_others()
					vim.api.nvim_set_current_win(state().wins.to_review)
					vim.api.nvim_win_set_cursor(0, { 1, 0 })
				end

				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("za")
				assert.equals(1, #section_lines("waiting_review"))
				from_others()
				press("gp")
				assert.equals("PR 11", row_title())
				assert.equals(2, #section_lines("waiting_review"))

				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gz")
				from_others()
				press("gp")
				assert.equals("PR 11", row_title())
				assert.equals(2, #section_lines("waiting_review"))

				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gc")
				assert.is_nil(state().wins.waiting_review)
				from_others()
				press("gp")
				assert.is_not_nil(state().wins.waiting_review)
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
				assert.equals("PR 11", row_title())
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end)

			it("opens a section the accordion keeps on one line", function()
				vim.o.lines = 26
				dashboard.open()
				local mine = { numbered(100, { review_decision = "CHANGES_REQUESTED", body = "see #204" }) }
				for i = 101, 103 do
					table.insert(mine, numbered(i, { review_decision = "CHANGES_REQUESTED" }))
				end
				for i = 201, 204 do
					table.insert(mine, numbered(i))
				end
				for i = 301, 304 do
					table.insert(mine, numbered(i, { is_draft = true }))
				end
				answer("mine", { mine = mine })
				answer("others", { requested = {}, reviewed = {} })
				answer("mentions", { mentions = {} })
				assert.is_true(state().accordion)
				assert.is_nil(state().wins.waiting_review)
				vim.api.nvim_set_current_win(state().wins.to_act)
				vim.api.nvim_win_set_cursor(0, { 1, 0 })
				press("gp")
				assert.is_not_nil(state().wins.waiting_review)
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
				assert.equals("PR 204", row_title())
				assert.is_nil(state().wins.to_act)
			end)

			it("opens a PR the dashboard does not show in a split, without asking GitHub", function()
				load_mine({ waiting(11, { body = "see https://github.com/acme/web/pull/7" }) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gp")
				assert.same({ { repo = "acme/web", number = 7, opts = { win = state().host_win, split = true } } }, opened)
				assert.equals(0, #graphql)
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			end)

			it("opens a #n the dashboard does not hold in a split, once GitHub says it is a PR", function()
				load_mine({ waiting(11, { body = "see #98" }) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gp")
				assert.equals(1, #graphql)
				assert.same({ { repo = "acme/api", number = 98, opts = { win = state().host_win, split = true } } }, opened)
			end)

			it("lists several first, jumps to the chosen one, and gives the focus back on cancel", function()
				load_mine({
					waiting(11, { body = "see #12 and #13 and https://github.com/acme/web/pull/7" }),
					waiting(12),
					waiting(13),
				})
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local before = focus()
				press("gp")
				local picker = assert(helpers.picker())
				picker:close()
				vim.wait(100)
				assert.same(before, focus())
				assert.same({}, opened)
				press("gp")
				pick("acme/api#13  PR 13")
				assert.equals("PR 13", row_title())
				assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
				assert.equals("n", vim.api.nvim_get_mode().mode)
				vim.api.nvim_win_set_cursor(0, { 1, 0 })
				press("gp")
				assert.equals(1, #graphql)
				pick("acme/web#7  Remote 7")
				assert.equals(7, opened[1].number)
				assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
			end)

			it("follows a stack, up and down", function()
				load_mine({
					waiting(11, { head = "a", base = "main" }),
					waiting(12, { head = "b", base = "a" }),
				})
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				local at = row_title()
				press("gp")
				assert.is_not.equals(at, row_title())
				press("gp")
				assert.equals(at, row_title())
			end)

			it("follows a PR that links here", function()
				load_mine({ waiting(11), waiting(12, { body = "stacked on #11" }) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				assert.equals("PR 11", row_title())
				press("gp")
				assert.equals("PR 12", row_title())
			end)

			it("says so on a row with no link", function()
				local notes, restore_notes = helpers.capture_notifications()
				load_mine({ waiting(11) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("gp")
				restore_notes()
				assert.equals("no PR is linked with this one", notes[#notes].message)
				assert.same({}, opened)
			end)

			it("is in the help", function()
				dashboard.open()
				answer_all()
				dashboard.help()
				local float = vim.api.nvim_get_current_buf()
				local text = table.concat(vim.api.nvim_buf_get_lines(float, 0, -1, false), "\n")
				assert.is_truthy(text:find("gp  ", 1, true))
				vim.cmd("close")
			end)
		end)

		describe("binding", function()
			it("binds both actions through dashboard.keys", function()
				helpers.setup({ dashboard = { keys = { linked = "gl", goto_linked = "gj" } } })
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				assert.equals(1, vim.fn.maparg("gl", "n", false, true).buffer)
				press("gl")
				assert.equals(12, opened[1].number)
				press("gj")
				assert.equals("PR 12", row_title())
			end)

			it("has a <Plug> mapping for both, and one for the PR buffer", function()
				vim.g.loaded_prs = nil
				vim.cmd("runtime plugin/prs.lua")
				for _, plug in ipairs({ "<Plug>(prs-dashboard-linked)", "<Plug>(prs-dashboard-goto_linked)", "<Plug>(prs-linked)" }) do
					assert.is_truthy(vim.fn.maparg(plug, "n") ~= "", plug)
				end
			end)

			it("lets <Plug>(prs-linked) act on the dashboard row, else on the PR buffer", function()
				load_mine({ waiting(11, { body = "see #12" }), waiting(12) })
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				require("prs.linked").at_cursor()
				assert.equals(12, opened[1].number)
				local restore = helpers.stub(require("prs.view"), {
					session = function()
						return { repo = "acme/api", pr = helpers.pr({ repo = "acme/api", number = 40, body = "see https://github.com/acme/api/pull/41" }) }
					end,
				})
				dashboard._reset()
				require("prs.linked").at_cursor()
				restore()
				assert.equals(41, opened[2].number)
			end)
		end)

		describe("from the PR buffer", function()
			it("lists the PRs of the dashboard that link here, and the stack", function()
				load_mine({ waiting(12, { body = "stacked on #11" }), waiting(14, { head = "child", base = "feature" }) })
				local pr = helpers.pr({ repo = "acme/api", number = 11, head = "feature", base = "main", body = "" })
				local list = require("prs.linked").of_session({ repo = "acme/api", pr = pr })
				local seen = {}
				for _, link in ipairs(list) do
					seen[link.number] = table.concat(link.notes, ",")
				end
				assert.same({ [12] = "links here", [14] = "stack child" }, seen)
				assert.equals("PR 12", vim.iter(list):find(function(l)
					return l.number == 12
				end).title)
			end)

			it("only reads the description when the dashboard is closed", function()
				local pr = helpers.pr({ repo = "acme/api", number = 11, body = "see #3" })
				local list = require("prs.linked").of_session({ repo = "acme/api", pr = pr })
				assert.same({ 3 }, vim.tbl_map(function(l)
					return l.number
				end, list))
			end)
		end)
	end)

	describe("accordion", function()
		---@param first integer
		---@param count integer
		---@param overrides table?
		---@return PrsInboxPr[]
		local function many(first, count, overrides)
			local list = {}
			for i = 0, count - 1 do
				table.insert(list, numbered(first + i, overrides))
			end
			return list
		end

		local function load_crowded()
			dashboard.open()
			local mine = many(100, 4, { review_decision = "CHANGES_REQUESTED" })
			vim.list_extend(mine, many(200, 4))
			vim.list_extend(mine, many(300, 4, { is_draft = true }))
			answer("mine", { mine = mine })
			answer("others", { requested = many(400, 4, { author = "alice" }), reviewed = {} })
			answer("mentions", { mentions = {} })
		end

		---@param id string
		---@return string
		local function collapsed_text(id)
			local label = assert(state().labels["collapsed:" .. id], "no collapsed line for " .. id)
			return vim.api.nvim_buf_get_lines(label.buf, 0, 1, false)[1]
		end

		---@return string[] ids of the sections that have a line and no float
		local function collapsed_ids()
			local ids = {}
			for key in pairs(state().labels) do
				local id = key:match("^collapsed:(.+)$")
				if id then
					table.insert(ids, id)
				end
			end
			table.sort(ids)
			return ids
		end

		before_each(function()
			vim.o.lines = 26
		end)

		it("draws a folded section in PrsDashboardFolded, not in the faint color of the lines around it", function()
			load_crowded()
			local label = assert(state().labels["collapsed:waiting_review"])
			local marks = vim.api.nvim_buf_get_extmarks(label.buf, -1, 0, -1, { details = true })
			local groups = vim.tbl_map(function(mark)
				return mark[4].hl_group
			end, marks)
			assert.is_true(vim.tbl_contains(groups, "PrsDashboardFolded"))
			assert.is_false(vim.tbl_contains(groups, "PrsDashboardGroup"))
			local folded = vim.api.nvim_get_hl(0, { name = "PrsDashboardFolded" })
			assert.equals("PrsDashboardBorder", folded.link)
		end)

		it("folds nothing when every section fits", function()
			vim.o.lines = 60
			load_crowded()
			assert.same({}, collapsed_ids())
			assert.is_false(state().accordion or false)
		end)

		it("folds the sections not focused into one line, and opens the focused one", function()
			load_crowded()
			assert.is_true(state().accordion)
			assert.is_not_nil(state().wins.to_act)
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
			assert.is_nil(state().wins.waiting_review)
			assert.is_truthy(collapsed_text("waiting_review"):find("▸ Waiting review (4)", 1, true))
			assert.is_truthy(vim.tbl_contains(collapsed_ids(), "drafts"))
			for _, win in pairs(state().wins) do
				local config = vim.api.nvim_win_get_config(win)
				assert.is_true(config.height + 2 >= require("prs.dashboard_adapter").MIN_HEIGHT)
			end
		end)

		it("never scrolls an open section whose rows fit", function()
			load_crowded()
			for id, win in pairs(state().wins) do
				local height = vim.api.nvim_win_get_height(win)
				local text = vim.api.nvim_win_text_height(win, {}).all
				assert.is_true(text <= height, id .. " would scroll")
			end
		end)

		it("opens a folded section at once with <C-j>, and folds the one left", function()
			load_crowded()
			vim.api.nvim_win_set_cursor(0, { 3, 0 })
			press("<C-j>")
			assert.equals("n", vim.api.nvim_get_mode().mode)
			assert.is_not_nil(state().wins.waiting_review)
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			assert.is_nil(state().wins.to_act)
			assert.is_truthy(collapsed_text("to_act"):find("▸ To act (4)", 1, true))
			assert.is_nil(state().labels["collapsed:waiting_review"])
			press("<C-k>")
			assert.equals(state().wins.to_act, vim.api.nvim_get_current_win())
			assert.same({ 3, 0 }, vim.api.nvim_win_get_cursor(0))
		end)

		it("walks every section with <C-j>, folded or not, down to the last of the column", function()
			load_crowded()
			for _, id in ipairs({ "waiting_review", "drafts" }) do
				press("<C-j>")
				assert.equals(state().wins[id], vim.api.nvim_get_current_win())
			end
			press("<C-j>")
			assert.equals(state().wins.drafts, vim.api.nvim_get_current_win())
		end)

		it("reaches the other column with <C-l>, folded or not", function()
			load_crowded()
			press("<C-l>")
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			press("<C-h>")
			assert.is_true(vim.tbl_contains({ "to_act", "waiting_review", "drafts" }, select(2, dashboard.pr_at_cursor())))
		end)

		it("keeps the last section of the other column open while the focus is in this one", function()
			load_crowded()
			press("<C-l>")
			press("<C-h>")
			assert.is_not_nil(state().wins.to_review)
		end)

		it("works in one column too, mine first", function()
			helpers.setup({ dashboard = { stack_below = 200 } })
			load_crowded()
			assert.is_true(state().stacked)
			assert.is_true(state().accordion)
			press("<C-j>")
			assert.equals(state().wins.waiting_review, vim.api.nvim_get_current_win())
			for _ = 1, 6 do
				press("<C-j>")
			end
			assert.equals(state().wins.to_review, vim.api.nvim_get_current_win())
			assert.is_nil(state().wins.drafts)
		end)

		it("hides the sections off view behind a +N hidden line, and moves to them", function()
			helpers.setup({ dashboard = { stack_below = 200 } })
			vim.o.lines = 30
			load_crowded()
			local text = {}
			for id, label in pairs(state().labels) do
				if vim.startswith(id, "hidden:") then
					table.insert(text, vim.api.nvim_buf_get_lines(label.buf, 0, -1, false)[1])
				end
			end
			assert.is_true(#text > 0)
			assert.is_truthy(text[1]:find("^ %+%d+ hidden$"))
			local hidden = vim.tbl_filter(function(id)
				return state().wins[id] == nil
			end, { "waiting_review", "ready", "ci_failing", "drafts" })
			assert.is_true(#hidden > 0)
			local before = vim.api.nvim_get_current_win()
			for _ = 1, 10 do
				press("<C-j>")
			end
			assert.is_not.equals(before, vim.api.nvim_get_current_win())
			assert.is_true(vim.api.nvim_win_is_valid(vim.api.nvim_get_current_win()))
		end)

		it("shows the dot of what changed in a folded section", function()
			local restore = helpers.stub(require("prs.seen"), {
				is_unseen = function()
					return true
				end,
			})
			load_crowded()
			restore()
			assert.is_truthy(collapsed_text("waiting_review"):find("●4", 1, true))
			assert.is_truthy(collapsed_text("drafts"):find("●4", 1, true))
		end)

		it("shows no dot in a folded section when nothing changed", function()
			local restore = helpers.stub(require("prs.seen"), {
				is_unseen = function()
					return false
				end,
			})
			load_crowded()
			restore()
			assert.is_nil(collapsed_text("waiting_review"):find("●", 1, true))
		end)

		it("gives the focus back exactly after the menu, a fold and a fold in the accordion", function()
			load_crowded()
			vim.api.nvim_win_set_cursor(0, { 2, 0 })
			local win = vim.api.nvim_get_current_win()
			local restore = helpers.stub(require("honcho"), { menu = function() end })
			press("<CR>")
			restore()
			assert.same({ win, { 2, 0 }, "n" }, { vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0), vim.api.nvim_get_mode().mode })
		end)

		it("keeps the size and the data of a section when the window size makes the accordion go away", function()
			load_crowded()
			vim.o.lines = 70
			vim.api.nvim_exec_autocmds("VimResized", {})
			helpers.wait_for(function()
				return #collapsed_ids() == 0
			end)
			assert.same({}, collapsed_ids())
			assert.is_not_nil(state().wins.waiting_review)
		end)
	end)

	describe("preview", function()
		local function visible()
			local win = state().preview_win
			return win ~= nil and vim.api.nvim_win_is_valid(win)
		end

		it("is toggled by P, kept for the dashboard, and gives the focus back exactly", function()
			dashboard.open()
			answer_all()
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			local win = vim.api.nvim_get_current_win()
			assert.is_true(visible())
			press("P")
			assert.is_false(visible())
			assert.same({ win, { 1, 0 }, "n" }, { vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0), vim.api.nvim_get_mode().mode })
			press("P")
			assert.is_true(visible())
			assert.same({ win, { 1, 0 }, "n" }, { vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0), vim.api.nvim_get_mode().mode })
		end)

		it("stays hidden through a refresh and a resize, until P", function()
			dashboard.open()
			answer_all()
			press("P")
			dashboard.refresh({ silent = true })
			answer_all()
			vim.o.lines = 40
			vim.api.nvim_exec_autocmds("VimResized", {})
			vim.wait(50, function()
				return false
			end)
			assert.is_false(visible())
		end)

		it("is an action of the menu, bindable and with a <Plug> mapping", function()
			helpers.setup({ dashboard = { keys = { preview = "gp" } } })
			dashboard.open()
			answer_all()
			press("gp")
			assert.is_false(visible())
			dashboard.run("preview")
			assert.is_true(visible())
			vim.cmd("runtime plugin/prs.lua")
			assert.is_truthy(vim.fn.maparg("<Plug>(prs-dashboard-preview)", "n") ~= "")
		end)

		it("is in the View section of the menu", function()
			local menus = {}
			local restore = helpers.stub(require("honcho"), {
				menu = function(title, items)
					table.insert(menus, items)
				end,
			})
			dashboard.open()
			answer_all()
			press("<CR>")
			restore()
			local labels = vim.tbl_map(function(item)
				return item.label
			end, menus[1])
			assert.is_true(vim.tbl_contains(labels, "Toggle the preview"))
			local view_at = vim.fn.index(labels, require("honcho").separator("View").label)
			assert.is_true(vim.fn.index(labels, "Toggle the preview") > view_at)
		end)

		it("keeps its minimum height while the sections fold", function()
			vim.o.lines = 26
			dashboard.open()
			answer("mine", { mine = { numbered(1), numbered(2), numbered(3), numbered(4), numbered(5), numbered(6) } })
			answer("others", { requested = { numbered(9, { author = "alice" }) }, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.is_true(visible())
			assert.is_true(vim.api.nvim_win_get_height(state().preview_win) >= 6)
		end)

		it("goes with hide_when_small when the sections do not fit, and P brings it back", function()
			helpers.setup({ dashboard = { preview = { hide_when_small = true } } })
			vim.o.lines = 26
			dashboard.open()
			local mine = {}
			for i = 1, 12 do
				table.insert(mine, numbered(i))
			end
			answer("mine", { mine = mine })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.is_false(visible())
			press("P")
			assert.is_true(visible())
			press("P")
			assert.is_false(visible())
		end)

		it("is validated: a min_height under 4 or not a number, and a non boolean hide_when_small", function()
			local config = require("prs.config")
			local notes, restore = helpers.capture_notifications()
			config.setup({ dashboard = { preview = { min_height = 2, hide_when_small = "yes" } } })
			assert.same({ min_height = 8, hide_when_small = false }, config.options.dashboard.preview)
			assert.equals(2, #notes)
			config.setup({ dashboard = { preview = { min_height = "tall" } } })
			assert.equals(8, config.options.dashboard.preview.min_height)
			config.setup({ dashboard = { preview = { min_height = 10, hide_when_small = true } } })
			restore()
			assert.same({ min_height = 10, hide_when_small = true }, config.options.dashboard.preview)
			config.setup({})
			assert.same({ min_height = 8, hide_when_small = false }, config.options.dashboard.preview)
		end)
	end)

	describe("emoji", function()
		it("shows :sparkles: as the emoji in the rows, whole at the width of the section", function()
			dashboard.open()
			answer("mine", { mine = { numbered(11, { title = ":sparkles: shiny new thing" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			local line = section_lines("waiting_review")[1]
			assert.is_truthy(line:find("✨ shiny new thing", 1, true))
			assert.equals(
				vim.api.nvim_win_get_width(state().wins.waiting_review),
				vim.fn.strdisplaywidth(line)
			)
		end)
	end)

	describe("disabled Ready to merge", function()
		it("leaves the PRs in Waiting review", function()
			helpers.setup({ dashboard = { disable = { "ready" } } })
			dashboard.open()
			answer("mine", { mine = { numbered(11, { review_decision = "APPROVED" }) } })
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.is_nil(state().wins.ready)
			assert.is_truthy(section_lines("waiting_review")[1]:find("PR 11", 1, true))
		end)
	end)

	describe("auto refresh", function()
		it("runs a timer only while the dashboard shows, and no timer outlives it", function()
			dashboard.open()
			local timer = assert(dashboard._timer())
			dashboard._reset()
			assert.is_true(timer:is_closing())
			assert.is_nil(dashboard._timer())
		end)

		it("stops the timer when no window shows the buffer, and starts it again", function()
			dashboard.open()
			assert.is_not_nil(dashboard._timer())
			vim.cmd("enew")
			dashboard._sync()
			assert.is_nil(dashboard._timer())
			vim.cmd("buffer " .. dashboard.NAME)
			dashboard._sync()
			assert.is_not_nil(dashboard._timer())
		end)

		it("refreshes silently when the data is older than the option, and keeps what is shown", function()
			load_mine({ waiting(11) })
			dashboard._state().updated_at = os.time() - 6 * 60
			dashboard._tick()
			assert.equals(2, #fetches)
			assert.same({ "PR 11" }, { section_lines("waiting_review")[1]:match("PR 11") })
			answer("mine", nil, { category = "gh", message = "boom" })
			assert.is_truthy(section_lines("waiting_review")[1]:find("PR 11", 1, true))
			answer("others", { requested = {}, reviewed = {} })
			answer("mentions", { mentions = {} })
			assert.is_true(os.time() - state().updated_at < 5)
		end)

		it("validates dashboard.focus_refresh: 5 by default, a bad value is reported and 5 is used", function()
			local config = require("prs.config")
			assert.equals(5, config.options.dashboard.focus_refresh)
			assert.equals(5, config.options.dashboard.refresh)
			local notes, restore_notes = helpers.capture_notifications()
			for _, bad in ipairs({ -1, "soon" }) do
				helpers.setup({ dashboard = { focus_refresh = bad } })
				assert.equals(5, config.options.dashboard.focus_refresh)
			end
			restore_notes()
			assert.equals(2, #notes)
			helpers.setup({ dashboard = { focus_refresh = 0 } })
			assert.equals(0, config.options.dashboard.focus_refresh)
		end)

		it("does not refresh a young dashboard, and the timer stays off with dashboard.refresh = 0", function()
			load_mine({ waiting(11) })
			dashboard._tick()
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(1, #fetches)
			helpers.setup({ dashboard = { refresh = 0 } })
			dashboard._state().updated_at = os.time() - 3600
			dashboard._tick()
			assert.equals(1, #fetches)
		end)

		it("still refreshes a stale dashboard on FocusGained with dashboard.refresh = 0", function()
			load_mine({ waiting(11) })
			helpers.setup({ dashboard = { refresh = 0 } })
			dashboard._state().updated_at = os.time() - 3600
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(2, #fetches)
		end)

		it("does not refresh on FocusGained when the cursor is outside the dashboard", function()
			load_mine({ waiting(11) })
			dashboard._state().updated_at = os.time() - 3600
			local host = dashboard._state().host.views and next(dashboard._state().host.views)
			vim.cmd("noautocmd vsplit | noautocmd enew")
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(1, #fetches)
			if host then
				vim.cmd("noautocmd call win_gotoid(" .. host .. ")")
			end
		end)

		it("refreshes when the cursor enters a stale dashboard from another window", function()
			load_mine({ waiting(11) })
			local host = next(dashboard._state().host.views)
			vim.cmd("vsplit | enew")
			local other = vim.api.nvim_get_current_win()
			dashboard._state().updated_at = os.time() - 8 * 60
			helpers.setup({ dashboard = { focus_refresh = 7 } })
			vim.api.nvim_set_current_win(host)
			vim.wait(50)
			assert.equals(2, #fetches)
			vim.api.nvim_win_close(other, true)
		end)

		it("does not refresh when the cursor enters a dashboard refreshed less than focus_refresh ago", function()
			load_mine({ waiting(11) })
			local host = next(dashboard._state().host.views)
			vim.cmd("vsplit | enew")
			local other = vim.api.nvim_get_current_win()
			dashboard._state().updated_at = os.time() - 6 * 60
			helpers.setup({ dashboard = { focus_refresh = 7 } })
			vim.api.nvim_set_current_win(host)
			vim.wait(50)
			assert.equals(1, #fetches)
			vim.api.nvim_win_close(other, true)
		end)

		it("refreshes on FocusGained when the data is older than dashboard.focus_refresh", function()
			load_mine({ waiting(11) })
			dashboard._state().updated_at = os.time() - 120
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(1, #fetches)
			dashboard._state().updated_at = os.time() - 6 * 60
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(2, #fetches)
		end)

		it("follows a custom dashboard.focus_refresh, and 0 turns the focus refresh off", function()
			helpers.setup({ dashboard = { focus_refresh = 1 } })
			load_mine({ waiting(11) })
			dashboard._state().updated_at = os.time() - 120
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(2, #fetches)
			answer_all()
			helpers.setup({ dashboard = { focus_refresh = 0 } })
			dashboard._state().updated_at = os.time() - 3600
			vim.api.nvim_exec_autocmds("FocusGained", {})
			assert.equals(2, #fetches)
			dashboard._tick()
			assert.equals(3, #fetches)
		end)

		it("drops a refresh asked again while the last one still loads", function()
			dashboard.REFRESH_DEBOUNCE_MS = 1000
			dashboard.open()
			assert.equals(1, #fetches)
			press("R")
			press("R")
			assert.equals(1, #fetches)
			answer_all()
			press("R")
			assert.equals(2, #fetches)
		end)

		it("shows how old the data is in the header", function()
			load_mine({ waiting(11) })
			assert.is_truthy(select(2, header()):find("updated just now", 1, true))
			dashboard._state().updated_at = os.time() - 150
			dashboard._tick()
			assert.is_truthy(select(2, header()):find("updated 2m ago", 1, true))
		end)

		describe("rate limit", function()
			local ratelimit = require("prs.ratelimit")
			local limit = { category = "gh api", message = "gh: API rate limit already exceeded for user ID 1." }

			before_each(function()
				ratelimit._reset()
				helpers.capture_notifications()
			end)

			after_each(function()
				ratelimit._reset()
			end)

			it("says so in the header, with the retry time, and not once it is cleared", function()
				load_mine({ waiting(11) })
				ratelimit.hit(limit)
				dashboard._tick()
				local _, text = header()
				assert.is_truthy(text:find("rate limited, retry at %d%d:%d%d"))
				ratelimit.observe(nil)
				dashboard._tick()
				_, text = header()
				assert.is_nil(text:find("rate limited", 1, true))
			end)

			it("pauses the timer refresh and the FocusGained refresh, then resumes", function()
				load_mine({ waiting(11) })
				dashboard._state().updated_at = os.time() - 3600
				ratelimit.hit(limit)
				dashboard._tick()
				vim.api.nvim_exec_autocmds("FocusGained", {})
				assert.equals(1, #fetches)
				ratelimit._reset()
				ratelimit.hit(limit, os.time() - 120)
				dashboard._tick()
				assert.equals(2, #fetches)
			end)

			it("keeps what is shown when the rest of a refresh is skipped", function()
				load_mine({ waiting(11) })
				dashboard._state().updated_at = os.time() - 3600
				dashboard._tick()
				ratelimit.hit(limit)
				answer("mine", nil, limit)
				answer("others", nil, ratelimit.skipped())
				answer("mentions", nil, ratelimit.skipped())
				assert.is_truthy(section_lines("waiting_review")[1]:find("PR 11", 1, true))
				assert.is_truthy(select(2, header()):find("rate limited", 1, true))
			end)

			it("lets R try at once, keeping the data, and the back-off grows if it fails", function()
				load_mine({ waiting(11) })
				ratelimit.hit(limit)
				local first = ratelimit.retry_at()
				press("R")
				assert.equals(2, #fetches)
				assert.is_truthy(section_lines("waiting_review")[1]:find("PR 11", 1, true))
				ratelimit.hit(limit)
				answer("mine", nil, limit)
				assert.is_true(ratelimit.retry_at() >= first + 59)
				assert.is_truthy(section_lines("waiting_review")[1]:find("PR 11", 1, true))
			end)

			it("is not stacked: a refresh asked while one loads is dropped, a stale one is cancelled", function()
				local cancelled = 0
				helpers.stub(inbox, {
					fetch = function(on_request)
						table.insert(fetches, on_request)
						return function()
							cancelled = cancelled + 1
						end
					end,
				})
				dashboard.REFRESH_DEBOUNCE_MS = 60000
				dashboard.open()
				press("R")
				press("R")
				assert.equals(1, #fetches)
				dashboard.REFRESH_DEBOUNCE_MS = 0
				press("R")
				assert.equals(2, #fetches)
				assert.equals(1, cancelled)
			end)

			it("cancels the queue when the dashboard closes", function()
				local cancelled = 0
				helpers.stub(inbox, {
					fetch = function()
						return function()
							cancelled = cancelled + 1
						end
					end,
				})
				dashboard.open()
				dashboard._reset()
				assert.equals(1, cancelled)
			end)
		end)
	end)

	describe("format_row", function()
		local style = require("prs.style")
		local now = os.time({ year = 2026, month = 12, day = 3, hour = 12 })

		it("fills the width exactly, with the right part last", function()
			local row = dashboard.format_row(inbox_pr({ ci = "success", open_threads = 3 }), 60, now)
			assert.equals(60, vim.fn.strdisplaywidth(row.text))
			assert.is_truthy(row.text:find("^Fix login"))
			assert.is_nil(row.text:find("#1", 1, true))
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

		describe("per-section columns", function()
			local function item(pr, opts)
				return { pr = pr, opts = opts or {} }
			end

			local function render(items, width)
				local slots = dashboard.section_slots(items, width, now)
				local rows = {}
				for i, it in ipairs(items) do
					rows[i] = dashboard.format_row(it.pr, width, now, vim.tbl_extend("force", it.opts, { slots = slots }))
				end
				return rows, slots
			end

			it("gives an unused column no width", function()
				local items = { item(inbox_pr()), item(inbox_pr()) }
				local rows, slots = render(items, 40)
				assert.is_nil(slots.ci)
				assert.is_nil(slots.threads)
				assert.is_nil(slots.badge)
				assert.equals(40, vim.fn.strdisplaywidth(rows[1].text))
				assert.is_truthy(rows[1].text:find("%s2d$"))
				assert.is_truthy(rows[1].text:find("^Fix login"))
			end)

			it("gives the title the room of the unused columns", function()
				local long = { title = string.rep("a", 38) }
				local rows = render({ item(inbox_pr(long)) }, 44)
				local plain = dashboard.format_row(inbox_pr(long), 44, now)
				assert.is_nil(plain.text:find(string.rep("a", 38), 1, true))
				assert.is_truthy(rows[1].text:find(string.rep("a", 38), 1, true))
			end)

			it("keeps a column used by one row blank on the others", function()
				local rows, slots = render({ item(inbox_pr({ ci = "success" })), item(inbox_pr()) }, 40)
				assert.is_truthy(slots.ci)
				assert.equals(40, vim.fn.strdisplaywidth(rows[2].text))
				local first = rows[1].text:find("✓", 1, true)
				assert.is_truthy(first)
				assert.is_nil(rows[2].text:find("✓", 1, true))
				assert.equals(
					vim.fn.strdisplaywidth(rows[1].text:sub(1, first - 1)),
					vim.fn.strdisplaywidth(rows[2].text:sub(1, first - 1))
				)
				assert.is_truthy(rows[1].text:find("2d$"))
				assert.is_truthy(rows[2].text:find("2d$"))
			end)

			it("sizes a column by its widest value", function()
				local rows, slots = render({
					item(inbox_pr(), { badge = 2 }),
					item(inbox_pr(), { badge = 12 }),
				}, 40)
				assert.equals(vim.fn.strdisplaywidth(dashboard.icon("badge")) + 2, slots.badge)
				assert.is_truthy(rows[1].text:find(" ↩2 ", 1, true))
				assert.is_truthy(rows[2].text:find("↩12 ", 1, true))
			end)

			it("ends with the age, right-aligned", function()
				local rows = render({ item(inbox_pr({ ci = "failure", open_threads = 3 })), item(inbox_pr()) }, 40)
				for _, row in ipairs(rows) do
					assert.equals(40, vim.fn.strdisplaywidth(row.text))
					assert.is_truthy(row.text:find("2d$"))
				end
			end)

			it("moves the stack markers into the right block", function()
				local items = {
					item(inbox_pr(), { position = 2, total = 3, blocked = true, warn = true, author = "bob" }),
					item(inbox_pr(), { position = 1, total = 3 }),
				}
				local rows, slots = render(items, 60)
				assert.is_truthy(slots.position and slots.blocked and slots.warn)
				local text = rows[1].text
				local right = text:find("2/3", 1, true)
				assert.is_truthy(right)
				assert.is_true(right > text:find("@bob", 1, true))
				assert.is_true(text:find("⊘", 1, true) > right)
				assert.is_true(text:find("⚠", 1, true) > text:find("⊘", 1, true))
				assert.is_nil(rows[2].text:find("⊘", 1, true))
			end)

			it("drops the lowest priority stack columns first when narrow", function()
				local items = {
					item(inbox_pr(), { position = 2, total = 3, blocked = true, warn = true }),
				}
				local _, wide = render(items, 60)
				assert.is_truthy(wide.position and wide.blocked and wide.warn)
				local _, narrow = render(items, 22)
				assert.is_nil(narrow.blocked)
				assert.is_truthy(narrow.position)
				local _, tight = render(items, 16)
				assert.is_nil(tight.blocked)
				assert.is_nil(tight.warn)
				assert.is_nil(tight.position)
			end)

			it("highlights the right columns where they are", function()
				local items = {
					item(inbox_pr({ ci = "failure", open_threads = 1 }), { blocked = true, new = true }),
				}
				local rows = render(items, 50)
				local text, seen_hl = rows[1].text, {}
				for _, span in ipairs(rows[1].spans) do
					seen_hl[span[3]] = text:sub(span[1] + 1, span[2])
				end
				assert.equals(dashboard.icon("blocked"), seen_hl.PrsDashboardBlocked)
				assert.equals(dashboard.icon("new"), seen_hl.PrsDashboardNew)
				assert.equals(dashboard.icon("ci", "failure"), seen_hl[require("prs.style").CHECKS.failure.hl])
				assert.is_truthy(seen_hl.DiagnosticWarn:find("1", 1, true))
			end)

			it("dims a context row in the same columns", function()
				local items = { item(inbox_pr({ ci = "success" })), item(inbox_pr(), { context = true }) }
				local rows = render(items, 40)
				assert.equals(vim.fn.strdisplaywidth(rows[1].text), vim.fn.strdisplaywidth(rows[2].text))
				assert.same({ { 0, #rows[2].text, "Comment" } }, rows[2].spans)
			end)

			it("leaves a row without slots as before", function()
				local row = dashboard.format_row(inbox_pr(), 40, now, { position = 1, total = 3, blocked = true })
				assert.equals(40, vim.fn.strdisplaywidth(row.text))
				assert.is_truthy(row.text:find("1/3 ⊘", 1, true))
			end)
		end)
	end)

	describe("opening a PR buffer for real", function()
		local restore_fetch, host, dash_buf

		before_each(function()
			restore_fetch = helpers.stub(pr_api, {
				fetch = function(_, number, callback)
					vim.schedule(function()
						callback(vim.tbl_extend("force", helpers.pr(), { number = number }), nil)
					end)
				end,
			})
			dashboard.open()
			answer_all()
			host = state().host_win
			dash_buf = vim.api.nvim_win_get_buf(host)
			vim.api.nvim_set_current_win(state().wins.to_act)
		end)

		after_each(function()
			restore_fetch()
		end)

		---@return integer
		local function normal()
			return #vim.tbl_filter(function(win)
				return vim.api.nvim_win_get_config(win).relative == ""
			end, vim.api.nvim_tabpage_list_wins(0))
		end

		it("`split` adds one window and keeps the dashboard in the host window", function()
			local before = normal()
			dashboard.run("split")
			helpers.wait_for(function()
				return normal() == before + 1
			end)
			assert.equals(dash_buf, vim.api.nvim_win_get_buf(host))
		end)

		it("opens a split with <CR><CR>: the menu starts on the split item", function()
			helpers.snacks()
			local before = normal()
			press("<CR>")
			local picker = assert(helpers.picker())
			helpers.picker_action(picker, "confirm")
			helpers.wait_for(function()
				return normal() == before + 1
			end)
			assert.equals(dash_buf, vim.api.nvim_win_get_buf(host))
			helpers.close_pickers()
		end)

		describe("Preview", function()
			local peek = require("prs.peek")
			local ZINDEX = 40
			local section, old_termguicolors

			---@return integer? win the float of the preview
			local function peek_win()
				for _, win in ipairs(vim.api.nvim_list_wins()) do
					if peek.is(win) then
						return win
					end
				end
			end

			local function open_peek()
				dashboard.run("peek")
				helpers.wait_for(function()
					local win = peek_win()
					return win ~= nil and require("prs.view").session(vim.api.nvim_win_get_buf(win)) ~= nil
				end)
				return assert(peek_win())
			end

			before_each(function()
				helpers.snacks()
				old_termguicolors = vim.o.termguicolors
				vim.o.termguicolors = true
				section = vim.api.nvim_get_current_win()
				vim.api.nvim_win_set_cursor(section, { 1, 0 })
			end)

			after_each(function()
				peek.close()
				vim.o.termguicolors = old_termguicolors
			end)

			it("shows the PR buffer in a float above the dashboard, over a backdrop", function()
				local win = open_peek()
				local config = vim.api.nvim_win_get_config(win)
				assert.is_true(config.zindex > vim.api.nvim_win_get_config(section).zindex)
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.is_truthy(config.title[1][1]:find("acme/api#10", 1, true))
				local backdrop = vim.iter(vim.api.nvim_list_wins()):find(function(other)
					return vim.bo[vim.api.nvim_win_get_buf(other)].filetype == "snacks_win_backdrop"
				end)
				assert.is_not_nil(backdrop)
				assert.is_true(vim.api.nvim_win_get_config(backdrop).zindex < config.zindex)
			end)

			for _, key in ipairs({ "q", "<Esc>" }) do
				it(key .. " closes it and gives the focus back exactly", function()
					open_peek()
					press(key)
					assert.is_nil(peek_win())
					assert.equals(section, vim.api.nvim_get_current_win())
					assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(section))
					assert.equals("n", vim.api.nvim_get_mode().mode)
				end)
			end

			it("gb closes it and opens the PR in the main area", function()
				local restore = helpers.stub(require("prs.hover"), {
					pr_under_cursor = function()
						return "acme/api", 11
					end,
				})
				local win = open_peek()
				local before = normal()
				vim.api.nvim_set_current_win(win)
				press("gb")
				restore()
				helpers.wait_for(function()
					return normal() == before + 1
				end)
				assert.is_nil(peek_win())
				assert.equals(dash_buf, vim.api.nvim_win_get_buf(host))
			end)

			it("opens the <CR> menu above it, and gives the focus back to it", function()
				local win = open_peek()
				local cursor = vim.api.nvim_win_get_cursor(win)
				press("<CR>")
				local picker = assert(helpers.picker())
				local menu_win = vim.api.nvim_get_current_win()
				assert.not_equals(win, menu_win)
				assert.is_true(vim.api.nvim_win_get_config(menu_win).zindex > ZINDEX)
				picker:close()
				vim.wait(100)
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.same(cursor, vim.api.nvim_win_get_cursor(win))
				assert.equals("n", vim.api.nvim_get_mode().mode)
			end)

			it("opens the K float above it, and gives the focus back to it", function()
				local win = open_peek()
				local hover = require("prs.hover")
				hover.show_pr(helpers.pr(), false)
				hover.show_pr(helpers.pr(), true)
				local float = vim.api.nvim_get_current_win()
				assert.not_equals(win, float)
				assert.is_true(vim.api.nvim_win_get_config(float).zindex > ZINDEX)
				press("<C-w>c")
				assert.is_false(vim.api.nvim_win_is_valid(float))
				assert.equals(win, vim.api.nvim_get_current_win())
				assert.is_true(peek.is(win))
			end)

			it("stays centered when the screen is resized", function()
				local win = open_peek()
				local columns, lines = vim.o.columns, vim.o.lines
				vim.o.columns, vim.o.lines = 120, 40
				vim.api.nvim_exec_autocmds("VimResized", {})
				helpers.wait_for(function()
					return vim.api.nvim_win_get_config(win).width < columns
				end)
				local config = vim.api.nvim_win_get_config(win)
				assert.is_true(math.abs(config.col * 2 + config.width + 2 - vim.o.columns) <= 1)
				assert.is_true(math.abs(config.row * 2 + config.height + 2 - vim.o.lines) <= 2)
				vim.o.columns, vim.o.lines = columns, lines
			end)

			it("is bound through dashboard.keys.peek", function()
				helpers.setup({ dashboard = { keys = { peek = "gP" } } })
				dashboard.open()
				answer_all()
				vim.api.nvim_set_current_win(state().wins.to_act)
				press("gP")
				assert.is_not_nil(open_peek())
			end)
		end)
	end)
end)
