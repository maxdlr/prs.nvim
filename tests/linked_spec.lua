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

describe("linked", function()
	local restores, sent, answers, notified, picked

	---Answers the next request with what GitHub says of `a1`, `a2`...: `pr` (title), `issue` or nil.
	---@param nodes table<integer, string|false>
	local function answer(nodes)
		local data = {}
		for i, node in pairs(nodes) do
			if node == "issue" then
				data["a" .. i] = { issueOrPullRequest = { __typename = "Issue" } }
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
			assert.is_true(vim.tbl_contains(shown, "#2  Second"))
			assert.is_true(vim.tbl_contains(shown, "#3  Third"))
			assert.is_true(vim.tbl_contains(shown, "acme/web#4  Other repo"))
			assert.is_false(vim.tbl_contains(shown, "#1"))
			local descs = {}
			for _, item in ipairs(picker:items()) do
				descs[item.entry.label] = item.entry.desc
			end
			assert.equals("links here", descs["#2  Second"])
			assert.equals("stack parent, links here", descs["#3  Third"])
		end)

		it("opens the chosen one, and gives the window, the cursor and the mode back", function()
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 1 })
			linked.choose({ link(1, { title = "A", certain = true }), link(2, { title = "B", certain = true }) }, choice)
			local picker = assert(helpers.picker())
			assert(helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, "#2  B"))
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
end)
