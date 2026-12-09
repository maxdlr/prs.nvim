local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local render = require("prs.render")
local style = require("prs.style")
local view = require("prs.view")
local actions = require("prs.actions")
local honcho = require("honcho")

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

	it("shows an open thread with an Open pill, a marker and a collapse hint", function()
		local layout = render.layout(helpers.pr())
		local line, tags, row = header(layout, "src/a.lua:12")
		assert.equals("### `src/a.lua:12`", line)
		assert.matches("○ Open", tags)
		assert.matches("1 comment", tags)
		assert.matches("za collapse", tags)
		local marker
		for _, m in ipairs(layout.extmarks) do
			if m.line == row and m.col == 4 and m.opts.virt_text_pos == "inline" then
				marker = m.opts.virt_text[1][1]
			end
		end
		assert.equals("▾ ", marker)
	end)

	it("keeps a resolved thread's whole text in the buffer, so a search can find it", function()
		local layout = render.layout(helpers.pr())
		local line, tags = header(layout, "src/b.lua:3")
		assert.equals("### `src/b.lua:3`", line)
		assert.matches("✓ Resolved", tags)
		assert.truthy(helpers.find_row(layout.lines, "Done"))
	end)

	it("describes a collapsed thread's fold line with a Resolved pill, a summary and an expand hint", function()
		local thread = helpers.pr().threads[2]
		local text = table.concat(vim.tbl_map(function(chunk)
			return chunk[1]
		end, render.fold_chunks(thread)))
		assert.matches("^│ ### ▸ src/b.lua:3", text)
		assert.matches("✓ Resolved", text)
		assert.matches("1 comment", text)
		assert.matches("@bob: Done", text)
		assert.matches("za expand", text)
		for _, chunk in ipairs(render.fold_chunks(thread)) do
			assert.is_string(chunk[2])
		end
	end)

	it("dims a resolved thread's location and borders each state in its own color", function()
		local layout = render.layout(helpers.pr())
		local _, _, open_row = header(layout, "src/a.lua:12")
		local _, _, resolved_row = header(layout, "src/b.lua:3")
		local function marks(row)
			local found = { border = nil, dimmed = false }
			for _, m in ipairs(layout.extmarks) do
				if m.line == row and m.opts.virt_text_pos == "inline" then
					found.border = vim.inspect(m.opts.virt_text[1][2])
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

	it("lists one fold per thread, from its header to its blank last line", function()
		local layout = render.layout(helpers.pr())
		assert.equals(2, #layout.folds)
		for _, fold in ipairs(layout.folds) do
			assert.matches("^### ", layout.lines[fold.start_row + 1])
			assert.are_not.equal("", layout.lines[fold.end_row])
			assert.equals("", layout.lines[fold.end_row + 1])
			assert.equals("", layout.lines[fold.end_row + 2])
		end
		assert.equals("T1", layout.folds[1].thread.id)
		assert.truthy(layout.folds[2].end_row > layout.folds[2].start_row)
	end)

	it("draws every thread as a box: rules above and below to the window's edge, a tinted left border on each row", function()
		local layout = render.layout(helpers.pr())
		local fold = layout.folds[1]
		local above, below = 0, 0
		local tinted, bordered = {}, {}
		for _, m in ipairs(layout.extmarks) do
			if m.opts.virt_lines then
				local text = m.opts.virt_lines[1][1][1]
				if m.opts.virt_lines_above and m.line == fold.start_row then
					assert.equals("╭" .. string.rep("─", 500), text)
					above = above + 1
				elseif m.line == fold.end_row then
					assert.equals("╰" .. string.rep("─", 500), text)
					below = below + 1
				end
			end
			if m.opts.hl_eol and m.opts.hl_group then
				tinted[m.line] = true
				assert.is_true(m.opts.priority < 4096, "the tint must stay under pills' backgrounds")
			end
			assert.is_nil(m.opts.line_hl_group, "a line_hl_group background would hide every other one")
			if m.opts.virt_text_pos == "inline" and m.col == 0 and m.opts.virt_text[1][1] == "│ " then
				bordered[m.line] = true
			end
		end
		assert.equals(1, above)
		assert.equals(1, below)
		for row = fold.start_row, fold.end_row do
			assert.is_true(tinted[row], "row " .. row .. " not tinted")
			assert.is_true(bordered[row], "row " .. row .. " has no border")
		end
		assert.is_nil(tinted[fold.end_row + 1])
		assert.is_nil(bordered[fold.end_row + 1])
	end)

	it("tints open and resolved threads differently", function()
		local layout = render.layout(helpers.pr())
		local function tint(row)
			for _, m in ipairs(layout.extmarks) do
				if m.line == row and m.opts.hl_eol then
					return m.opts.hl_group
				end
			end
		end
		assert.are_not.equal(tint(layout.folds[1].start_row), tint(layout.folds[2].start_row))
	end)

	it("tints thread boxes with threads.background, not the state colors", function()
		local function tints(layout)
			local found = {}
			for _, m in ipairs(layout.extmarks) do
				if m.opts.hl_eol then
					found[m.opts.hl_group] = true
				end
			end
			return vim.tbl_keys(found)
		end
		-- Defaults: blue for open, gray for resolved; never the green of `✓ Resolved`.
		local defaults = tints(render.layout(helpers.pr()))
		table.sort(defaults)
		assert.same({ "PrsTint58a6ff", "PrsTint8b949e" }, defaults)

		helpers.setup({ threads = { background = { open = "#112233", resolved = false } } })
		assert.same({ "PrsTint112233" }, tints(render.layout(helpers.pr())))

		helpers.setup({ threads = { background = false } })
		assert.same({}, tints(render.layout(helpers.pr())))
	end)

	it("collapses resolved threads by default, and follows the user's toggles both ways", function()
		local open, resolved = helpers.pr().threads[1], helpers.pr().threads[2]
		assert.is_false(render.thread_collapsed(open))
		assert.is_true(render.thread_collapsed(resolved))
		assert.is_true(render.thread_collapsed(open, { T1 = false }))
		assert.is_false(render.thread_collapsed(resolved, { T2 = true }))
	end)

	it("keeps resolved threads expanded when collapse_resolved is off", function()
		helpers.setup({ threads = { collapse_resolved = false } })
		assert.is_false(render.thread_collapsed(helpers.pr().threads[2]))
	end)

	describe("Copilot severity", function()
		local function copilot_pr()
			local pr = helpers.pr()
			pr.threads[1].severity = "high"
			pr.threads[1].comments = {
				{ author = "copilot-pull-request-reviewer", body = "Risky", created_at = "2026-01-02T00:00:00Z", severity = "high" },
				{ author = "max", body = "Fixed", created_at = "2026-01-02T00:00:00Z" },
			}
			pr.threads[2].severity = "low"
			pr.threads[2].comments[1].severity = "low"
			return pr
		end

		local function inline_text_at(layout, row)
			local text = {}
			for _, m in ipairs(layout.extmarks) do
				if m.line == row and m.opts.virt_text_pos == "inline" and m.col > 0 then
					for _, chunk in ipairs(m.opts.virt_text) do
						table.insert(text, chunk[1])
					end
				end
			end
			return table.concat(text)
		end

		it("flags the thread header with its highest severity", function()
			local _, tags = header(render.layout(copilot_pr()), "src/a.lua:12")
			assert.matches(style.ICONS.copilot .. " High", tags, 1, true)
		end)

		it("flags each Copilot comment, and only those", function()
			local layout = render.layout(copilot_pr())
			local copilot_row = helpers.find_row(layout.lines, "@copilot-pull-request-reviewer ·")
			local max_row = helpers.find_row(layout.lines, "@max ·")
			assert.truthy(inline_text_at(layout, copilot_row):find(style.ICONS.copilot .. " High", 1, true))
			assert.equals("", inline_text_at(layout, max_row))
		end)

		it("keeps the flag on a collapsed thread's fold line", function()
			local text = table.concat(vim.tbl_map(function(chunk)
				return chunk[1]
			end, render.fold_chunks(copilot_pr().threads[2])))
			assert.truthy(text:find(style.ICONS.copilot .. " Low", 1, true))
		end)

		it("draws a review overview's severity flags after the list bullet", function()
			local pr = helpers.pr()
			pr.comments = {
				{
					author = "copilot-pull-request-reviewer",
					state = "COMMENTED",
					created_at = "2026-01-02T00:00:00Z",
					body = "**1 open issue**\n\n- [Add a test](https://x) · New",
					flags = { [3] = "medium" },
				},
			}
			local layout = render.layout(pr)
			local row = helpers.find_row(layout.lines, "- [Add a test]")
			local pill
			for _, m in ipairs(layout.extmarks) do
				if m.line == row and m.opts.virt_text_pos == "inline" and m.col > 0 then
					pill = { col = m.col, text = m.opts.virt_text[2][1] }
				end
			end
			assert.same({ col = 2, text = " " .. style.ICONS.copilot .. " Medium " }, pill)
		end)

		it("shows nothing on threads without Copilot comments", function()
			local _, tags = header(render.layout(helpers.pr()), "src/a.lua:12")
			assert.falsy(tags:find(style.ICONS.copilot, 1, true))
		end)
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
		table.insert(restores, helpers.stub(honcho, {
			menu = function(title, items)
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

	local function closed(location)
		local row = helpers.find_row(lines(), location)
		return vim.fn.foldclosed(row + 1) ~= -1
	end

	it("starts with open threads expanded and resolved ones folded, as one line", function()
		assert.is_false(closed("src/a.lua:12"))
		assert.is_true(closed("src/b.lua:3"))
		local row = helpers.find_row(lines(), "src/b.lua:3")
		local text = vim.fn.foldtextresult(row + 1)
		assert.matches("^│ ### ▸ src/b.lua:3", text)
		assert.matches("✓ Resolved", text)
		assert.matches("@bob: Done", text)
		assert.matches("za expand", text)
	end)

	it("draws an open thread as a box on screen and a folded one as a single line", function()
		vim.o.lines = 60
		vim.o.columns = 110
		vim.cmd("redraw")
		local screen = {}
		for row = 1, 58 do
			local cells = {}
			for col = 1, 110 do
				cells[col] = vim.fn.screenstring(row, col)
			end
			screen[row] = table.concat(cells)
		end
		local top = helpers.find_row(screen, "╭")
		local header = helpers.find_row(screen, "### ▾ src/a.lua:12")
		local bottom = helpers.find_row(screen, "╰")
		assert.truthy(top and header and bottom)
		assert.is_true(top < header and header < bottom)
		local folded = helpers.find_row(screen, "│ ### ▸ src/b.lua:3")
		assert.truthy(folded)
		assert.is_nil(screen[folded + 2]:find("@bob", 1, true))
	end)

	it("za collapses an open thread and expands it back, without touching the text", function()
		goto_thread("src/a.lua:12")
		keys("za")
		assert.is_true(closed("src/a.lua:12"))
		assert.truthy(helpers.find_row(lines(), "Why b?"))
		keys("za")
		assert.is_false(closed("src/a.lua:12"))
	end)

	it("za expands a resolved thread to read it, and collapses it back", function()
		goto_thread("src/b.lua:3")
		keys("za")
		assert.is_false(closed("src/b.lua:3"))
		keys("za")
		assert.is_true(closed("src/b.lua:3"))
	end)

	it("collapses a thread resolved elsewhere on refresh, keeping the user's own toggles", function()
		goto_thread("src/b.lua:3")
		keys("za")
		server.threads[1].is_resolved = true
		view.refresh(session, { quiet = true })
		assert.is_true(closed("src/a.lua:12"))
		assert.is_false(closed("src/b.lua:3"))
	end)

	it("za works from inside an expanded thread, not just on its header", function()
		goto_thread("Why b?")
		keys("za")
		assert.is_true(closed("src/a.lua:12"))
	end)

	it("/ finds text inside a folded resolved thread and opens it", function()
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		assert.is_true(closed("src/b.lua:3"))
		keys("/Done<CR>")
		assert.equals("Done", vim.api.nvim_get_current_line())
		assert.is_false(closed("src/b.lua:3"))
		assert.is_true(vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]) == -1)
		keys("<Esc>")
		vim.cmd("nohlsearch")
		view.rerender(session)
		assert.is_false(closed("src/b.lua:3"))
	end)

	it("keeps other threads' folds as the user left them through a refresh", function()
		goto_thread("src/b.lua:3")
		keys("za")
		goto_thread("src/a.lua:12")
		keys("za")
		view.refresh(session, { quiet = true })
		helpers.wait_for(function()
			return false
		end, 50)
		assert.is_false(closed("src/b.lua:3"))
		assert.is_true(closed("src/a.lua:12"))
	end)

	it("offers Resolve on an open thread and Unresolve on a resolved one, collapsed or not", function()
		goto_thread("src/a.lua:12")
		actions.open(session)
		assert.equals("Resolve thread", menu_labels()[2])
		assert.equals("Collapse thread", menu_labels()[3])

		goto_thread("src/b.lua:3")
		actions.open(session)
		assert.equals("Unresolve thread", menu_labels()[2])
		assert.equals("Expand thread", menu_labels()[3])

		keys("za")
		actions.open(session)
		assert.equals("Unresolve thread", menu_labels()[2])
		assert.equals("Collapse thread", menu_labels()[3])
	end)

	it("doesn't offer thread actions away from threads", function()
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		actions.open(session)
		assert.is_false(vim.tbl_contains(menu_labels(), "Resolve thread"))
		assert.is_false(vim.tbl_contains(menu_labels(), "Unresolve thread"))
	end)

	it("resolving folds the thread, marks it resolved, and keeps the cursor on it", function()
		goto_thread("Why b?")
		actions.open(session)
		opened_menu.items[2].action()
		helpers.wait_for(function()
			return #mutations == 1 and closed("src/a.lua:12")
		end)
		assert.same({ { id = "T1", resolved = true } }, mutations)
		assert.equals("### `src/a.lua:12`", current())
		assert.truthy(helpers.find_row(lines(), "Why b?"))
		assert.truthy(helpers.find_row(lines(), "## Review threads  0 open · 2 resolved"))
		assert.matches("src/a.lua:12 resolved", notified[#notified].message)
	end)

	it("resolving leaves the other threads' folds alone", function()
		goto_thread("src/b.lua:3")
		keys("za")
		goto_thread("src/a.lua:12")
		actions.open(session)
		opened_menu.items[2].action()
		helpers.wait_for(function()
			return #mutations == 1 and closed("src/a.lua:12")
		end)
		assert.is_false(closed("src/b.lua:3"))
	end)

	it("unresolving opens the thread again, even after a manual collapse", function()
		goto_thread("src/b.lua:3")
		actions.open(session)
		opened_menu.items[2].action()
		helpers.wait_for(function()
			return #mutations == 1 and not closed("src/b.lua:3")
		end)
		assert.same({ { id = "T2", resolved = false } }, mutations)
		assert.truthy(helpers.find_row(lines(), "## Review threads  2 open · 0 resolved"))
	end)

	it("Expand/Collapse thread from the menu folds the thread, wherever the cursor is", function()
		goto_thread("src/b.lua:3")
		actions.open(session)
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		opened_menu.items[3].action()
		assert.is_false(closed("src/b.lua:3"))
		goto_thread("src/b.lua:3")
		actions.open(session)
		assert.equals("Collapse thread", menu_labels()[3])
		opened_menu.items[3].action()
		assert.is_true(closed("src/b.lua:3"))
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
		opened_menu.items[2].action()
		helpers.wait_for(function()
			return #mutations == 1 and closed("src/a.lua:12")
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
		opened_menu.items[2].action()
		assert.is_false(closed("src/a.lua:12"))
		assert.equals("Resource not accessible", notified[#notified].message)
	end)
end)
