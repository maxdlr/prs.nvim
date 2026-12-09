local helpers = require("tests.helpers")
local files = require("prs.files")
local context = require("prs.context")
local honcho = require("honcho")
local pr_api = require("prs.pr")
local gh = require("prs.gh")

describe("files.open", function()
	local restores, notified, tmp, pr, menu_opened, fetched

	local function stub(mod, fns)
		table.insert(restores, helpers.stub(mod, fns))
	end

	-- `git rev-parse HEAD --abbrev-ref HEAD` answers.
	local function on_commit(sha, branch)
		stub(gh, {
			git = function(_, _, cb)
				cb(sha .. "\n" .. branch .. "\n", nil)
			end,
		})
	end

	before_each(function()
		helpers.setup()
		restores, menu_opened, fetched = {}, nil, {}
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		pr = helpers.pr()

		tmp = vim.fn.tempname()
		vim.fn.mkdir(tmp .. "/src", "p")
		local lines = {}
		for i = 1, 30 do
			lines[i] = "line " .. i
		end
		vim.fn.writefile(lines, tmp .. "/src/a.lua")

		stub(context, {
			repo = function(cb)
				cb({ name = "Owner/Repo", root = tmp, url = "u" })
			end,
		})
		stub(honcho, {
			menu = function(title, items)
				menu_opened = { title = title, items = items }
			end,
		})
		stub(pr_api, {
			file_at = function(repo, ref, path, cb)
				table.insert(fetched, { repo = repo, ref = ref, path = path })
				cb("snap 1\nsnap 2\nsnap 3\n", nil)
			end,
			checkout = function(_, _, cwd, cb)
				table.insert(fetched, { checkout = cwd })
				cb(true, nil)
			end,
		})
	end)

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
		vim.cmd("silent! only")
		vim.cmd("silent! %bwipeout!")
		vim.fn.delete(tmp, "rf")
	end)

	local function current()
		return vim.api.nvim_buf_get_name(0), vim.api.nvim_win_get_cursor(0)[1]
	end

	it("opens the local file at the line when the PR's commit is checked out", function()
		on_commit(pr.head_oid, "detached")
		files.open(pr, "src/a.lua", 12)
		local name, line = current()
		assert.equals(vim.fn.resolve(tmp .. "/src/a.lua"), vim.fn.resolve(name))
		assert.equals(12, line)
		assert.is_nil(menu_opened)
	end)

	it("opens the local file when the PR's branch is checked out (even if behind)", function()
		on_commit("othersha", pr.head)
		files.open(pr, "src/a.lua", 40)
		local name, line = current()
		assert.matches("src/a.lua$", name)
		assert.equals(30, line) -- clamped to the file's end
	end)

	it("asks what to do when another branch is checked out", function()
		on_commit("othersha", "main")
		files.open(pr, "src/a.lua", 5)
		assert.truthy(menu_opened)
		assert.matches("isn't checked out %(on main%)", menu_opened.title)
		assert.same(
			{ "Checkout fix-login", "Open read-only snapshot", "Open the local file anyway" },
			vim.tbl_map(function(i)
				return i.label
			end, menu_opened.items)
		)
	end)

	it("checks out then opens the file", function()
		on_commit("othersha", "main")
		files.open(pr, "src/a.lua", 5)
		menu_opened.items[1].action()
		assert.equals(tmp, fetched[1].checkout)
		local name, line = current()
		assert.matches("src/a.lua$", name)
		assert.equals(5, line)
	end)

	it("opens a read-only snapshot at the PR head", function()
		on_commit("othersha", "main")
		files.open(pr, "src/a.lua", 2)
		menu_opened.items[2].action()
		assert.same({ repo = "owner/repo", ref = pr.head_oid, path = "src/a.lua" }, fetched[1])
		local name, line = current()
		assert.equals("prs://owner/repo/blob/abc123def456/src/a.lua", name)
		assert.equals(2, line)
		assert.same({ "snap 1", "snap 2", "snap 3" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
		assert.is_false(vim.bo.modifiable)
		assert.equals("lua", vim.bo.filetype)
	end)

	it("reuses an already open snapshot", function()
		files.open_snapshot(pr, "src/a.lua", 1)
		local buf = vim.api.nvim_get_current_buf()
		vim.cmd("enew")
		files.open_snapshot(pr, "src/a.lua", 3)
		assert.equals(buf, vim.api.nvim_get_current_buf())
		assert.equals(1, #fetched)
		assert.equals(3, vim.api.nvim_win_get_cursor(0)[1])
	end)

	it("uses a snapshot outside a clone of the PR's repo", function()
		restores[#restores + 1] = helpers.stub(context, {
			repo = function(cb)
				cb({ name = "other/repo", root = tmp })
			end,
		})
		files.open(pr, "src/a.lua", 1)
		assert.is_nil(menu_opened)
		assert.equals(pr.head_oid, fetched[1].ref)
	end)

	it("shows deleted files from the base branch", function()
		files.open(pr, "gone.lua", 1, { deleted = true })
		assert.equals("main", fetched[1].ref)
	end)

	it("warns when the file isn't in the working tree", function()
		on_commit(pr.head_oid, pr.head)
		files.open(pr, "src/missing.lua", 1)
		assert.matches("doesn't exist", notified[#notified].message)
	end)

	it("opens a thread at its line, warning when outdated", function()
		on_commit(pr.head_oid, pr.head)
		local thread = vim.deepcopy(pr.threads[1])
		thread.line = nil
		thread.original_line = 7
		thread.is_outdated = true
		files.open_thread(pr, thread)
		assert.equals(7, select(2, current()))
		assert.matches("changed since", notified[1].message)
	end)

	describe("from a PR buffer", function()
		local pr_win, pr_buf

		before_each(function()
			pr_buf = vim.api.nvim_create_buf(true, true)
			vim.api.nvim_set_current_buf(pr_buf)
			pr_win = vim.api.nvim_get_current_win()
			stub(require("prs.view"), {
				session = function(buf)
					return buf == pr_buf and {} or nil
				end,
			})
			on_commit(pr.head_oid, pr.head)
		end)

		local function wins()
			return vim.api.nvim_tabpage_list_wins(0)
		end

		it("opens the file in a split to its right, leaving the PR in its window", function()
			files.open(pr, "src/a.lua", 12)
			assert.equals(2, #wins())
			assert.equals(pr_buf, vim.api.nvim_win_get_buf(pr_win))
			assert.is_true(vim.fn.win_screenpos(0)[2] > vim.fn.win_screenpos(pr_win)[2])
			assert.matches("src/a.lua$", (current()))
			assert.equals(12, select(2, current()))
		end)

		it("reuses a window already showing a file instead of adding splits", function()
			files.open(pr, "src/a.lua", 12)
			vim.api.nvim_set_current_win(pr_win)
			files.open_snapshot(pr, "src/a.lua", 2)
			assert.equals(2, #wins())
			assert.equals(pr_buf, vim.api.nvim_win_get_buf(pr_win))
			assert.matches("/blob/", (current()))
			vim.api.nvim_set_current_win(pr_win)
			files.open(pr, "src/a.lua", 3)
			assert.equals(2, #wins())
		end)

		it("leaves no placeholder buffer behind", function()
			local before = #vim.api.nvim_list_bufs()
			files.open(pr, "src/a.lua", 1)
			assert.equals(before + 1, #vim.api.nvim_list_bufs())
		end)
	end)

	it("opens in the current window outside a PR buffer", function()
		on_commit(pr.head_oid, pr.head)
		files.open(pr, "src/a.lua", 1)
		assert.equals(1, #vim.api.nvim_tabpage_list_wins(0))
	end)

	it("refuses to check out a PR of another repo", function()
		restores[#restores + 1] = helpers.stub(context, {
			repo = function(cb)
				cb({ name = "someone/else", root = "/tmp" })
			end,
		})
		files.checkout(pr)
		assert.matches("isn't a clone of owner/repo", notified[#notified].message)
	end)
end)
