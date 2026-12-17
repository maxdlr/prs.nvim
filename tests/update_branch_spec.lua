local helpers = require("tests.helpers")
local actions = require("prs.actions")
local gh = require("prs.gh")
local pr_api = require("prs.pr")
local view = require("prs.view")

describe("can_update_branch", function()
	---@param overrides table?
	local function offered(overrides)
		return pr_api.can_update_branch(vim.tbl_extend("force", {
			state = "OPEN",
			mergeable = "MERGEABLE",
			can_update_branch = true,
		}, overrides or {}))
	end

	it("is offered on an open, mergeable PR that is behind", function()
		assert.is_true(offered())
	end)

	it("is hidden on conflicts, on an unknown mergeability, and when not behind", function()
		assert.is_false(offered({ mergeable = "CONFLICTING" }))
		assert.is_false(offered({ mergeable = "UNKNOWN" }))
		assert.is_false(offered({ can_update_branch = false }))
		assert.is_false(pr_api.can_update_branch({ state = "OPEN", mergeable = "MERGEABLE" }))
	end)

	it("is hidden on a closed or merged PR", function()
		assert.is_false(offered({ state = "CLOSED" }))
		assert.is_false(offered({ state = "MERGED" }))
	end)
end)

describe("the update fields", function()
	it("are read from the PR node", function()
		local pr = pr_api.normalize({ id = "P", number = 1, state = "OPEN", viewerCanUpdateBranch = true }, "o/r", "me")
		assert.is_true(pr.can_update_branch)
		assert.is_false(pr_api.normalize({ id = "P", number = 1, state = "OPEN" }, "o/r", "me").can_update_branch)
	end)
end)

describe("update_branch", function()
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

	it("sends updatePullRequestBranch with MERGE, the id and the expected head as variables", function()
		stub_graphql({ { { updatePullRequestBranch = { pullRequest = { id = "PR_1" } } } } })
		local result
		pr_api.update_branch("o/r", 7, "PR_1", "abc123", function(ok, err)
			result = { ok, err }
		end)
		assert.equals(1, #calls)
		assert.matches("updatePullRequestBranch%(input: {", calls[1].query)
		assert.matches("pullRequestId: %$id", calls[1].query)
		assert.matches("expectedHeadOid: %$oid", calls[1].query)
		assert.matches("updateMethod: MERGE", calls[1].query)
		assert.same({ id = "PR_1", oid = "abc123" }, calls[1].variables)
		assert.same({ true }, result)
	end)

	it("fetches the node id first when it has none", function()
		stub_graphql({
			{ { repository = { pullRequest = { id = "PR_9" } } } },
			{ { updatePullRequestBranch = { pullRequest = { id = "PR_9" } } } },
		})
		local ok
		pr_api.update_branch("o/r", 7, nil, "abc123", function(done)
			ok = done
		end)
		assert.same({ owner = "o", name = "r", number = 7 }, calls[1].variables)
		assert.same({ id = "PR_9", oid = "abc123" }, calls[2].variables)
		assert.is_true(ok)
	end)

	it("reports GitHub's message when the id fetch fails, and sends nothing more", function()
		stub_graphql({ { nil, { category = "GraphQL Error", message = "nope" } } })
		local result
		pr_api.update_branch("o/r", 7, nil, "abc123", function(ok, err)
			result = { ok, err }
		end)
		assert.equals(1, #calls)
		assert.is_false(result[1])
		assert.equals("nope", result[2].message)
	end)

	it("reports GitHub's message when the head moved or a conflict came up", function()
		stub_graphql({ { nil, { category = "GraphQL Error", message = "Head branch was modified. Review and try the merge again." } } })
		local result
		pr_api.update_branch("o/r", 7, "PR_1", "abc123", function(ok, err)
			result = { ok, err }
		end)
		assert.is_false(result[1])
		assert.equals("Head branch was modified. Review and try the merge again.", result[2].message)
	end)
end)

describe("the Update branch action of the PR buffer", function()
	local restores, session, server, sent, notified, refreshed, answer

	local function labels()
		return vim.tbl_map(function(item)
			return item.label
		end, actions.items(session))
	end

	---@param overrides table?
	local function open(overrides)
		server = vim.tbl_extend("force", helpers.pr({ author = "alice", viewer = "me", can_update_branch = true }), overrides or {})
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
	end

	before_each(function()
		helpers.setup()
		sent, refreshed = {}, 0
		answer = { data = { updatePullRequestBranch = { pullRequest = { id = "PR_1" } } } }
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
		it("is shown when mergeable and behind, a draft included, before Checkout branch", function()
			open()
			local all = labels()
			local at = vim.fn.index(all, "Update branch")
			assert.is_true(at >= 0)
			assert.is_true(at < vim.fn.index(all, "Checkout branch"))
			open({ is_draft = true })
			assert.is_true(vim.fn.index(labels(), "Update branch") >= 0)
		end)

		it("is hidden on conflicts, an unknown mergeability, an up to date head and a closed or merged PR", function()
			for _, overrides in ipairs({
				{ mergeable = "CONFLICTING" },
				{ mergeable = "UNKNOWN" },
				{ can_update_branch = false },
				{ state = "CLOSED" },
				{ state = "MERGED" },
			}) do
				open(overrides)
				assert.equals(-1, vim.fn.index(labels(), "Update branch"), vim.inspect(overrides))
			end
		end)
	end)

	describe("picking it", function()
		local function menu_picker()
			actions.open(session)
			return assert(helpers.picker())
		end

		local function pick(picker)
			assert(helpers.pick_item(picker, function(item)
				return item.entry and item.entry.label
			end, "Update branch"))
		end

		local function stub_refresh()
			table.insert(
				restores,
				helpers.stub(view, {
					refresh = function()
						refreshed = refreshed + 1
					end,
				})
			)
		end

		it("sends nothing and gives the window, the cursor and the mode back on Esc", function()
			open()
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			menu_picker():close()
			vim.wait(100)
			assert.equals(0, #sent)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("sends the mutation at once, tells, refreshes, and gives the focus back", function()
			open()
			stub_refresh()
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			local menu = menu_picker()
			pick(menu)
			helpers.picker_action(menu, "confirm")
			vim.wait(100)
			assert.equals(1, #sent)
			assert.matches("updateMethod: MERGE", sent[1].query)
			assert.same({ id = "PR_1", oid = "abc123def456" }, sent[1].variables)
			assert.equals(1, refreshed)
			local messages = vim.tbl_map(function(n)
				return n.message
			end, notified)
			assert.same({ "updating #7…", "Branch updated" }, messages)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)

		it("notifies GitHub's message once and refreshes nothing on error", function()
			open()
			stub_refresh()
			answer = { err = { category = "GraphQL Error", message = "Merge conflict" } }
			local menu = menu_picker()
			pick(menu)
			helpers.picker_action(menu, "confirm")
			vim.wait(100)
			assert.equals(0, refreshed)
			local errors = vim.tbl_filter(function(n)
				return n.level == vim.log.levels.ERROR
			end, notified)
			assert.equals(1, #errors)
			assert.equals("Merge conflict", errors[1].message)
		end)
	end)

	describe("<Plug>(prs-update-branch)", function()
		it("is mapped, and says so when there is nothing to update", function()
			vim.g.loaded_prs = nil
			vim.cmd("runtime plugin/prs.lua")
			open({ mergeable = "CONFLICTING" })
			assert.is_truthy(vim.fn.maparg("<Plug>(prs-update-branch)", "n") ~= "")
			actions.update_branch_current()
			assert.equals("nothing to update, or conflicts with the base", notified[#notified].message)
			assert.equals(0, #sent)
		end)

		it("updates the PR of the buffer", function()
			open()
			actions.update_branch_current()
			vim.wait(100)
			assert.equals(1, #sent)
			assert.same({ id = "PR_1", oid = "abc123def456" }, sent[1].variables)
		end)
	end)
end)
