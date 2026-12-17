local gh = require("prs.gh")
local helpers = require("tests.helpers")
local linked = require("prs.linked")
local links = require("prs.links")

---@param number integer
---@param fields table?
---@return PrsLink
local function link(number, fields)
	return vim.tbl_extend("force", {
		repo = "acme/api",
		number = number,
		key = links.key("acme/api", number),
		certain = false,
		notes = {},
	}, fields or {})
end

---@param desc string|table|nil a description, or its chunks
---@return string?
local function desc_text(desc)
	if type(desc) ~= "table" then
		return desc
	end
	return table.concat(vim.tbl_map(function(chunk)
		return chunk[1]
	end, desc))
end

describe("linked", function()
	local restores, sent, answers, notified, picked

	---Answers the next request with what GitHub says of `a1`, `a2`...: `pr` (title), `issue` or nil.
	---@param nodes table<integer, string|table|false> a table is a PullRequest node, with its fields
	local function answer(nodes)
		local data = {}
		for i, node in pairs(nodes) do
			if node == "issue" then
				data["a" .. i] = { issueOrPullRequest = { __typename = "Issue" } }
			elseif type(node) == "table" then
				data["a" .. i] = { issueOrPullRequest = vim.tbl_extend("force", { __typename = "PullRequest" }, node) }
			elseif node then
				data["a" .. i] = { issueOrPullRequest = { __typename = "PullRequest", title = node } }
			end
		end
		table.insert(answers, { data = data })
	end

	local function labels(picker)
		return vim.tbl_map(function(item)
			return item.entry and item.entry.label
		end, picker:items())
	end

	local function open_pickers()
		return _G.Snacks and #Snacks.picker.get() or 0
	end

	local choice = {
		repo = "acme/api",
		on_pick = function(chosen)
			table.insert(picked, chosen)
		end,
	}

	before_each(function()
		helpers.setup()
		linked._reset()
		links._reset()
		require("prs.queue").extras:clear()
		require("prs.ratelimit")._reset()
		sent, answers, picked = {}, {}, {}
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		restores = {
			restore_notify,
			helpers.stub(gh, {
				graphql = function(query, variables, cb, opts)
					table.insert(sent, { query = query, variables = variables, opts = opts })
					local reply = table.remove(answers, 1) or { err = { category = "GraphQL Error", message = "unexpected" } }
					if reply.hold then
						reply.hold(function()
							cb(reply.data, reply.err)
						end)
						return
					end
					cb(reply.data, reply.err)
				end,
			}),
		}
	end)

	after_each(function()
		helpers.close_pickers()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	describe("query", function()
		it("sends the owner, the name and the number as variables, never in the text", function()
			local query, variables = linked.query({
				link(5),
				link(6, { repo = "acme/web" }),
			})
			assert.matches("^query%(%$o1: String!, %$r1: String!, %$n1: Int!, %$o2: String!, %$r2: String!, %$n2: Int!%)", query)
			assert.matches("a2: repository%(owner: %$o2, name: %$r2%) { issueOrPullRequest%(number: %$n2%)", query)
			assert.is_nil(query:find("acme", 1, true))
			assert.same({ o1 = "acme", r1 = "api", n1 = 5, o2 = "acme", r2 = "web", n2 = 6 }, variables)
		end)
	end)

	describe("resolve", function()
		it("asks once for all the candidates, titles the PRs and leaves out the issues", function()
			answer({ "Add login", "issue", false })
			local result
			linked.resolve({ link(1), link(2), link(3), link(4, { title = "known", certain = true }) }, function(list)
				result = list
			end)
			assert.equals(1, #sent)
			assert.is_true(sent[1].opts.partial)
			assert.same({ 1, 4 }, vim.tbl_map(function(l)
				return l.number
			end, result))
			assert.equals("Add login", result[1].title)
			assert.is_true(result[1].certain)
			assert.equals("known", result[2].title)
		end)

		it("does not ask for a title it has, nor twice for the same number", function()
			answer({ "Add login" })
			linked.resolve({ link(1), link(9, { title = "known" }) }, function() end)
			local again
			linked.resolve({ link(1), link(9, { title = "known" }) }, function(list)
				again = list
			end)
			assert.equals(1, #sent)
			assert.equals("Add login", again[1].title)
		end)

		it("remembers that a number is an issue", function()
			answer({ "issue" })
			linked.resolve({ link(1) }, function() end)
			local again
			linked.resolve({ link(1), link(2, { title = "x" }) }, function(list)
				again = list
			end)
			assert.equals(1, #sent)
			assert.same({ 2 }, vim.tbl_map(function(l)
				return l.number
			end, again))
		end)

		it("asks for no more than a batch", function()
			local many = {}
			for i = 1, linked.BATCH + 5 do
				table.insert(many, link(i))
			end
			answer({})
			linked.resolve(many, function() end)
			assert.equals(linked.BATCH, #vim.tbl_keys(sent[1].variables) / 3)
		end)

		it("calls back with the links as they were, and the error, when the request fails", function()
			table.insert(answers, { err = { category = "GraphQL Error", message = "boom" } })
			local list, err = nil, nil
			linked.resolve({ link(1), link(2) }, function(l, e)
				list, err = l, e
			end)
			assert.equals("boom", err.message)
			assert.equals(2, #list)
		end)

		it("sends nothing while rate limited", function()
			local ratelimit = require("prs.ratelimit")
			local restore = helpers.stub(ratelimit, {
				paused = function()
					return true
				end,
				skipped = function()
					return { category = "Rate limit", message = "later", skipped = true }
				end,
			})
			table.insert(restores, restore)
			local err
			linked.resolve({ link(1) }, function(_, e)
				err = e
			end)
			helpers.wait_for(function()
				return err ~= nil
			end)
			assert.equals(0, #sent)
			assert.is_true(err.skipped)
		end)
	end)

	describe("choose", function()
		it("opens a PR URL at once, without a request", function()
			linked.choose({ link(1, { certain = true }) }, choice)
			assert.equals(0, #sent)
			assert.same({ 1 }, vim.tbl_map(function(l)
				return l.number
			end, picked))
		end)

		it("asks first about a lone #12, and opens it when it is a PR", function()
			answer({ "Add login" })
			linked.choose({ link(12) }, choice)
			assert.equals(1, #sent)
			assert.same({ 12 }, vim.tbl_map(function(l)
				return l.number
			end, picked))
		end)

		it("says so, and opens nothing, when the only #12 is an issue", function()
			answer({ "issue" })
			linked.choose({ link(12) }, choice)
			assert.equals(0, #picked)
			assert.equals("no PR is linked with this one", notified[#notified].message)
		end)

		it("says so when there is nothing", function()
			linked.choose({}, choice)
			assert.equals("no PR is linked with this one", notified[#notified].message)
		end)

		it("keeps a lone link as it was when the request fails, and tells", function()
			table.insert(answers, { err = { category = "GraphQL Error", message = "boom" } })
			linked.choose({ link(12) }, choice)
			assert.equals("boom", notified[1].message)
			assert.same({ 12 }, vim.tbl_map(function(l)
				return l.number
			end, picked))
		end)

		it("sends no second request for links the dashboard titled", function()
			linked.choose({ link(1, { title = "A", certain = true }), link(2, { title = "B", certain = true }) }, choice)
			assert.equals(0, #sent)
			assert.is_truthy(helpers.picker())
		end)

		it("lists several in a menu, with titles and notes, and drops the issues", function()
			answer({ "issue", "Second" })
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two" })
			linked.choose({
				link(1),
				link(2, { notes = { "links here" } }),
				link(3, { title = "Third", certain = true, notes = { "stack parent", "links here" } }),
				link(4, { repo = "acme/web", title = "Other repo", certain = true }),
			}, choice)
			local picker = assert(helpers.picker())
			local shown = labels(picker)
			assert.is_true(vim.tbl_contains(shown, "acme/api#2  Second"))
			assert.is_true(vim.tbl_contains(shown, "acme/api#3  Third"))
			assert.is_true(vim.tbl_contains(shown, "acme/web#4  Other repo"))
			assert.is_false(vim.tbl_contains(shown, "#1"))
			local descs = {}
			for _, item in ipairs(picker:items()) do
				descs[item.entry.label] = desc_text(item.entry.desc)
			end
			assert.is_nil(descs["acme/api#2  Second"])
			assert.equals("parent", descs["acme/api#3  Third"])
		end)

		it("opens the chosen one, and gives the window, the cursor and the mode back", function()
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 1 })
			linked.choose({ link(1, { title = "A", certain = true }), link(2, { title = "B", certain = true }) }, choice)
			local picker = assert(helpers.picker())
			assert(helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, "acme/api#2  B"))
			helpers.picker_action(picker, "confirm")
			vim.wait(100)
			assert.same({ 2 }, vim.tbl_map(function(l)
				return l.number
			end, picked))
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 1 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("gives the window, the cursor and the mode back after a cancel", function()
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 3, 2 })
			linked.choose({ link(1, { title = "A", certain = true }), link(2, { title = "B", certain = true }) }, choice)
			local picker = assert(helpers.picker())
			picker:close()
			vim.wait(100)
			assert.same({}, picked)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 3, 2 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("shows nothing when the cursor left the window while GitHub was asked", function()
			local release
			table.insert(answers, {
				data = { a1 = { issueOrPullRequest = { __typename = "PullRequest", title = "A" } }, a2 = { issueOrPullRequest = { __typename = "PullRequest", title = "B" } } },
				hold = function(go)
					release = go
				end,
			})
			local origin = vim.api.nvim_get_current_win()
			linked.choose({ link(1), link(2) }, choice)
			vim.cmd("vsplit")
			local other = vim.api.nvim_get_current_win()
			release()
			vim.wait(50)
			assert.equals(0, open_pickers())
			assert.equals(other, vim.api.nvim_get_current_win())
			vim.api.nvim_win_close(other, true)
			assert.equals(origin, vim.api.nvim_get_current_win())
			assert.same({}, picked)
		end)

		it("does not block: the menu comes after the answer", function()
			local release
			table.insert(answers, {
				data = { a1 = { issueOrPullRequest = { __typename = "PullRequest", title = "A" } }, a2 = { issueOrPullRequest = { __typename = "PullRequest", title = "B" } } },
				hold = function(go)
					release = go
				end,
			})
			linked.choose({ link(1), link(2) }, choice)
			assert.equals(0, open_pickers())
			release()
			assert.is_truthy(helpers.picker())
		end)
	end)

	describe("status", function()
		local dashboard = require("prs.dashboard")

		---@param number integer
		---@param fields table? of the dashboard's PR
		---@return PrsLink
		local function on_dashboard(number, fields)
			local pr = vim.tbl_extend("force", { repo = "acme/api", number = number, title = "T" .. number, is_draft = false, reviews = {} }, fields or {})
			return link(number, { title = pr.title, certain = true, pr = pr, notes = { "links here" } })
		end

		---@return table<string, HonchoItem> by label
		local function entries()
			local by_label = {}
			for _, item in ipairs(assert(helpers.picker()):items()) do
				if item.entry.action ~= false then
					by_label[item.entry.label] = item.entry
				end
			end
			return by_label
		end

		---@return string[] every label in the order shown, the separators too
		local function with_separators()
			return vim.tbl_map(function(item)
				return item.entry.label
			end, assert(helpers.picker()):items())
		end

		---@return string[] the labels of the rows in the order shown
		local function order()
			return vim.tbl_filter(function(label)
				return not label:find("^─")
			end, with_separators())
		end

		---Four remote PRs, one of each state, listed merged first.
		local function four_states()
			answer({
				{ title = "M", state = "MERGED", merged = true },
				{ title = "C", state = "CLOSED" },
				{ title = "D", state = "OPEN", isDraft = true },
				{ title = "O", state = "OPEN", isDraft = false },
			})
			linked.choose({ link(1), link(2), link(3), link(4) }, choice)
		end

		it("asks the state, the draft flag, the review and the CI of the last commit in the same one request", function()
			answer({ { title = "A" }, { title = "B" } })
			linked.choose({ link(1), link(2) }, choice)
			assert.equals(1, #sent)
			for _, field in ipairs({ "state", "isDraft", "merged", "reviewDecision", "commits(last: 1)", "statusCheckRollup" }) do
				assert.is_truthy(sent[1].query:find(field, 1, true), field)
			end
		end)

		it("shows each state with its icon and its own highlight", function()
			four_states()
			local shown = entries()
			for label, state in pairs({ ["acme/api#1  M"] = "merged", ["acme/api#2  C"] = "closed", ["acme/api#3  D"] = "draft", ["acme/api#4  O"] = "open" }) do
				assert.equals(dashboard.icon("state", state), shown[label].icon, label)
				assert.equals(linked.HIGHLIGHTS[state], shown[label].icon_color, label)
				assert.is_nil(shown[label].color, label)
			end
			local icons, groups = {}, {}
			for _, state in ipairs({ "open", "draft", "merged", "closed" }) do
				icons[dashboard.icon("state", state)] = true
				groups[linked.HIGHLIGHTS[state]] = true
			end
			assert.equals(4, vim.tbl_count(icons))
			assert.equals(4, vim.tbl_count(groups))
			assert.same("PrsLinkedMerged", linked.HIGHLIGHTS.merged)
			assert.same("PrsLinkedClosed", linked.HIGHLIGHTS.closed)
			for _, group in pairs(linked.HIGHLIGHTS) do
				assert.is_true(vim.tbl_count(vim.api.nvim_get_hl(0, { name = group })) > 0, group)
			end
		end)

		it("shows CI and review only on open and draft PRs", function()
			local rollup = { commits = { nodes = { { commit = { statusCheckRollup = { state = "FAILURE" } } } } }, reviewDecision = "APPROVED" }
			answer({
				vim.tbl_extend("force", { title = "M", state = "MERGED" }, rollup),
				vim.tbl_extend("force", { title = "C", state = "CLOSED" }, rollup),
				vim.tbl_extend("force", { title = "D", state = "OPEN", isDraft = true }, rollup),
				vim.tbl_extend("force", { title = "O", state = "OPEN" }, rollup),
			})
			linked.choose({ link(1), link(2), link(3), link(4) }, choice)
			local shown = entries()
			local ci, review = dashboard.icon("ci", "failure"), dashboard.icon("review", "approved")
			assert.is_nil(desc_text(shown["acme/api#1  M"].desc))
			assert.is_nil(desc_text(shown["acme/api#2  C"].desc))
			for _, label in ipairs({ "acme/api#3  D", "acme/api#4  O" }) do
				assert.is_truthy(desc_text(shown[label].desc):find(ci, 1, true), label)
				assert.is_truthy(desc_text(shown[label].desc):find(review, 1, true), label)
			end
		end)

		it("keeps parent and child after the cues, and no note for links here", function()
			answer({ { title = "O", state = "OPEN", reviewDecision = "CHANGES_REQUESTED" }, { title = "P", state = "OPEN" } })
			linked.choose({ link(1, { notes = { "stack parent" } }), link(2, { notes = { "stack child", "links here" } }) }, choice)
			local shown = entries()
			assert.equals(dashboard.icon("review", "changes") .. "  parent", desc_text(shown["acme/api#1  O"].desc))
			assert.equals("   child", desc_text(shown["acme/api#2  P"].desc))
		end)

		it("groups the rows in Stack, Mentioned here and Links here, each once, empty ones hidden", function()
			answer({ { title = "A", state = "OPEN" }, { title = "B", state = "OPEN" }, { title = "C", state = "OPEN" }, { title = "D", state = "OPEN" } })
			linked.choose({
				link(1, { notes = { "links here" } }),
				link(2, { mentioned = true, notes = { "links here" } }),
				link(3, { notes = { "stack child", "links here" }, mentioned = true }),
				link(4),
			}, choice)
			local sep = require("honcho").separator
			assert.same({
				sep("Stack").label,
				"acme/api#3  C",
				sep("Mentioned here").label,
				"acme/api#2  B",
				"acme/api#4  D",
				sep("Links here").label,
				"acme/api#1  A",
			}, with_separators())
		end)

		it("hides a section with no row, and sorts by status inside each", function()
			answer({ { title = "M", state = "MERGED" }, { title = "O", state = "OPEN" } })
			linked.choose({ link(1, { notes = { "links here" } }), link(2, { notes = { "links here" } }) }, choice)
			assert.same({
				require("honcho").separator("Links here").label,
				"acme/api#2  O",
				"acme/api#1  M",
			}, with_separators())
		end)

		it("shows the full owner/repo#n on every row, the repo of the PR included", function()
			four_states()
			for _, label in ipairs(order()) do
				assert.is_truthy(label:match("^acme/api#%d+  "), label)
			end
		end)

		it("puts open first, then draft, then merged and closed, each group in its own order", function()
			four_states()
			assert.same({ "acme/api#4  O", "acme/api#3  D", "acme/api#1  M", "acme/api#2  C" }, order())
		end)

		it("keeps the order found with linked.sort = none, and validates the option", function()
			helpers.setup({ linked = { sort = "none" } })
			four_states()
			assert.same({ "acme/api#1  M", "acme/api#2  C", "acme/api#3  D", "acme/api#4  O" }, order())
			helpers.close_pickers()
			local seen, restore_seen = helpers.capture_notifications()
			table.insert(restores, restore_seen)
			helpers.setup({ linked = { sort = "nope" } })
			assert.equals("status", require("prs.config").options.linked.sort)
			assert.is_truthy(seen[#seen].message:find("linked.sort", 1, true))
			helpers.setup({ linked = { sort = 3 } })
			assert.equals("status", require("prs.config").options.linked.sort)
			helpers.setup({})
			assert.equals("status", require("prs.config").options.linked.sort)
		end)

		it("reads state, CI and review off the dashboard's PR, with no request", function()
			linked.choose({
				on_dashboard(1, { ci = "success", review_decision = "APPROVED" }),
				on_dashboard(2, { is_draft = true, ci = "pending", review_decision = "REVIEW_REQUIRED" }),
			}, choice)
			assert.equals(0, #sent)
			local shown = entries()
			assert.equals(dashboard.icon("state", "open"), shown["acme/api#1  T1"].icon)
			assert.equals(dashboard.icon("state", "draft"), shown["acme/api#2  T2"].icon)
			assert.is_truthy(desc_text(shown["acme/api#1  T1"].desc):find(dashboard.icon("ci", "success"), 1, true))
			assert.is_truthy(desc_text(shown["acme/api#1  T1"].desc):find(dashboard.icon("review", "approved"), 1, true))
			assert.is_truthy(desc_text(shown["acme/api#2  T2"].desc):find(dashboard.icon("ci", "pending"), 1, true))
			assert.is_truthy(desc_text(shown["acme/api#2  T2"].desc):find(dashboard.icon("review", "required"), 1, true))
		end)

		it("lines the notes up in one column, whatever cues a row has", function()
			answer({
				{ title = "A very long title that goes on and on", state = "OPEN", reviewDecision = "APPROVED" },
				{ title = "B", state = "OPEN", commits = { nodes = { { commit = { statusCheckRollup = { state = "SUCCESS" } } } } } },
				{ title = "M", state = "MERGED" },
			})
			linked.choose({ link(1, { notes = { "stack parent" } }), link(2, { notes = { "stack parent" } }), link(3, { notes = { "stack parent" } }) }, choice)
			local columns = {}
			for _, entry in pairs(entries()) do
				table.insert(columns, vim.fn.strdisplaywidth(desc_text(entry.desc):sub(1, desc_text(entry.desc):find("parent", 1, true) - 1)))
			end
			assert.equals(3, #columns)
			assert.equals(columns[1], columns[2])
			assert.equals(columns[2], columns[3])
		end)

		it("uses the ASCII icons with dashboard.ascii", function()
			helpers.setup({ dashboard = { ascii = true } })
			answer({
				{ title = "O", state = "OPEN", reviewDecision = "APPROVED", commits = { nodes = { { commit = { statusCheckRollup = { state = "SUCCESS" } } } } } },
				{ title = "M", state = "MERGED" },
				{ title = "X", state = "CLOSED" },
			})
			linked.choose({ link(1), link(2), link(3) }, choice)
			local shown = entries()
			assert.equals("o", shown["acme/api#1  O"].icon)
			assert.equals("M", shown["acme/api#2  M"].icon)
			assert.equals("x", shown["acme/api#3  X"].icon)
			assert.equals("+ +", desc_text(shown["acme/api#1  O"].desc))
		end)

		it("takes the icons of dashboard.icons.state", function()
			helpers.setup({ dashboard = { icons = { state = { merged = "MG" } } } })
			four_states()
			assert.equals("MG", entries()["acme/api#1  M"].icon)
		end)

		it("remembers the status for the session: no second request", function()
			four_states()
			helpers.close_pickers()
			linked.choose({ link(1), link(2), link(3), link(4) }, choice)
			assert.equals(1, #sent)
			assert.same({ "acme/api#4  O", "acme/api#3  D", "acme/api#1  M", "acme/api#2  C" }, order())
		end)

		it("gives the window, the cursor and the mode back after a confirm and after an Esc", function()
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
			local win = vim.api.nvim_get_current_win()
			for _, how in ipairs({ "confirm", "cancel" }) do
				vim.api.nvim_win_set_cursor(win, { 2, 1 })
				four_states()
				local picker = assert(helpers.picker())
				if how == "confirm" then
					assert(helpers.pick_item(picker, function(item)
						return item.entry and item.entry.label
					end, "acme/api#1  M"))
					helpers.picker_action(picker, "confirm")
				else
					picker:close()
				end
				vim.wait(100)
				assert.equals(win, vim.api.nvim_get_current_win(), how)
				assert.same({ 2, 1 }, vim.api.nvim_win_get_cursor(win), how)
				assert.equals("n", vim.api.nvim_get_mode().mode, how)
				answers = {}
				linked._reset()
			end
		end)
		it("colors the CI, the review and the notes apart, and the state icon alone", function()
			answer({
				{
					title = "O",
					state = "OPEN",
					reviewDecision = "CHANGES_REQUESTED",
					commits = { nodes = { { commit = { statusCheckRollup = { state = "FAILURE" } } } } },
				},
				{ title = "P", state = "OPEN", isDraft = true },
			})
			linked.choose({ link(1, { notes = { "stack parent" } }), link(2) }, choice)
			local shown = entries()
			local first = shown["acme/api#1  O"]
			assert.equals(linked.HIGHLIGHTS.open, first.icon_color)
			assert.is_nil(first.color)
			assert.same({
				{ dashboard.icon("ci", "failure"), "DiagnosticError" },
				{ " " },
				{ dashboard.icon("review", "changes"), dashboard.REVIEW_HL.changes },
				{ "  parent", "Comment" },
			}, first.desc)
			assert.is_nil(shown["acme/api#2  P"].desc)
			assert.equals(linked.HIGHLIGHTS.draft, shown["acme/api#2  P"].icon_color)
		end)

		describe("without honcho's desc_chunks", function()
			local restore_has

			before_each(function()
				restore_has = helpers.stub(require("honcho"), {
					has = function()
						return false
					end,
				})
			end)

			after_each(function()
				restore_has()
			end)

			it("falls back to a text description and a state-colored row", function()
				answer({
					{ title = "M", state = "MERGED" },
					{ title = "O", state = "OPEN", reviewDecision = "APPROVED" },
				})
				linked.choose({ link(1), link(2, { notes = { "stack child" } }) }, choice)
				local shown = entries()
				assert.equals(linked.HIGHLIGHTS.merged, shown["acme/api#1  M"].color)
				assert.is_nil(shown["acme/api#1  M"].icon_color)
				assert.equals(dashboard.icon("review", "approved") .. "  child", shown["acme/api#2  O"].desc)
				assert.equals(linked.HIGHLIGHTS.open, shown["acme/api#2  O"].color)
			end)
		end)
	end)
end)
