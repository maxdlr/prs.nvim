-- Resolving review threads: the mutation, how a thread looks in each state, folding,
-- and the <CR> actions, in a real PR buffer.
local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local render = require("prs.render")
local view = require("prs.view")
local actions = require("prs.actions")
local menu = require("prs.menu")

describe("pr.set_thread_resolved", function()
	local calls, restore

	after_each(function()
		restore()
	end)

	local function run(resolved, stdout)
		calls, restore = helpers.stub_system(function()
			return { stdout = stdout }
		end)
		local result
		pr_api.set_thread_resolved("PRRT_1", resolved, function(state, err)
			result = { state = state, err = err }
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		return result, table.concat(calls[1].cmd, " ")
	end

	it("resolves with the resolveReviewThread mutation", function()
		local result, cmd = run(true, '{"data":{"resolveReviewThread":{"thread":{"id":"PRRT_1","isResolved":true}}}}')
		assert.matches("^gh api graphql %-f query=mutation", cmd)
		assert.matches("resolveReviewThread%(input: { threadId: %$id }%)", cmd)
		assert.matches("%-f id=PRRT_1", cmd)
		assert.is_true(result.state)
	end)

	it("unresolves with the unresolveReviewThread mutation", function()
		local result, cmd = run(false, '{"data":{"unresolveReviewThread":{"thread":{"id":"PRRT_1","isResolved":false}}}}')
		assert.matches("unresolveReviewThread", cmd)
		assert.is_false(result.state)
	end)

	it("reports GitHub's refusal (e.g. no write access)", function()
		local result = run(true, '{"data":null,"errors":[{"message":"Resource not accessible by integration"}]}')
		assert.is_nil(result.state)
		assert.equals("Resource not accessible by integration", result.err.message)
	end)
end)

describe("thread rendering", function()
	before_each(function()
		helpers.setup()
	end)

	local function header(layout, location)
		local row = helpers.find_row(layout.lines, location)
		local tags
		for _, m in ipairs(layout.extmarks) do
			if m.line == row and m.opts.virt_text_pos == "eol" then
				tags = table.concat(vim.tbl_map(function(c)
					return c[1]
				end, m.opts.virt_text))
			end
		end
		return layout.lines[row + 1], tags, row
	end

	it("shows an open thread expanded, with an Open pill and a collapse hint", function()
		local layout = render.layout(helpers.pr())
		local line, tags = header(layout, "src/a.lua:12")
		assert.equals("### ▾ src/a.lua:12", line)
		assert.matches("○ Open", tags)
		assert.matches("1 comment", tags)
		assert.matches("za collapse", tags)
	end)

	it("shows a resolved thread collapsed, with a Resolved pill, a summary and an expand hint", function()
		local layout = render.layout(helpers.pr())
		local line, tags, row = header(layout, "src/b.lua:3")
		assert.equals("### ▸ src/b.lua:3", line)
		assert.matches("✓ Resolved", tags)
		assert.matches("@bob: Done", tags)
		assert.matches("za expand", tags)
		-- Nothing of the thread below its header.
		assert.equals("", layout.lines[row + 2])
		assert.is_nil(helpers.find_row(layout.lines, "Done"))
	end)

	it("dims a resolved thread's location and borders each state in its own color", function()
		local layout = render.layout(helpers.pr())
		local _, _, open_row = header(layout, "src/a.lua:12")
		local _, _, resolved_row = header(layout, "src/b.lua:3")
		local function marks(row)
			local found = { border = nil, dimmed = false }
			for _, m in ipairs(layout.extmarks) do
				if m.line == row and m.opts.virt_text_pos == "inline" then
					found.border = m.opts.virt_text[1][2]
				elseif m.line == row and m.opts.hl_group == "Comment" then
					found.dimmed = true
				end
			end
			return found
		end
		assert.is_false(marks(open_row).dimmed)
		assert.is_true(marks(resolved_row).dimmed)
		assert.are_not.equal(marks(open_row).border, marks(resolved_row).border)
	end)

	it("follows the user's fold toggles both ways", function()
		local layout = render.layout(helpers.pr(), { expanded = { T1 = false, T2 = true } })
		assert.truthy(helpers.find_row(layout.lines, "### ▸ src/a.lua:12"))
		assert.truthy(helpers.find_row(layout.lines, "### ▾ src/b.lua:3"))
		assert.truthy(helpers.find_row(layout.lines, "Done"))
		assert.is_nil(helpers.find_row(layout.lines, "Why b?"))
	end)

	it("keeps resolved threads expanded when collapse_resolved is off", function()
		helpers.setup({ threads = { collapse_resolved = false } })
		local layout = render.layout(helpers.pr())
		assert.truthy(helpers.find_row(layout.lines, "### ▾ src/b.lua:3"))
	end)

	it("shortens long first comments in the summary", function()
		assert.equals("short", render.summary("short\nsecond line"))
		local long = render.summary(string.rep("é", 80))
		assert.equals(60, vim.fn.strchars(long))
		assert.matches("…$", long)
	end)
end)

describe("resolving in the PR buffer", function()
	local session, restores, server, mutations, notified, opened_menu

	local function lines()
		return vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
	end
	local function goto_thread(location)
		local row = helpers.find_row(lines(), location)
		vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
	end
	local function current()
		return vim.api.nvim_get_current_line()
	end
	local function keys(str)
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(str, true, false, true), "xt", false)
	end
	local function menu_labels()
		return vim.tbl_map(function(i)
			return i.label
		end, opened_menu.items)
	end

	before_each(function()
		helpers.setup()
		restores, mutations, opened_menu = {}, {}, nil
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		server = helpers.pr()
		table.insert(restores, helpers.stub(pr_api, {
			fetch = function(_, _, cb)
				cb(vim.deepcopy(server), nil)
			end,
			set_thread_resolved = function(id, resolved, cb)
				table.insert(mutations, { id = id, resolved = resolved })
				vim.schedule(function()
					cb(resolved, nil)
				end)
			end,
		}))
		table.insert(restores, helpers.stub(menu, {
			open = function(title, items)
				opened_menu = { title = title, items = items }
			end,
		}))
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
	end)

	after_each(function()
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	it("za collapses an open thread and expands it back", function()
		goto_thread("src/a.lua:12")
		keys("za")
		assert.equals("### ▸ src/a.lua:12", current())
		assert.is_nil(helpers.find_row(lines(), "Why b?"))
		keys("za")
		assert.equals("### ▾ src/a.lua:12", current())
		assert.truthy(helpers.find_row(lines(), "Why b?"))
	end)

	it("za expands a resolved thread to read it, and collapses it back", function()
		goto_thread("src/b.lua:3")
		keys("za")
		assert.equals("### ▾ src/b.lua:3", current())
		assert.truthy(helpers.find_row(lines(), "Done"))
		keys("za")
		assert.equals("### ▸ src/b.lua:3", current())
	end)

	it("za works from inside an expanded thread, not just on its header", function()
		goto_thread("Why b?")
		keys("za")
		assert.equals("### ▸ src/a.lua:12", current())
	end)

	it("offers Resolve on an open thread and Unresolve on a resolved one, collapsed or not", function()
		goto_thread("src/a.lua:12")
		actions.open(session)
		assert.equals("Resolve thread", menu_labels()[1])
		assert.equals("Collapse thread", menu_labels()[2])

		goto_thread("src/b.lua:3")
		actions.open(session)
		assert.equals("Unresolve thread", menu_labels()[1])
		assert.equals("Expand thread", menu_labels()[2])

		keys("za")
		actions.open(session)
		assert.equals("Unresolve thread", menu_labels()[1])
		assert.equals("Collapse thread", menu_labels()[2])
	end)

	it("doesn't offer thread actions away from threads", function()
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		actions.open(session)
		assert.is_false(vim.tbl_contains(menu_labels(), "Resolve thread"))
		assert.is_false(vim.tbl_contains(menu_labels(), "Unresolve thread"))
	end)

	it("resolving collapses the thread, marks it resolved, and keeps the cursor on it", function()
		goto_thread("Why b?")
		actions.open(session)
		opened_menu.items[1].action()
		helpers.wait_for(function()
			return current():match("▸") ~= nil
		end)
		assert.same({ { id = "T1", resolved = true } }, mutations)
		assert.equals("### ▸ src/a.lua:12", current())
		assert.is_nil(helpers.find_row(lines(), "Why b?"))
		assert.truthy(helpers.find_row(lines(), "## Review threads  0 open · 2 resolved"))
		assert.matches("src/a.lua:12 resolved", notified[#notified].message)
	end)

	it("unresolving expands the thread again, even after a manual collapse", function()
		goto_thread("src/b.lua:3")
		actions.open(session)
		opened_menu.items[1].action()
		helpers.wait_for(function()
			return current():match("▾") ~= nil
		end)
		assert.same({ { id = "T2", resolved = false } }, mutations)
		assert.truthy(helpers.find_row(lines(), "Done"))
		assert.truthy(helpers.find_row(lines(), "## Review threads  2 open · 0 resolved"))
	end)

	it("Expand/Collapse thread from the menu toggles the fold", function()
		goto_thread("src/b.lua:3")
		actions.open(session)
		opened_menu.items[2].action()
		assert.equals("### ▾ src/b.lua:3", current())
	end)

	it("keeps unsaved description edits through a resolve", function()
		require("prs.config").options.autosave.enabled = false
		local regions = require("prs.regions")
		local body
		for _, r in ipairs(session.regions) do
			if r.field == "body" then
				body = r
			end
		end
		local sr, sc, er, ec = regions.range(session.buf, body)
		vim.api.nvim_win_set_cursor(0, { sr + 1, sc })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
		vim.api.nvim_buf_set_text(session.buf, sr, sc, er, ec, { "Unsaved" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })

		goto_thread("src/a.lua:12")
		actions.open(session)
		opened_menu.items[1].action()
		helpers.wait_for(function()
			return #mutations == 1 and current():match("▸") ~= nil
		end)
		for _, r in ipairs(session.regions) do
			if r.field == "body" then
				assert.equals("Unsaved", regions.text(session.buf, r))
			end
		end
		assert.is_true(vim.bo[session.buf].modified)
	end)

	it("leaves the thread as it was when GitHub refuses", function()
		restores[#restores + 1] = helpers.stub(pr_api, {
			set_thread_resolved = function(_, _, cb)
				cb(nil, { category = "GraphQL Error", message = "Resource not accessible" })
			end,
		})
		goto_thread("src/a.lua:12")
		actions.open(session)
		opened_menu.items[1].action()
		assert.equals("### ▾ src/a.lua:12", current())
		assert.equals("Resource not accessible", notified[#notified].message)
	end)
end)
