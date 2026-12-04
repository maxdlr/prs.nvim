-- Real keystrokes: the insert-mode gating and guard mappings are out of the API's reach.
local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local view = require("prs.view")
local regions = require("prs.regions")

-- feedkeys "x" runs the keys without returning to the main loop, so TextChanged never
-- fires on its own: fire it like the loop would once typing stops.
local function keys(str)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(str, true, false, true), "xt", false)
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
end

describe("PR buffer keystrokes", function()
	local session, updates, restore_api, notified, restore_notify, server

	local function lines()
		return vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
	end
	local function row_of(text)
		return helpers.find_row(lines(), text)
	end
	local function text(field)
		for _, r in ipairs(session.regions) do
			if r.field == field then
				return regions.text(session.buf, r)
			end
		end
	end
	local function cursor(row, col)
		vim.api.nvim_win_set_cursor(0, { row + 1, col })
		vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
	end
	local function warnings()
		return vim.tbl_filter(function(n)
			return n.level >= vim.log.levels.WARN
		end, notified)
	end

	local function open()
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
	end

	before_each(function()
		helpers.setup()
		notified, restore_notify = helpers.capture_notifications()
		updates = {}
		server = helpers.pr()
		restore_api = helpers.stub(pr_api, {
			fetch = function(_, _, cb)
				cb(vim.deepcopy(server), nil)
			end,
			update = function(_, _, fields, callback)
				table.insert(updates, fields)
				server = vim.tbl_extend("force", server, fields)
				if callback then
					vim.schedule(function()
						callback(true, nil)
					end)
					return
				end
				return true, nil
			end,
		})
		open()
	end)

	after_each(function()
		vim.cmd("stopinsert")
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		restore_api()
		restore_notify()
	end)

	it("types into the description and autosaves it", function()
		cursor(row_of("Line 1"), 0)
		keys("A more<Esc>")
		assert.equals("Line 1 more\nLine 2", text("body"))
		assert.is_true(helpers.wait_for(function()
			return #updates == 1
		end))
		assert.same({ body = "Line 1 more\nLine 2" }, updates[1])
	end)

	it("waits for insert mode to end before autosaving", function()
		-- Real insert mode can't be held across vim.wait headlessly: the mode is stubbed.
		local restore_mode = helpers.stub(vim.api, {
			nvim_get_mode = function()
				return { mode = "i", blocking = false }
			end,
		})
		local row = row_of("Line 1")
		cursor(row, 0)
		vim.api.nvim_buf_set_text(session.buf, row, 6, row, 6, { " more" })
		vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 })
		vim.wait(100)
		restore_mode()
		assert.equals(0, #updates)

		vim.api.nvim_exec_autocmds("InsertLeave", { buffer = 0 })
		assert.is_true(helpers.wait_for(function()
			return #updates == 1
		end))
		assert.same({ body = "Line 1 more\nLine 2" }, updates[1])
	end)

	it("adds description lines with o and <CR>", function()
		cursor(row_of("Line 2"), 0)
		keys("oLine 3<CR>Line 4<Esc>")
		assert.equals("Line 1\nLine 2\nLine 3\nLine 4", text("body"))
		assert.equals("", lines()[row_of("Line 4") + 2])
		assert.truthy(row_of("## Review threads"))
		assert.same({}, warnings())
	end)

	it("adds a line above the description's first line with O", function()
		cursor(row_of("Line 1"), 0)
		keys("OLine 0<Esc>")
		assert.equals("Line 0\nLine 1\nLine 2", text("body"))
		assert.equals("## Description", lines()[row_of("Line 0") - 1])
	end)

	it("pastes a line below the description's last line into it (yyp)", function()
		cursor(row_of("Line 2"), 0)
		keys("yyp")
		assert.equals("Line 1\nLine 2\nLine 2", text("body"))
	end)

	it("deletes the description's last line cleanly with dd", function()
		cursor(row_of("Line 2"), 0)
		keys("dd")
		vim.wait(30)
		assert.same({}, warnings())
		assert.equals("Line 1", text("body"))
		assert.truthy(row_of("## Review threads"))
	end)

	it("edits the title with change operators", function()
		cursor(0, 2)
		keys("ciwRepair<Esc>")
		assert.equals("Repair login", text("title"))
		assert.equals("# Repair login", lines()[1])
	end)

	it("keeps the title on one line (o, O, <CR>)", function()
		cursor(0, 4)
		keys("o")
		keys("O")
		keys("A<CR>!<Esc>")
		assert.equals("# Fix login!", lines()[1])
		assert.equals("", lines()[2])
		assert.equals("Fix login!", text("title"))
	end)

	it("refuses typing on read-only lines", function()
		local url_row = row_of("https://github.com/owner/repo/pull/7")
		cursor(url_row, 0)
		pcall(keys, "ixyz<Esc>")
		assert.equals("https://github.com/owner/repo/pull/7", lines()[url_row + 1])
	end)

	it("reverts a deletion that crosses into read-only text, keeping field edits", function()
		cursor(0, 2)
		keys("ciwBetter<Esc>")
		cursor(row_of("Line 1"), 0)
		keys("dG")
		helpers.wait_for(function()
			return row_of("## Review threads") ~= nil
		end)
		assert.truthy(row_of("## Review threads"))
		assert.equals("# Better login", lines()[1])
		assert.truthy(#warnings() > 0)
	end)

	it("blocks <BS> at the description's start instead of joining read-only text", function()
		cursor(row_of("Line 1"), 0)
		keys("i<BS><BS><Esc>")
		assert.equals("Line 1\nLine 2", text("body"))
		assert.equals("", lines()[row_of("Line 1")])
	end)

	it("undo of an edit is itself saved", function()
		cursor(0, 2)
		keys("ciwRepair<Esc>")
		vim.cmd("write")
		keys("u")
		assert.equals("Fix login", text("title"))
		vim.cmd("write")
		helpers.wait_for(function()
			return #updates == 2
		end)
		assert.same({ title = "Fix login" }, updates[#updates])
	end)

	it("shows the save state at the end of the title line", function()
		local function status()
			local marks = vim.api.nvim_buf_get_extmarks(
				session.buf,
				require("prs.autosave").STATUS_NS,
				0,
				-1,
				{ details = true }
			)
			return marks[1] and marks[1][4].virt_text[1][1]
		end
		cursor(0, 2)
		keys("ciwX<Esc>")
		assert.matches("unsaved", status())
		helpers.wait_for(function()
			return (status() or ""):match("saved") and not status():match("unsaved")
		end)
		assert.matches("✓ saved", status())
	end)

	it("opens the URL under the cursor with go", function()
		local opened
		local restore = helpers.stub(vim.ui, {
			open = function(url)
				opened = url
			end,
		})
		cursor(row_of("https://github.com/owner/repo/pull/7"), 5)
		keys("go")
		restore()
		assert.equals("https://github.com/owner/repo/pull/7", opened)
	end)

	it("opens a table cell's link with go, its URL not being in the text", function()
		server.comments = {
			{
				author = "vercel",
				created_at = "2026-01-02T00:00:00Z",
				body = "| Deployment |\n| --- |\n| [Ready](https://vercel.com/d) |",
			},
		}
		view.refresh(session, { quiet = true })
		helpers.wait_for(function()
			return row_of("│ Ready") ~= nil
		end)
		local opened
		local restore = helpers.stub(vim.ui, {
			open = function(url)
				opened = url
			end,
		})
		cursor(row_of("│ Ready"), #"│ R")
		keys("go")
		restore()
		assert.equals("https://vercel.com/d", opened)
	end)

	it("opens a thread's file with gf, and keeps gf elsewhere", function()
		local files = require("prs.files")
		local opened
		local restore = helpers.stub(files, {
			open_thread = function(_, thread)
				opened = thread.id
			end,
		})
		cursor(row_of("### `src/a.lua:12`") + 1, 0)
		keys("gf")
		helpers.wait_for(function()
			return opened ~= nil
		end)
		restore()
		assert.equals("T1", opened)
	end)

	it("puts the cursor at a field's end, editable, from focus_field", function()
		view.focus_field(session, "body")
		vim.wait(20)
		vim.cmd("stopinsert")
		assert.equals(row_of("Line 2") + 1, vim.api.nvim_win_get_cursor(0)[1])
		assert.is_true(vim.bo[session.buf].modifiable)
	end)

	it("saves pending edits when the buffer is deleted", function()
		require("prs.config").options.autosave.enabled = false
		cursor(0, 2)
		keys("ciwGone<Esc>")
		vim.api.nvim_buf_delete(session.buf, { force = true })
		assert.same({ title = "Gone login" }, updates[#updates])
	end)
end)
