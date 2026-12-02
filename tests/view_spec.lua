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
			fetch = function(_, _, callback)
				vim.schedule(function()
					callback(vim.deepcopy(current_pr), nil)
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

	it("saves right away on :w", function()
		local session = open()
		set_field(session, "title", { "Now" })
		vim.api.nvim_buf_call(session.buf, function()
			vim.cmd("write")
		end)
		assert.same({ title = "Now" }, updates[1].fields)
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
		-- Saved before reloading, and still there after.
		assert.same({ body = "Unsaved" }, updates[1].fields)
		assert.equals("Unsaved", regions.text(session.buf, region(session, "body")))
	end)

	it("reuses the buffer for the same PR", function()
		local session = open()
		open()
		assert.equals(session.buf, view.session().buf)
		assert.same({ repo = "owner/repo", number = 7 }, view.last_viewed())
	end)

	it("parses its buffer names", function()
		assert.same({ "owner/repo", 12 }, { view.parse_name("prs://owner/repo/12") })
		assert.is_nil(view.parse_name("prs://owner/repo/blob/abc/file.lua"))
	end)
end)
