local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local stack = require("prs.stack")
local view = require("prs.view")

---@param number integer
---@param head string
---@param base string
---@param fields table?
---@return table a PR as the fake GitHub holds it
local function node(number, head, base, fields)
	return vim.tbl_extend("force", {
		number = number,
		title = "PR " .. number,
		state = "OPEN",
		isDraft = false,
		merged = false,
		headRefName = head,
		baseRefName = base,
		url = "https://github.com/owner/repo/pull/" .. number,
	}, fields or {})
end

describe("stack section", function()
	local github, calls, restores, opened, notified, held, native_stacks, native_error, native_calls

	---Answers a batched query like GitHub: the PRs whose head (or base) is each asked branch.
	local function answer(query, variables, callback)
		table.insert(calls, { query = query, variables = variables })
		local data = {}
		for side, index in query:gmatch("pullRequests%((%a+)RefName: %$b(%d+)") do
			local branch = variables["b" .. index]
			local nodes = {}
			for _, pr in ipairs(github) do
				if pr[side .. "RefName"] == branch and pr.state ~= "CLOSED" then
					table.insert(nodes, pr)
				end
			end
			data["a" .. index] = { pullRequests = { nodes = nodes } }
		end
		local numbered = {}
		for index in query:gmatch("p(%d+): pullRequest%(number: %$n%d+") do
			for _, pr in ipairs(github) do
				if pr.number == variables["n" .. index] then
					numbered["p" .. index] = pr
				end
			end
		end
		if next(numbered) then
			data.repository = numbered
		end
		local function send()
			if github.error then
				return callback(nil, { category = "GraphQL Error", message = github.error })
			end
			callback(data, nil)
		end
		if held then
			return table.insert(held, send)
		end
		vim.schedule(send)
	end

	---The PR buffer of a PR the fake GitHub holds.
	local function open(number)
		local held
		for _, pr in ipairs(github) do
			if pr.number == number then
				held = pr
			end
		end
		local pr = helpers.pr({
			number = number,
			title = held.title,
			head = held.headRefName,
			base = held.baseRefName,
			state = held.state,
			is_draft = held.isDraft,
			review_decision = held.reviewDecision,
		})
		restores[#restores + 1] = helpers.stub(pr_api, {
			fetch = function(_, _, callback)
				vim.schedule(function()
					callback(vim.deepcopy(pr), nil)
				end)
			end,
		})
		view.open("owner/repo", number, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil and view.session().number == number
		end)
		local session = view.session()
		vim.wait(120)
		return session
	end

	---@return string[]
	local function lines(session)
		return vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
	end

	---@param session PrsSession
	---@return string[] the lines of the section
	local function section(session)
		local all, out, inside = lines(session), {}, false
		for _, line in ipairs(all) do
			if line == "## Stack" or line:find("^## Stack") then
				inside = true
			elseif inside and line == "" then
				break
			end
			if inside then
				table.insert(out, line)
			end
		end
		return out
	end

	---@param session PrsSession
	---@param pattern string
	---@return integer? row 1-based
	local function row_of(session, pattern)
		for row, line in ipairs(lines(session)) do
			if line:find(pattern, 1, true) then
				return row
			end
		end
	end

	---@param session PrsSession
	---@param pattern string
	---@return string[] highlight groups on the line that has the text
	local function groups_of(session, pattern)
		local row = assert(row_of(session, pattern))
		local out = {}
		for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(session.buf, view.NAMESPACE, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
			if mark[4].hl_group then
				table.insert(out, mark[4].hl_group)
			end
		end
		return out
	end

	before_each(function()
		helpers.setup()
		require("prs.linked")._reset()
		github, calls, opened = {}, {}, {}
		restores = {}
		local captured, restore_notify = helpers.capture_notifications()
		notified = captured
		held, native_stacks, native_error, native_calls = nil, {}, nil, 0
		table.insert(restores, restore_notify)
		stack.fetch = answer
		stack.native = function(_, _, callback)
			native_calls = native_calls + 1
			vim.schedule(function()
				callback(not native_error and native_stacks or nil, native_error)
			end)
		end
		require("prs.queue").extras:clear()
		require("prs.ratelimit")._reset()
		table.insert(
			restores,
			helpers.stub(require("prs.linked"), {
				open = function(link)
					table.insert(opened, link)
				end,
			})
		)
		table.insert(
			restores,
			helpers.stub(require("prs.dashboard"), {
				known = function()
					return {}
				end,
			})
		)
	end)

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
		vim.cmd("silent! only")
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "prs" then
				pcall(vim.api.nvim_buf_delete, buf, { force = true })
			end
		end
	end)

	it("has no section when the PR is in no stack", function()
		github = { node(1, "alone", "main") }
		local session = open(1)
		assert.same({}, section(session))
		assert.equals(1, #calls)
	end)

	it("ignores a long-lived head: the PRs based on it are not its stack", function()
		github = { node(2, "child-work", "develop"), node(3, "other-work", "develop") }
		local release = { repo = "owner/repo", number = 1, title = "Release", head = "develop", base = "main" }
		helpers.stub(require("prs.dashboard"), {
			known = function()
				return { release }
			end,
		})
		local session = open(2)
		assert.same({}, section(session))
	end)

	it("lists two PRs of a stack from the bottom, with the glyphs and the place of this one", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		local text = section(session)
		assert.is_truthy(text[1]:find("## Stack  2 PRs", 1, true))
		assert.is_truthy(text[2]:find("#1  PR 1", 1, true))
		assert.is_truthy(text[3]:find("└─", 1, true))
		assert.is_truthy(text[3]:find("#2  PR 2", 1, true))
		assert.is_truthy(text[3]:find("◂ this PR 2/2", 1, true))
		assert.is_nil(text[2]:find("this PR", 1, true))
	end)

	it("sits right under the header, before the description", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		assert.is_true(row_of(session, "## Stack") > row_of(session, "Checks"))
		assert.is_true(row_of(session, "## Stack") < row_of(session, "Review threads"))
	end)

	it("walks four levels, down and up, with the current PR marked n/m", function()
		github = {
			node(1, "l1", "main"),
			node(2, "l2", "l1"),
			node(3, "l3", "l2"),
			node(4, "l4", "l3"),
		}
		local session = open(2)
		local text = section(session)
		assert.is_truthy(text[1]:find("4 PRs", 1, true))
		assert.is_truthy(text[2]:find("#1", 1, true))
		assert.is_truthy(text[3]:find("#2", 1, true))
		assert.is_truthy(text[3]:find("◂ this PR 2/4", 1, true))
		assert.is_truthy(text[4]:find("#3", 1, true))
		assert.is_truthy(text[5]:find("#4", 1, true))
		assert.is_truthy(text[3]:find("├─", 1, true) or text[3]:find("└─", 1, true))
	end)

	it("asks one batched request for each level", function()
		github = { node(1, "l1", "main"), node(2, "l2", "l1"), node(3, "l3", "l2"), node(4, "l4", "l3") }
		open(2)
		assert.equals(3, #calls)
		assert.is_true(#vim.split(calls[1].query, "repository(", { plain = true }) == 3)
	end)

	it("shows a merged parent faint, with its merged icon", function()
		github = { node(1, "base-work", "main", { state = "MERGED", merged = true }), node(2, "child-work", "base-work") }
		local session = open(2)
		local groups = groups_of(session, "#1  PR 1")
		assert.is_true(vim.tbl_contains(groups, "Comment"))
		assert.is_false(vim.tbl_contains(groups, "Title"))
		assert.is_true(vim.tbl_contains(groups_of(session, "#1  PR 1"), "PrsLinkedMerged"))
		assert.is_nil(section(session)[3]:find("blocked by parent", 1, true))
	end)

	it("says blocked by parent while the parent is open, and draws the cues of an open PR", function()
		github = {
			node(1, "base-work", "main", { reviewDecision = "APPROVED" }),
			node(2, "child-work", "base-work"),
		}
		local session = open(2)
		local text = section(session)
		assert.is_truthy(text[3]:find("blocked by parent", 1, true))
		assert.is_true(vim.tbl_contains(groups_of(session, "#1  PR 1"), "PrsLinkedOpen"))
		assert.is_nil(text[2]:find("blocked", 1, true))
	end)

	it("warns when a child is approved before its parent", function()
		github = {
			node(1, "base-work", "main"),
			node(2, "child-work", "base-work", { reviewDecision = "APPROVED" }),
		}
		local session = open(2)
		assert.is_truthy(section(session)[3]:find("approved before its parent", 1, true))
		assert.is_true(vim.tbl_contains(groups_of(session, "approved before its parent"), "PrsDashboardWarn"))
	end)

	it("does not warn when the parent is approved too", function()
		github = {
			node(1, "base-work", "main", { reviewDecision = "APPROVED" }),
			node(2, "child-work", "base-work", { reviewDecision = "APPROVED" }),
		}
		local session = open(2)
		assert.is_nil(section(session)[3]:find("approved before its parent", 1, true))
	end)

	it("shows a loading line while the answer is awaited, and nothing blocks", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local held = {}
		stack.fetch = function(query, variables, callback)
			table.insert(held, function()
				answer(query, variables, callback)
			end)
		end
		local session = open(2)
		assert.is_truthy(table.concat(section(session), "\n"):find("Loading the stack", 1, true))
		helpers.wait_for(function()
			while #held > 0 do
				table.remove(held, 1)()
				vim.wait(20)
			end
			return not table.concat(section(session), "\n"):find("Loading the stack", 1, true)
		end)
		assert.is_truthy(section(session)[2]:find("#1", 1, true))
	end)

	it("folds a stack of more than 6 PRs, and za opens it", function()
		github = { node(1, "l1", "main") }
		for n = 2, 7 do
			table.insert(github, node(n, "l" .. n, "l" .. (n - 1)))
		end
		local session = open(7)
		local win = vim.api.nvim_get_current_win()
		local row = assert(row_of(session, "#1  PR 1"))
		assert.equals(row, vim.api.nvim_win_call(win, function()
			return vim.fn.foldclosed(row)
		end))
		vim.api.nvim_win_set_cursor(win, { row, 0 })
		vim.cmd.normal("za")
		assert.equals(-1, vim.fn.foldclosed(row))
		view.rerender(session)
		assert.equals(-1, vim.fn.foldclosed(row))
	end)

	it("keeps a stack of 6 PRs open", function()
		github = { node(1, "l1", "main") }
		for n = 2, 6 do
			table.insert(github, node(n, "l" .. n, "l" .. (n - 1)))
		end
		local session = open(6)
		local row = assert(row_of(session, "#1  PR 1"))
		assert.equals(-1, vim.fn.foldclosed(row))
	end)

	it("opens the PR of a stack line in a split with gb, and tells when it is this one", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		vim.api.nvim_win_set_cursor(0, { assert(row_of(session, "#1  PR 1")), 0 })
		vim.api.nvim_feedkeys(vim.keycode("gb"), "x", false)
		assert.equals(1, #opened)
		assert.equals(1, opened[1].number)
		assert.equals("owner/repo", opened[1].repo)
		vim.api.nvim_win_set_cursor(0, { assert(row_of(session, "#2  PR 2")), 0 })
		vim.api.nvim_feedkeys(vim.keycode("gb"), "x", false)
		assert.equals(1, #opened)
	end)

	it("opens the line with <Plug>(prs-stack-open) too", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		vim.cmd("runtime plugin/prs.lua")
		vim.api.nvim_win_set_cursor(0, { assert(row_of(session, "#1  PR 1")), 0 })
		vim.api.nvim_feedkeys(vim.keycode("<Plug>(prs-stack-open)"), "x", false)
		assert.equals(1, opened[1].number)
	end)

	describe("menu", function()
		local menus, restore_honcho

		before_each(function()
			menus = {}
			restore_honcho = helpers.stub(require("honcho"), {
				menu = function(title, items)
					table.insert(menus, { title = title, items = items })
				end,
			})
		end)

		after_each(function()
			restore_honcho()
		end)

		it("lists the stack in 'Open in stack...' of the <CR> menu, only for a PR in a stack", function()
			github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
			local session = open(2)
			local item
			for _, entry in ipairs(require("prs.actions").items(session)) do
				if entry.label == "Open in stack..." then
					item = entry
				end
			end
			assert.is_not_nil(item)
			assert.equals("2 PRs", item.desc)
		end)

		it("has no item for a PR in no stack", function()
			github = { node(1, "alone", "main") }
			local session = open(1)
			for _, entry in ipairs(require("prs.actions").items(session)) do
				assert.is_not.equals("Open in stack...", entry.label)
			end
		end)

		it("opens the PR picked, never this one, and is bindable with <Plug>(prs-stack)", function()
			github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
			local session = open(2)
			vim.cmd("runtime plugin/prs.lua")
			vim.api.nvim_feedkeys(vim.keycode("<Plug>(prs-stack)"), "x", false)
			assert.equals("Stack", menus[1].title)
			assert.equals(2, #menus[1].items)
			assert.is_nil(menus[1].items[1].disabled)
			assert.equals("this PR", menus[1].items[2].disabled)
			menus[1].items[1].action()
			assert.equals(1, opened[1].number)
			assert.equals(session.buf, vim.api.nvim_get_current_buf())
		end)
	end)

	it("gives the window, the cursor and the mode back after the real menu closes with Esc", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		local win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_cursor(win, { assert(row_of(session, "#1  PR 1")), 3 })
		stack.open_menu(session)
		helpers.wait_for(function()
			return vim.api.nvim_get_current_win() ~= win
		end)
		vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
		helpers.wait_for(function()
			return vim.api.nvim_get_current_win() == win
		end)
		assert.equals(win, vim.api.nvim_get_current_win())
		assert.same({ assert(row_of(session, "#1  PR 1")), 3 }, vim.api.nvim_win_get_cursor(win))
		assert.equals("n", vim.api.nvim_get_mode().mode)
	end)

	it("gives the window, the cursor and the mode back after the real menu confirms", function()
		github = { node(1, "base-work", "main"), node(2, "child-work", "base-work") }
		local session = open(2)
		local win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_cursor(win, { assert(row_of(session, "#1  PR 1")), 3 })
		stack.open_menu(session)
		helpers.wait_for(function()
			return vim.api.nvim_get_current_win() ~= win
		end)
		vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
		helpers.wait_for(function()
			return #opened == 1
		end)
		assert.equals(1, opened[1].number)
		assert.equals(win, vim.api.nvim_get_current_win())
		assert.same({ assert(row_of(session, "#1  PR 1")), 3 }, vim.api.nvim_win_get_cursor(win))
		assert.equals("n", vim.api.nvim_get_mode().mode)
	end)

	it("asks nothing again for a stack it knows, from any PR of it", function()
		github = { node(1, "l1", "main"), node(2, "l2", "l1"), node(3, "l3", "l2") }
		open(2)
		local asked = #calls
		assert.is_true(asked > 0)
		vim.cmd("silent! only | enew")
		open(3)
		assert.equals(asked, #calls)
		assert.is_truthy(section(view.session())[1]:find("3 PRs", 1, true))
	end)

	it("reuses what the dashboard holds for the PRs under this one", function()
		github = { node(2, "child-work", "base-work") }
		local base = {
			repo = "owner/repo",
			number = 1,
			title = "From the dashboard",
			head = "base-work",
			base = "main",
			is_draft = false,
		}
		helpers.stub(require("prs.dashboard"), {
			known = function()
				return { base }
			end,
		})
		local session = open(2)
		assert.is_truthy(table.concat(section(session), "\n"):find("From the dashboard", 1, true))
		assert.is_nil(calls[1].query:find("headRefName: $b", 1, true))
	end)

	it("stops at 10 levels", function()
		github = { node(1, "l1", "main") }
		for n = 2, 30 do
			table.insert(github, node(n, "l" .. n, "l" .. (n - 1)))
		end
		open(1)
		assert.is_true(#calls <= stack.MAX_LEVELS)
	end)

	it("says it did not load when GitHub fails, and keeps the buffer usable", function()
		github = { node(2, "child-work", "base-work") }
		github.error = "boom"
		local session = open(2)
		local text = table.concat(section(session), "\n")
		assert.is_truthy(text:find("The stack did not load: boom", 1, true))
		assert.is_true(vim.api.nvim_buf_is_valid(session.buf))
	end)

	---@return fun(): integer draws the buffer got so far
	local function count_draws()
		local render = require("prs.render")
		local draws, layout = 0, render.layout
		table.insert(
			restores,
			helpers.stub(render, {
				layout = function(...)
					draws = draws + 1
					return layout(...)
				end,
			})
		)
		return function()
			return draws
		end
	end

	it("draws the buffer once when the answer leaves it as it is", function()
		github = { node(1, "alone", "main") }
		local draws = count_draws()
		open(1)
		assert.equals(1, draws())
	end)

	it("draws the buffer again when the answer adds a stack", function()
		github = { node(1, "l1", "main"), node(2, "l2", "l1") }
		local draws = count_draws()
		open(2)
		assert.equals(2, draws())
	end)

	it("survives 50 forced draws of a buffer with threads and a stack", function()
		github = { node(1, "l1", "main"), node(2, "l2", "l1"), node(3, "l3", "l2") }
		local session = open(2)
		for _ = 1, 50 do
			view.rerender(session)
		end
		assert.is_truthy(row_of(session, "#3  PR 3"))
		assert.is_truthy(row_of(session, "Why b?"))
		assert.is_true(vim.api.nvim_buf_is_valid(session.buf))
	end)

	it("says nothing when the request fails for a PR with no sign of a stack", function()
		github = { node(1, "alone", "main") }
		github.error = "boom"
		local session = open(1)
		assert.same({}, section(session))
	end)

	---@param number integer
	---@param head string
	---@param fields table?
	---@return table a PR of GitHub's own answer for a stack
	local function member(number, head, fields)
		return vim.tbl_extend("force", { number = number, state = "open", draft = false, head = { ref = head, sha = "abc" } }, fields or {})
	end

	it("never asks GitHub's own stacks to draw the section", function()
		github = { node(1, "l1", "main"), node(2, "l2", "l1") }
		native_stacks = { { number = 9, base = { ref = "main" }, pull_requests = { member(1, "l1"), member(2, "l2"), member(3, "l3") } } }
		local session = open(2)
		assert.equals(0, native_calls)
		assert.is_truthy(section(session)[1]:find("2 PRs", 1, true))
	end)

	describe("update stack and search for stack", function()
		local menus, posts, post_error

		---@param number integer
		---@param head string
		---@param base string
		---@return table
		local function chain_node(number, head, base)
			return node(number, head, base)
		end

		before_each(function()
			menus, posts, post_error = {}, {}, nil
			table.insert(
				restores,
				helpers.stub(require("honcho"), {
					menu = function(title, items, opts)
						table.insert(menus, { title = title, items = items, opts = opts })
					end,
				})
			)
			stack.post = function(repo, stack_number, numbers, callback)
				table.insert(posts, { repo = repo, stack = stack_number, numbers = numbers })
				vim.schedule(function()
					callback(not post_error and {} or nil, post_error)
				end)
			end
		end)

		---@param label_start string
		---@return table? the item of the last question that starts so
		local function item(label_start)
			for _, entry in ipairs(menus[#menus].items) do
				if entry.label and entry.label:sub(1, #label_start) == label_start then
					return entry
				end
			end
		end

		---@param level integer?
		---@return integer
		local function notified_at(level)
			local count = 0
			for _, note in ipairs(notified) do
				if not level or note.level == level then
					count = count + 1
				end
			end
			return count
		end

		---@param session PrsSession
		local function run(session)
			stack.update(session.pr, session)
			helpers.wait_for(function()
				return #menus > 0 or #notified > 0
			end)
		end

		it("makes the whole chain when GitHub holds none, after the yes only", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1"), chain_node(3, "l3", "l2") }
			local session = open(3)
			run(session)
			assert.equals("Update stack", menus[1].title)
			assert.equals("Make stack #1 > #2 > #3?", menus[1].items[1].label)
			assert.equals(0, #posts)
			assert.is_true(menus[1].opts.focus(item("Yes")))
			assert.is_false(menus[1].opts.focus(item("No")))
			item("Yes").action()
			helpers.wait_for(function()
				return #posts == 1
			end)
			assert.same({ repo = "owner/repo", stack = nil, numbers = { 1, 2, 3 } }, posts[1])
			helpers.wait_for(function()
				return notified_at(vim.log.levels.INFO) == 1
			end)
			assert.matches("stack made", notified[1].message)
		end)

		it("adds the missing PRs on top of the stack GitHub holds", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1"), chain_node(3, "l3", "l2"), chain_node(4, "l4", "l3") }
			native_stacks = { { number = 9, base = { ref = "main" }, pull_requests = { member(1, "l1"), member(2, "l2") } } }
			local session = open(2)
			run(session)
			assert.equals("Found #3 and #4. Add?", menus[1].items[1].label)
			assert.equals(0, #posts)
			item("Yes").action()
			helpers.wait_for(function()
				return #posts == 1
			end)
			assert.same({ repo = "owner/repo", stack = 9, numbers = { 3, 4 } }, posts[1])
			helpers.wait_for(function()
				return #notified == 1
			end)
		end)

		it("says the stack is up to date and sends nothing", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			native_stacks = { { number = 9, base = { ref = "main" }, pull_requests = { member(1, "l1"), member(2, "l2") } } }
			run(open(2))
			assert.equals(0, #menus)
			assert.equals(0, #posts)
			assert.matches("up to date", notified[1].message)
		end)

		it("does nothing when GitHub's stack differs in another way", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1"), chain_node(3, "l3", "l2") }
			native_stacks = { { number = 9, base = { ref = "main" }, pull_requests = { member(1, "l1"), member(3, "l3"), member(2, "l2") } } }
			run(open(2))
			vim.wait(50)
			assert.equals(0, #menus)
			assert.equals(0, #posts)
			assert.matches("differs", notified[1].message)
		end)

		it("sends nothing when the answer is no", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			run(open(2))
			item("No").action()
			vim.wait(50)
			assert.equals(0, #posts)
		end)

		it("tells GitHub's message once when the write fails", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			post_error = { category = "gh api", message = "Validation Failed" }
			run(open(2))
			item("Yes").action()
			helpers.wait_for(function()
				return notified_at(vim.log.levels.ERROR) == 1
			end)
			vim.wait(50)
			assert.equals(1, notified_at())
			assert.equals("Validation Failed", notified[1].message)
		end)

		it("tells GitHub's message when reading its stack fails", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			native_error = { category = "gh api", message = "Not Found" }
			run(open(2))
			assert.equals(0, #menus)
			assert.equals("Not Found", notified[1].message)
		end)

		it("sends only the open PRs: a merged one under the chain stays out", function()
			github = {
				node(1, "l1", "main", { state = "MERGED", merged = true }),
				chain_node(2, "l2", "l1"),
				chain_node(3, "l3", "l2"),
			}
			run(open(3))
			assert.equals("Make stack #2 > #3?", menus[1].items[1].label)
		end)

		it("walks the branches again: a PR opened since is found", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			local session = open(2)
			local asked = #calls
			table.insert(github, chain_node(3, "l3", "l2"))
			run(session)
			assert.is_true(#calls > asked)
			assert.equals("Make stack #1 > #2 > #3?", menus[1].items[1].label)
		end)

		it("does nothing when the branches fork", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1"), chain_node(3, "l3", "l1") }
			run(open(1))
			assert.equals(0, #menus)
			assert.matches("fork", notified[1].message)
		end)

		---@param session PrsSession
		---@return string[]
		local function menu_labels(session)
			return vim.tbl_map(function(entry)
				return entry.label
			end, require("prs.actions").items(session))
		end

		it("shows Update stack only for a PR in a stack, first when the cursor is on the Stack section", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			local session = open(2)
			vim.api.nvim_win_set_cursor(0, { assert(row_of(session, "## Stack")), 0 })
			assert.equals("Update stack", menu_labels(session)[1])
			vim.api.nvim_win_set_cursor(0, { assert(row_of(session, "#1  PR 1")), 0 })
			assert.equals("Update stack", menu_labels(session)[1])
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			local at = vim.fn.index(menu_labels(session), "Update stack")
			assert.is_true(at > 0)
			assert.is_false(vim.tbl_contains(menu_labels(session), "Search for stack"))
		end)

		it("shows Search for stack, in the last group, only for a PR not known to be in a stack", function()
			github = { chain_node(1, "alone", "main") }
			local session = open(1)
			local all = menu_labels(session)
			assert.is_false(vim.tbl_contains(all, "Update stack"))
			assert.equals("Search for stack", all[#all])
		end)

		it("searches: a stack found since goes through the same question", function()
			github = { chain_node(1, "l1", "main") }
			local session = open(1)
			table.insert(github, chain_node(2, "l2", "l1"))
			for _, entry in ipairs(require("prs.actions").items(session)) do
				if entry.label == "Search for stack" then
					entry.action()
				end
			end
			helpers.wait_for(function()
				return #menus > 0
			end)
			assert.equals("Make stack #1 > #2?", menus[1].items[1].label)
			assert.equals(0, #posts)
		end)

		it("searches: says so when there is no stack", function()
			github = { chain_node(1, "alone", "main") }
			local session = open(1)
			for _, entry in ipairs(require("prs.actions").items(session)) do
				if entry.label == "Search for stack" then
					entry.action()
				end
			end
			helpers.wait_for(function()
				return #notified > 0
			end)
			assert.matches("no stack found", notified[1].message)
			assert.equals(0, #menus)
		end)

		it("is bindable with <Plug>(prs-stack-update) and <Plug>(prs-stack-search)", function()
			github = { chain_node(1, "l1", "main"), chain_node(2, "l2", "l1") }
			open(2)
			vim.cmd("runtime plugin/prs.lua")
			vim.api.nvim_feedkeys(vim.keycode("<Plug>(prs-stack-update)"), "x", false)
			helpers.wait_for(function()
				return #menus > 0
			end)
			assert.equals("Make stack #1 > #2?", menus[1].items[1].label)
			assert.is_not_nil(vim.fn.maparg("<Plug>(prs-stack-search)", "n"))
		end)
	end)

	describe("the question of update stack, in the real menu", function()
		local posts

		before_each(function()
			posts = {}
			stack.post = function(_, _, numbers, callback)
				table.insert(posts, numbers)
				vim.schedule(function()
					callback({}, nil)
				end)
			end
		end)

		---@return PrsSession session
		---@return integer win
		---@return integer[] cursor
		local function ask_from_cursor()
			github = { node(1, "l1", "main"), node(2, "l2", "l1") }
			local session = open(2)
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { assert(row_of(session, "#1  PR 1")), 3 })
			local cursor = vim.api.nvim_win_get_cursor(win)
			stack.update(session.pr, session)
			helpers.wait_for(function()
				return vim.api.nvim_get_current_win() ~= win
			end)
			return session, win, cursor
		end

		it("gives the window, the cursor and the mode back after Esc, and sends nothing", function()
			local _, win, cursor = ask_from_cursor()
			vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
			helpers.wait_for(function()
				return vim.api.nvim_get_current_win() == win
			end)
			assert.same(cursor, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
			vim.wait(50)
			assert.equals(0, #posts)
		end)

		it("sends on Enter (the cursor starts on yes) and gives the focus back", function()
			local _, win, cursor = ask_from_cursor()
			vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
			helpers.wait_for(function()
				return #posts == 1
			end)
			assert.same({ 1, 2 }, posts[1])
			helpers.wait_for(function()
				return vim.api.nvim_get_current_win() == win
			end)
			assert.same(cursor, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
		end)
	end)

	describe("the stack of #495", function()
		local function four()
			github = {
				node(495, "doc-nature-types-enum", "main"),
				node(496, "doc-nature-types-enum-2", "doc-nature-types-enum"),
				node(497, "doc-nature-types-enum-3", "doc-nature-types-enum-2"),
				node(498, "doc-nature-types-enum-4", "doc-nature-types-enum-3"),
			}
		end

		it("is found from the bottom PR, whose base is the default branch", function()
			four()
			local session = open(495)
			local text = section(session)
			assert.is_truthy(text[1]:find("4 PRs", 1, true))
			assert.is_truthy(text[2]:find("◂ this PR 1/4", 1, true))
			assert.is_truthy(text[5]:find("#498", 1, true))
		end)

		it("is drawn in a buffer opened while another one of the PR was still waiting", function()
			four()
			held = {}
			local first = open(495)
			vim.api.nvim_buf_delete(first.buf, { force = true })
			vim.cmd("silent! only | enew")
			local second = open(495)
			assert.is_true(second ~= first)
			local sends = held
			held = nil
			for _, send in ipairs(sends) do
				vim.schedule(send)
			end
			helpers.wait_for(function()
				return #section(second) > 0
			end)
			assert.is_truthy(section(second)[1]:find("4 PRs", 1, true))
		end)

		it("is asked again after an error, once RETRY_MS is over", function()
			four()
			stack.RETRY_MS = 0
			github.error = "boom"
			local session = open(495)
			assert.same({}, section(session))
			github.error = nil
			view.rerender(session)
			helpers.wait_for(function()
				return #section(session) > 0
			end)
			assert.is_truthy(section(session)[1]:find("4 PRs", 1, true))
			stack.RETRY_MS = 30000
		end)

		it("is not asked again after an error before RETRY_MS is over", function()
			four()
			github.error = "boom"
			local session = open(495)
			local asked = #calls
			github.error = nil
			view.rerender(session)
			vim.wait(100)
			assert.equals(asked, #calls)
			assert.same({}, section(session))
		end)
	end)
end)
