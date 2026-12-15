local dashboard = require("prs.dashboard")
local helpers = require("tests.helpers")
local inbox = require("prs.inbox")
local layout = require("prs.dashboard_layout")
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
	local model = assert(dashboard._state())
	local view = assert(dashboard._view())
	return setmetatable({}, {
		__index = function(_, key)
			if view[key] ~= nil then
				return view[key]
			end
			return model[key]
		end,
	})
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
			assert.equals(" To review (1) ", section_title("to_review"))
		end)

		it("writes the repo, number, title, CI, threads and age of each row", function()
			dashboard.open()
			answer_all()
			local line = section_lines("to_act")[1]
			assert.is_truthy(line:find("#10 PR 10", 1, true))
			assert.is_truthy(line:find("✗", 1, true))
			assert.is_truthy(line:find(require("prs.style").THREAD_COUNT_ICON .. "2", 1, true))
			assert.is_truthy(section_lines("to_review")[1]:find("#20", 1, true))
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
			assert.equals("api ", above[1][1][1])
			assert.equals("PrsDashboardRepo", above[1][1][2])
			assert.equals("PrsDashboardRule", above[2][1][2])
			assert.equals("web ", above[3][1][1])
			assert.is_nil(above[4])
			assert.same(
				{ 11, 13, 12 },
				vim.tbl_map(function(pr)
					return pr.number
				end, state().shown.waiting_review)
			)
			assert.is_truthy(section_lines("waiting_review")[3]:find("#12 PR 12", 1, true))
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
			assert.equals(2 + 2 + 2, vim.api.nvim_win_get_height(state().wins.to_review) + 2)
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
			local hidden, shown = layout.overflow(
				layout.plan(vim.tbl_map(function(pr)
					return { repo = pr.repo, old = false }
				end, state().shown.to_review)),
				height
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
			assert.is_truthy(section_lines("to_act")[1]:find("#10", 1, true))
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
			assert.is_truthy(section_lines("to_review")[1]:find("#20", 1, true))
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
			{ title = "Team PRs", query = 'is:pr (repo:a/b OR repo:c/d) "x"', column = "others", group = "wait" }

		before_each(function()
			require("prs.config").setup({ dashboard = { sections = { team } } })
		end)

		it("shows a loading line, then the PRs of its own request, with the same rows", function()
			dashboard.open()
			assert.same({ "Loading…" }, section_lines("custom_1"))
			assert.is_truthy(section_title("custom_1"):find("Team PRs", 1, true))
			answer("custom_1", { custom_1 = { numbered(30, { author = "bob" }) } })
			assert.is_truthy(section_lines("custom_1")[1]:find("#30 PR 30", 1, true))
			assert.equals(" Team PRs (1) ", section_title("custom_1"))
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
			assert.is_truthy(section_lines("to_review")[1]:find("#20", 1, true))
			assert.is_truthy(section_lines("custom_1")[1]:find("#20", 1, true))
		end)

		it("breaks only its own section when its request fails", function()
			dashboard.open()
			answer_all()
			answer("custom_1", nil, { category = "GraphQL Error", message = "Could not parse the search" })
			assert.same({ "Could not parse the search" }, section_lines("custom_1"))
			assert.is_truthy(section_title("custom_1"):find("error", 1, true))
			assert.is_truthy(section_lines("to_act")[1]:find("#10", 1, true))
		end)

		it("is hidden when it is empty", function()
			dashboard.open()
			answer_all()
			answer("custom_1", { custom_1 = {} })
			assert.is_nil(state().wins.custom_1)
		end)

		it("keeps the order of its search and puts the age step before the first old PR", function()
			dashboard.open()
			local fresh = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 86400)
			local old = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 20 * 86400)
			answer_all()
			answer("custom_1", {
				custom_1 = {
					numbered(31, { author = "bob", created_at = fresh }),
					numbered(32, { author = "bob", created_at = old }),
					numbered(33, { author = "bob", created_at = old }),
				},
			})
			assert.same(
				{ 31, 32, 33 },
				vim.tbl_map(function(pr)
					return pr.number
				end, state().shown.custom_1)
			)
			local above = virt_lines_above("custom_1")
			assert.equals("older than a week", vim.trim(above[2][1][1]))
			assert.equals(1, #above[2])
			assert.equals("PrsDashboardRule", above[3][1][2])
			assert.equals(vim.api.nvim_win_get_width(state().wins.custom_1), vim.fn.strdisplaywidth(above[2][1][1]))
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
			assert.is_truthy(section_lines("waiting_review")[2]:find("#12", 1, true))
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
			require("prs.config").setup({ dashboard = { stack_below = 40 } })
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
				and vim.b[vim.api.nvim_win_get_buf(win)].prs_dashboard_section ~= nil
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
					assert.equals(state().host_buf, vim.api.nvim_win_get_buf(view.host_win))
					for _, win in pairs(view.wins) do
						assert.equals(view.host_win, vim.api.nvim_win_get_config(win).win)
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
					assert.is_nil(vim.b[vim.api.nvim_win_get_buf(win)].prs_dashboard_section)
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
					assert.is_nil(vim.b[vim.api.nvim_win_get_buf(normal)].prs_dashboard_section)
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

			it("opens the PR beside the dashboard, in the split that is reused", function()
				local opened = {}
				local restore = helpers.stub(require("prs.view"), {
					open = function(_, _, opts)
						table.insert(opened, opts)
					end,
					session = function()
						return nil
					end,
				})
				dashboard.run("view")
				restore()
				assert.equals(host, opened[1].win)
				assert.is_true(opened[1].split)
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

			it("cannot enter insert mode in a section", function()
				vim.api.nvim_set_current_win(state().wins.waiting_review)
				press("i")
				vim.wait(20)
				assert.equals("n", vim.api.nvim_get_mode().mode)
				assert.is_false(vim.bo[state().bufs.waiting_review].modifiable)
				press("ccx<Esc>")
				assert.same({ "#11 PR 11" }, { section_lines("waiting_review")[1]:match("#11 PR 11") })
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

	describe("format_row", function()
		local style = require("prs.style")
		local now = os.time({ year = 2026, month = 12, day = 3, hour = 12 })

		it("fills the width exactly, with the right part last", function()
			local row = dashboard.format_row(inbox_pr({ ci = "success", open_threads = 3 }), 60, now)
			assert.equals(60, vim.fn.strdisplaywidth(row.text))
			assert.is_truthy(row.text:find("#1 Fix login", 1, true))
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
