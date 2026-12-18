local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local view = require("prs.view")
local regions = require("prs.regions")
local autosave = require("prs.autosave")

describe("PR buffer", function()
	local updates, restore_api, notified, restore_notify, current_pr

	local function open(pr)
		current_pr = pr or helpers.pr()
		view.open(current_pr.repo, current_pr.number, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		return view.session()
	end

	local function region(session, field)
		for _, r in ipairs(session.regions) do
			if r.field == field then
				return r
			end
		end
	end

	-- Replaces a field's text with the cursor inside it, like a user would.
	local function set_field(session, field, lines)
		local sr, sc, er, ec = regions.range(session.buf, region(session, field))
		vim.api.nvim_win_set_cursor(0, { sr + 1, sc })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = session.buf })
		vim.api.nvim_buf_set_text(session.buf, sr, sc, er, ec, lines)
	end

	before_each(function()
		helpers.setup()
		notified, restore_notify = helpers.capture_notifications()
		updates = {}
		restore_api = helpers.stub(pr_api, {
			fetch = function(_, number, callback)
				vim.schedule(function()
					callback(vim.tbl_extend("force", vim.deepcopy(current_pr), { number = number }), nil)
				end)
			end,
			update = function(repo, number, fields, callback)
				table.insert(updates, { repo = repo, number = number, fields = fields })
				if callback then
					vim.schedule(function()
						callback(true, nil)
					end)
					return
				end
				return true, nil
			end,
		})
	end)

	after_each(function()
		vim.cmd("silent! only")
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		restore_api()
		restore_notify()
	end)

	it("opens as prs://owner/repo/N with its own filetype", function()
		local session = open()
		assert.equals("prs://owner/repo/7", vim.api.nvim_buf_get_name(session.buf))
		assert.equals("prs", vim.bo[session.buf].filetype)
		assert.equals("acwrite", vim.bo[session.buf].buftype)
	end)

	it("sets its fold options on its window only, never globally", function()
		-- Values the buffer never uses, so a leak can't go unnoticed. (OptionSet, which
		-- treesitter's fold refresh listens to, doesn't fire in a headless test run.)
		local saved = { vim.go.foldmethod, vim.go.foldminlines, vim.go.foldtext }
		vim.go.foldmethod, vim.go.foldminlines, vim.go.foldtext = "indent", 3, "foldtext()"
		open()
		local leaked = { vim.go.foldmethod, vim.go.foldminlines, vim.go.foldtext }
		vim.go.foldmethod, vim.go.foldminlines, vim.go.foldtext = unpack(saved)
		assert.equals("manual", vim.wo.foldmethod)
		assert.equals(0, vim.wo.foldminlines)
		assert.same({ "indent", 3, "foldtext()" }, leaked)
	end)

	it("autosaves title and description edits in one call", function()
		local session = open()
		set_field(session, "title", { "Better title" })
		set_field(session, "body", { "New", "body" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = session.buf })
		assert.is_true(vim.bo[session.buf].modified)

		helpers.wait_for(function()
			return #updates > 0
		end)
		assert.equals(1, #updates)
		assert.same({ title = "Better title", body = "New\nbody" }, updates[1].fields)
		helpers.wait_for(function()
			return not vim.bo[session.buf].modified
		end)
		assert.equals("saved", session.status)
	end)

	it("saves right away on :w, in the background", function()
		local session = open()
		set_field(session, "title", { "Now" })
		vim.api.nvim_buf_call(session.buf, function()
			vim.cmd("write")
		end)
		assert.same({ title = "Now" }, updates[1].fields)
		-- The stub answers on the next tick: :w returned before GitHub did.
		assert.equals("saving", session.status)
		assert.is_false(vim.bo[session.buf].modified)
		helpers.wait_for(function()
			return session.status == "saved"
		end)
	end)

	it("shows edits made during a save as unsaved until :w queues them", function()
		local session = open()
		set_field(session, "title", { "One" })
		autosave.flush(session)
		set_field(session, "title", { "Two" })
		autosave.refresh_status(session)
		assert.is_true(vim.bo[session.buf].modified)
		vim.api.nvim_buf_call(session.buf, function()
			vim.cmd("write")
		end)
		assert.is_false(vim.bo[session.buf].modified)
		helpers.wait_for(function()
			return #updates == 2
		end)
		assert.same({ title = "Two" }, updates[2].fields)
	end)

	it("waits for the save in flight when the buffer goes away, without sending it twice", function()
		local session = open()
		set_field(session, "title", { "Last" })
		vim.api.nvim_buf_call(session.buf, function()
			vim.cmd("write")
		end)
		vim.api.nvim_buf_delete(session.buf, { force = true })
		assert.equals(1, #updates)
		assert.same({ title = "Last" }, updates[1].fields)
	end)

	it("refuses an empty title", function()
		local session = open()
		set_field(session, "title", { "" })
		autosave.flush_sync(session)
		assert.equals(0, #updates)
		assert.equals("error", session.status)
	end)

	it("reverts edits to read-only text, keeping field edits", function()
		local session = open()
		set_field(session, "title", { "Kept" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = session.buf })
		local url_row = helpers.find_row(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), "https://github.com")
		vim.bo[session.buf].modifiable = true
		vim.api.nvim_buf_set_lines(session.buf, url_row, url_row + 1, false, { "vandalized" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = session.buf })
		helpers.wait_for(function()
			return vim.api.nvim_buf_get_lines(session.buf, url_row, url_row + 1, false)[1] ~= "vandalized"
		end)
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		assert.equals("# Kept", lines[1])
		assert.truthy(helpers.find_row(lines, "https://github.com/owner/repo/pull/7"))
	end)

	it("is only modifiable inside the title and description", function()
		local session = open()
		vim.api.nvim_win_set_cursor(0, { 1, 3 })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = session.buf })
		assert.is_true(vim.bo[session.buf].modifiable)
		vim.api.nvim_win_set_cursor(0, { 3, 0 })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = session.buf })
		assert.is_false(vim.bo[session.buf].modifiable)
	end)

	it("jumps between threads, finds the one under the cursor, and expands resolved ones", function()
		local session = open()
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		vim.cmd("normal ]t")
		assert.equals("T1", view.thread_at_cursor(session).id)
		vim.cmd("normal ]t")
		assert.equals("T2", view.thread_at_cursor(session).id)
		assert.is_true(vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]) ~= -1)
		vim.cmd("normal za")
		assert.equals("T2", view.thread_at_cursor(session).id)
		assert.equals(-1, vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]))
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		assert.truthy(helpers.find_row(lines, "Done"))
	end)

	it("keeps unsaved edits through a refresh", function()
		local session = open()
		-- Autosave off: the edit stays unsaved until the refresh.
		require("prs.config").options.autosave.enabled = false
		set_field(session, "body", { "Unsaved" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = session.buf })
		current_pr = helpers.pr({ title = "Changed upstream", body = "Unsaved" })
		view.refresh(session, { quiet = true })
		helpers.wait_for(function()
			return vim.api.nvim_buf_get_lines(session.buf, 0, 1, false)[1] == "# Changed upstream"
		end)
		assert.same({ body = "Unsaved" }, updates[1].fields)
		assert.equals("Unsaved", regions.text(session.buf, region(session, "body")))
	end)

	it("reuses the buffer for the same PR", function()
		local session = open()
		open()
		assert.equals(session.buf, view.session().buf)
		assert.same({ repo = "owner/repo", number = 7 }, view.last_viewed())
	end)

	it("opens in the window the cursor was in when asked, even if it moved during the fetch", function()
		current_pr = helpers.pr()
		local asked_from = vim.api.nvim_get_current_win()
		vim.cmd("vsplit")
		local other = vim.api.nvim_get_current_win()
		vim.api.nvim_set_current_win(asked_from)
		view.open("owner/repo", 7, { quiet = true })
		vim.api.nvim_set_current_win(other)
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		local session = view.session()
		assert.equals(asked_from, vim.api.nvim_get_current_win())
		assert.equals(session.buf, vim.api.nvim_win_get_buf(asked_from))
		assert.are_not.equals(session.buf, vim.api.nvim_win_get_buf(other))
	end)

	it("opens in a vertical split right of the window with split", function()
		current_pr = helpers.pr()
		local asked_from = vim.api.nvim_get_current_win()
		local before = vim.api.nvim_win_get_buf(asked_from)
		view.open("owner/repo", 7, { quiet = true, split = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		local win = vim.api.nvim_get_current_win()
		assert.are_not.equals(asked_from, win)
		assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
		assert.is_true(vim.fn.win_screenpos(win)[2] > vim.fn.win_screenpos(asked_from)[2])
		assert.equals(before, vim.api.nvim_win_get_buf(asked_from))
	end)

	it("R fetches the PR again and says so", function()
		local session = open()
		local fetches = 0
		local fetch = pr_api.fetch
		pr_api.fetch = function(...)
			fetches = fetches + 1
			return fetch(...)
		end
		vim.api.nvim_set_current_buf(session.buf)
		vim.api.nvim_feedkeys("R", "xt", false)
		assert.is_true(helpers.wait_for(function()
			return notified[#notified] and notified[#notified].message == string.format("#%d reloaded", current_pr.number)
		end))
		pr_api.fetch = fetch
		assert.equals(1, fetches)
		assert.equals("n", vim.api.nvim_get_mode().mode)
	end)

	describe("on a PR link", function()
		local function on_link()
			local session = open(helpers.pr({ body = "See https://github.com/owner/repo/pull/9 too" }))
			local row = helpers.find_row(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), "pull/9")
			vim.api.nvim_win_set_cursor(0, { row + 1, 10 })
			return session
		end
		local function keys(str)
			vim.api.nvim_feedkeys(str, "xt", false)
		end
		local function shown()
			return helpers.wait_for(function()
				return vim.api.nvim_buf_get_name(0) == "prs://owner/repo/9"
			end)
		end

		it("gb opens the linked PR in a split to the right", function()
			on_link()
			local from = vim.api.nvim_get_current_win()
			keys("gb")
			assert.is_true(shown())
			assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
			assert.is_true(vim.fn.win_screenpos(0)[2] > vim.fn.win_screenpos(from)[2])
			assert.equals("prs://owner/repo/7", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(from)))
		end)

		it("gB opens the linked PR in the same window", function()
			on_link()
			local from = vim.api.nvim_get_current_win()
			keys("gB")
			assert.is_true(shown())
			assert.equals(1, #vim.api.nvim_tabpage_list_wins(0))
			assert.equals(from, vim.api.nvim_get_current_win())
		end)

		it("says so off a PR link", function()
			open()
			vim.api.nvim_win_set_cursor(0, { 1, 0 })
			keys("gb")
			assert.equals(1, #vim.api.nvim_tabpage_list_wins(0))
			assert.equals("no PR link under cursor", notified[#notified].message)
		end)
	end)

	describe("on a short reference", function()
		local fetched, original

		before_each(function()
			fetched = {}
			original = pr_api.fetch
			pr_api.fetch = function(repo, number, callback)
				table.insert(fetched, repo .. "#" .. number)
				return original(repo, number, callback)
			end
		end)

		after_each(function()
			pr_api.fetch = original
		end)

		local function keys(str)
			vim.api.nvim_feedkeys(str, "xt", false)
		end

		---@param token string the text of the body to put the cursor on, at `offset` bytes in
		---@param offset integer?
		local function on(token, offset)
			local body = "Part of #9, then other/lib#4 and acme/api#3, see https://github.com/owner/repo/pull/8 ok"
			local session = open(helpers.pr({ body = body }))
			local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
			local row = helpers.find_row(lines, token)
			local col = lines[row + 1]:find(token, 1, true) - 1 + (offset or 0)
			vim.api.nvim_win_set_cursor(0, { row + 1, col })
			fetched = {}
		end

		it("gb opens #9 as a PR of the repo of the buffer, in a split", function()
			on("#9")
			local from = vim.api.nvim_get_current_win()
			keys("gb")
			helpers.wait_for(function()
				return #fetched == 1
			end)
			assert.same({ "owner/repo#9" }, fetched)
			assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
			assert.is_true(vim.fn.win_screenpos(0)[2] > vim.fn.win_screenpos(from)[2])
		end)

		it("gb opens other/lib#4 of another repo, from any byte of it", function()
			on("other/lib#4", 8)
			keys("gb")
			helpers.wait_for(function()
				return #fetched == 1
			end)
			assert.same({ "other/lib#4" }, fetched)
		end)

		it("gb opens acme/api#3, written in full", function()
			on("acme/api#3")
			keys("gb")
			helpers.wait_for(function()
				return #fetched == 1
			end)
			assert.same({ "acme/api#3" }, fetched)
		end)

		it("gb still opens a URL, and gB opens #9 in the same window", function()
			on("pull/8")
			keys("gb")
			helpers.wait_for(function()
				return #fetched == 1
			end)
			assert.same({ "owner/repo#8" }, fetched)
			vim.cmd("silent! only")
			on("#9")
			local from = vim.api.nvim_get_current_win()
			keys("gB")
			helpers.wait_for(function()
				return #fetched == 1
			end)
			assert.same({ "owner/repo#9" }, fetched)
			assert.equals(1, #vim.api.nvim_tabpage_list_wins(0))
			assert.equals(from, vim.api.nvim_get_current_win())
		end)

		it("says so between two references", function()
			on("then", 1)
			keys("gb")
			assert.same({}, fetched)
			assert.equals("no PR link under cursor", notified[#notified].message)
		end)
	end)

	describe("the linked PRs", function()
		local function labels(session)
			return vim.tbl_map(function(item)
				return item.label
			end, require("prs.actions").items(session))
		end

		it("are offered in the menu when the description names some", function()
			assert.is_true(vim.tbl_contains(labels(open(helpers.pr({ body = "after #4" }))), "Open linked PRs"))
		end)

		it("are not offered when it names none", function()
			assert.is_false(vim.tbl_contains(labels(open(helpers.pr({ body = "nothing" }))), "Open linked PRs"))
		end)
	end)

	it("keeps the cursor on the comment it was on when a refresh adds lines above it", function()
		local session = open()
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		vim.api.nvim_win_set_cursor(0, { helpers.find_row(lines, "Looks good") + 1, 4 })
		current_pr = helpers.pr()
		table.insert(current_pr.threads[1].comments, {
			id = "PRRC_3",
			type = "review_comment",
			mine = true,
			author = "max",
			body = "Because\nof\nreasons",
			raw_body = "Because\nof\nreasons",
			created_at = "2026-01-03T00:00:00Z",
		})
		view.refresh(session, { quiet = true })
		helpers.wait_for(function()
			return helpers.find_row(vim.api.nvim_buf_get_lines(session.buf, 0, -1, false), "reasons") ~= nil
		end)
		assert.equals("Looks good", vim.api.nvim_get_current_line())
		assert.equals(4, vim.api.nvim_win_get_cursor(0)[2])
	end)

	it("puts the cursor on a comment, or on its thread, when opened with one", function()
		view.open("owner/repo", 7, {
			quiet = true,
			comment = { id = "PRRC_1", url = "https://x/PRRC_1" },
		})
		helpers.wait_for(function()
			return view.session() ~= nil and view.thread_at_cursor(view.session()) ~= nil
		end)
		assert.equals("T1", view.thread_at_cursor(view.session()).id)
		assert.is_false(view.goto_comment(view.session(), "nope"))
	end)

	it("opens the URL of a comment the buffer does not show", function()
		local opened
		local restore = helpers.stub(vim.ui, {
			open = function(url)
				opened = url
			end,
		})
		view.open("owner/repo", 7, { quiet = true, comment = { id = "nope", url = "https://x/nope" } })
		helpers.wait_for(function()
			return opened ~= nil
		end)
		restore()
		assert.equals("https://x/nope", opened)
	end)

	it("parses its buffer names", function()
		assert.same({ "owner/repo", 12 }, { view.parse_name("prs://owner/repo/12") })
		assert.is_nil(view.parse_name("prs://owner/repo/blob/abc/file.lua"))
	end)
end)
