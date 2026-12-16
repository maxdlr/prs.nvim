local helpers = require("tests.helpers")
local actions = require("prs.actions")
local gh = require("prs.gh")
local pr_api = require("prs.pr")
local view = require("prs.view")

describe("approve_state", function()
	---@param overrides table?
	local function state(overrides)
		return pr_api.approve_state(vim.tbl_extend("force", {
			viewer = "me",
			author = "alice",
			state = "OPEN",
			is_draft = false,
			head_oid = "new",
			review = nil,
		}, overrides or {}))
	end

	it("is offered on an open PR of someone else", function()
		assert.equals("ok", state())
	end)

	it("is hidden on my own PR, a draft, a closed or merged PR, or an unknown viewer", function()
		assert.equals("hidden", state({ author = "ME" }))
		assert.equals("hidden", state({ is_draft = true }))
		assert.equals("hidden", state({ state = "CLOSED" }))
		assert.equals("hidden", state({ state = "MERGED" }))
		assert.equals("hidden", state({ viewer = "" }))
	end)

	it("is disabled once approved with no newer commit", function()
		assert.equals("disabled", state({ review = { state = "APPROVED", oid = "new" } }))
	end)

	it("falls back on the review state alone when it has no commit", function()
		assert.equals("disabled", state({ review = { state = "APPROVED" } }))
	end)

	it("is offered again after a newer commit", function()
		assert.equals("ok", state({ review = { state = "APPROVED", oid = "old" } }))
	end)

	it("is offered after changes requested or a dismissed approval", function()
		assert.equals("ok", state({ review = { state = "CHANGES_REQUESTED", oid = "new" } }))
		assert.equals("ok", state({ review = { state = "DISMISSED", oid = "new" } }))
	end)
end)

describe("the PR's own review", function()
	local function raw(reviews)
		return { id = "PR_1", number = 7, state = "OPEN", reviews = { nodes = reviews } }
	end

	it("is the viewer's latest verdict, with its commit; comments don't count", function()
		local pr = pr_api.normalize(
			raw({
				{ viewerDidAuthor = true, state = "CHANGES_REQUESTED", submittedAt = "2026-12-01", commit = { oid = "a" } },
				{ viewerDidAuthor = true, state = "APPROVED", submittedAt = "2026-12-02", commit = { oid = "b" } },
				{ viewerDidAuthor = true, state = "COMMENTED", submittedAt = "2026-12-03", commit = { oid = "c" } },
				{ viewerDidAuthor = false, state = "CHANGES_REQUESTED", submittedAt = "2026-12-04" },
			}),
			"o/r",
			"me"
		)
		assert.equals("me", pr.viewer)
		assert.same({ state = "APPROVED", oid = "b" }, pr.my_review)
	end)

	it("is nil without a verdict of the viewer", function()
		assert.is_nil(pr_api.normalize(raw({}), "o/r", "me").my_review)
	end)

	it("reads the viewer from the fetch", function()
		local restore = helpers.stub(gh, {
			graphql = function(_, _, cb)
				cb({ viewer = { login = "me" }, repository = { pullRequest = raw({}) } }, nil)
			end,
		})
		local fetched
		pr_api.fetch("o/r", 7, function(pr)
			fetched = pr
		end)
		restore()
		assert.equals("me", fetched.viewer)
	end)
end)

describe("approve", function()
	local calls, restore

	---@param answers table[]? one answer { data, err } per call
	local function stub_graphql(answers)
		calls = {}
		restore = helpers.stub(gh, {
			graphql = function(query, variables, cb)
				table.insert(calls, { query = query, variables = variables })
				local answer = table.remove(answers, 1) or {}
				cb(answer[1], answer[2])
			end,
		})
	end

	after_each(function()
		restore()
	end)

	it("sends addPullRequestReview with the APPROVE event and no body", function()
		stub_graphql({ { { addPullRequestReview = { pullRequestReview = { id = "R", state = "APPROVED" } } } } })
		local result
		pr_api.approve("o/r", 7, "PR_1", function(ok, err)
			result = { ok, err }
		end)
		assert.equals(1, #calls)
		assert.matches("addPullRequestReview%(input: { pullRequestId: %$id, event: APPROVE }%)", calls[1].query)
		assert.is_nil(calls[1].query:find("body", 1, true))
		assert.same({ id = "PR_1" }, calls[1].variables)
		assert.same({ true }, result)
	end)

	it("fetches the node id first when the model has none", function()
		stub_graphql({
			{ { repository = { pullRequest = { id = "PR_9" } } } },
			{ { addPullRequestReview = { pullRequestReview = { id = "R" } } } },
		})
		local ok
		pr_api.approve("o/r", 7, nil, function(done)
			ok = done
		end)
		assert.same({ owner = "o", name = "r", number = 7 }, calls[1].variables)
		assert.same({ id = "PR_9" }, calls[2].variables)
		assert.is_true(ok)
	end)

	it("reports GitHub's message and sends nothing more when the id fetch fails", function()
		stub_graphql({ { nil, { category = "GraphQL Error", message = "nope" } } })
		local result
		pr_api.approve("o/r", 7, nil, function(ok, err)
			result = { ok, err }
		end)
		assert.equals(1, #calls)
		assert.is_false(result[1])
		assert.equals("nope", result[2].message)
	end)

	it("reports GitHub's message when the mutation fails", function()
		stub_graphql({ { nil, { category = "GraphQL Error", message = "Can not approve your own pull request" } } })
		local result
		pr_api.approve("o/r", 7, "PR_1", function(ok, err)
			result = { ok, err }
		end)
		assert.is_false(result[1])
		assert.equals("Can not approve your own pull request", result[2].message)
	end)
end)

describe("the Approve action of the PR buffer", function()
	local restores, session, server, sent, notified, refreshed, answer

	local function labels()
		return vim.tbl_map(function(item)
			return item.label
		end, actions.items(session))
	end

	local function approve_item()
		return vim.iter(actions.items(session)):find(function(item)
			return item.label == "Approve"
		end)
	end

	---@param overrides table?
	local function open(overrides)
		server = vim.tbl_extend("force", helpers.pr({ author = "alice", viewer = "me" }), overrides or {})
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
	end

	before_each(function()
		helpers.setup()
		sent, refreshed = {}, 0
		answer = { data = { addPullRequestReview = { pullRequestReview = { id = "R" } } } }
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		restores = {
			restore_notify,
			helpers.stub(pr_api, {
				fetch = function(_, _, cb)
					cb(vim.deepcopy(server), nil)
				end,
			}),
			helpers.stub(gh, {
				graphql = function(query, variables, cb)
					table.insert(sent, { query = query, variables = variables })
					cb(answer.data, answer.err)
				end,
			}),
		}
	end)

	after_each(function()
		helpers.close_pickers()
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	describe("in the menu", function()
		it("is shown on an open PR of someone else", function()
			open()
			local item = assert(approve_item())
			assert.is_nil(item.disabled)
			assert.equals("success", item.color)
			assert.is_truthy(item.icon)
		end)

		it("is hidden on my PR, a draft and a closed PR", function()
			open({ author = "me" })
			assert.is_nil(approve_item())
			open({ is_draft = true })
			assert.is_nil(approve_item())
			open({ state = "CLOSED" })
			assert.is_nil(approve_item())
		end)

		it("is disabled with its reason once approved on the current commit", function()
			open({ my_review = { state = "APPROVED", oid = "abc123def456" } })
			assert.equals("already approved", assert(approve_item()).disabled)
		end)

		it("is shown again when a commit came after the approval", function()
			open({ my_review = { state = "APPROVED", oid = "older" } })
			assert.is_nil(assert(approve_item()).disabled)
		end)

		it("sits in the pr group, before Checkout branch", function()
			open()
			local all = labels()
			local at = vim.fn.index(all, "Approve")
			assert.is_true(at >= 0)
			assert.is_true(at < vim.fn.index(all, "Checkout branch"))
		end)
	end)

	describe("confirming", function()
		local function menu_picker()
			actions.open(session)
			return assert(helpers.picker())
		end

		local function pick(picker, label)
			assert(helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, label))
		end

		---@return snacks.Picker confirm dialog
		local function open_confirm()
			local menu = menu_picker()
			pick(menu, "Approve")
			helpers.picker_action(menu, "confirm")
			return assert(helpers.picker())
		end

		it("asks 'Approve <title>?' with the cursor on Cancel, and sends nothing when cancelled", function()
			open()
			local confirm = open_confirm()
			local focused = confirm:current()
			assert.equals("Cancel", focused.entry.label)
			assert.matches("Approve Fix login%?", confirm.title or confirm.opts.title or "")
			confirm:close()
			vim.wait(50)
			assert.equals(0, #sent)
		end)

		it("gives the window, the cursor and the mode back after a cancel", function()
			open()
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			local confirm = open_confirm()
			confirm:close()
			vim.wait(100)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("sends the mutation, tells, refreshes, and gives the focus back after a confirm", function()
			open()
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			local restore_refresh = helpers.stub(view, {
				refresh = function()
					refreshed = refreshed + 1
				end,
			})
			table.insert(restores, restore_refresh)
			local confirm = open_confirm()
			pick(confirm, "Approve")
			helpers.picker_action(confirm, "confirm")
			vim.wait(100)
			assert.equals(1, #sent)
			assert.matches("event: APPROVE", sent[1].query)
			assert.same({ id = "PR_1" }, sent[1].variables)
			assert.equals(1, refreshed)
			local titles = vim.tbl_map(function(n)
				return n.message
			end, notified)
			assert.same({ "approving #7…", "Approved" }, titles)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("notifies GitHub's message once and refreshes nothing on error", function()
			open()
			answer = { err = { category = "GraphQL Error", message = "Review required" } }
			local restore_refresh = helpers.stub(view, {
				refresh = function()
					refreshed = refreshed + 1
				end,
			})
			table.insert(restores, restore_refresh)
			local confirm = open_confirm()
			pick(confirm, "Approve")
			helpers.picker_action(confirm, "confirm")
			vim.wait(100)
			assert.equals(0, refreshed)
			local errors = vim.tbl_filter(function(n)
				return n.level == vim.log.levels.ERROR
			end, notified)
			assert.equals(1, #errors)
			assert.equals("Review required", errors[1].message)
		end)
	end)

	describe("<Plug>(prs-approve)", function()
		it("is mapped, and says so when the PR can't be approved", function()
			vim.g.loaded_prs = nil
			vim.cmd("runtime plugin/prs.lua")
			open({ author = "me" })
			assert.is_truthy(vim.fn.maparg("<Plug>(prs-approve)", "n") ~= "")
			actions.approve_current()
			assert.equals("not a PR you can approve", notified[#notified].message)
			assert.equals(0, #sent)
		end)
	end)
end)
