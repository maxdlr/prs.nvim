-- Where <CR> in the diff picker (and `gf` on a thread) lands.
local helpers = require("tests.helpers")
local diff = require("prs.diff")
local context = require("prs.context")
local menu = require("prs.menu")
local pr_api = require("prs.pr")
local gh = require("prs.gh")

describe("diff.open_file", function()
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
		stub(menu, {
			open = function(title, items)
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
		vim.cmd("silent! %bwipeout!")
		vim.fn.delete(tmp, "rf")
	end)

	local function current()
		return vim.api.nvim_buf_get_name(0), vim.api.nvim_win_get_cursor(0)[1]
	end

	it("opens the local file at the line when the PR's commit is checked out", function()
		on_commit(pr.head_oid, "detached")
		diff.open_file(pr, "src/a.lua", 12)
		local name, line = current()
		assert.equals(vim.fn.resolve(tmp .. "/src/a.lua"), vim.fn.resolve(name))
		assert.equals(12, line)
		assert.is_nil(menu_opened)
	end)

	it("opens the local file when the PR's branch is checked out (even if behind)", function()
		on_commit("othersha", pr.head)
		diff.open_file(pr, "src/a.lua", 40)
		local name, line = current()
		assert.matches("src/a.lua$", name)
		assert.equals(30, line) -- clamped to the file's end
	end)

	it("asks what to do when another branch is checked out", function()
		on_commit("othersha", "main")
		diff.open_file(pr, "src/a.lua", 5)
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
		diff.open_file(pr, "src/a.lua", 5)
		menu_opened.items[1].action()
		assert.equals(tmp, fetched[1].checkout)
		local name, line = current()
		assert.matches("src/a.lua$", name)
		assert.equals(5, line)
	end)

	it("opens a read-only snapshot at the PR head", function()
		on_commit("othersha", "main")
		diff.open_file(pr, "src/a.lua", 2)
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
		diff.open_snapshot(pr, "src/a.lua", 1)
		local buf = vim.api.nvim_get_current_buf()
		vim.cmd("enew")
		diff.open_snapshot(pr, "src/a.lua", 3)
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
		diff.open_file(pr, "src/a.lua", 1)
		assert.is_nil(menu_opened)
		assert.equals(pr.head_oid, fetched[1].ref)
	end)

	it("shows deleted files from the base branch", function()
		diff.open_file(pr, "gone.lua", 1, { deleted = true })
		assert.equals("main", fetched[1].ref)
	end)

	it("warns when the file isn't in the working tree", function()
		on_commit(pr.head_oid, pr.head)
		diff.open_file(pr, "src/missing.lua", 1)
		assert.matches("doesn't exist", notified[#notified].message)
	end)

	it("opens a thread at its line, warning when outdated", function()
		on_commit(pr.head_oid, pr.head)
		local thread = vim.deepcopy(pr.threads[1])
		thread.line = nil
		thread.original_line = 7
		thread.is_outdated = true
		diff.open_thread(pr, thread)
		assert.equals(7, select(2, current()))
		assert.matches("changed since", notified[1].message)
	end)
end)

describe("diff.pick", function()
	local restores, notified, shown

	before_each(function()
		restores, shown = {}, nil
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		table.insert(restores, helpers.stub(diff, {
			show = function(pr, hunks)
				shown = { pr = pr, hunks = hunks }
			end,
		}))
	end)

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	local DIFF = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"

	it("fetches the diff and the PR, then shows the hunks", function()
		table.insert(restores, helpers.stub(pr_api, {
			diff = function(_, _, cb)
				vim.schedule(function()
					cb(DIFF, nil)
				end)
			end,
			fetch = function(_, _, cb)
				cb(helpers.pr(), nil)
			end,
		}))
		diff.pick("owner/repo", 7)
		helpers.wait_for(function()
			return shown ~= nil
		end)
		assert.equals(1, #shown.hunks)
		assert.equals(7, shown.pr.number)
	end)

	it("reuses a loaded PR", function()
		local fetches = 0
		table.insert(restores, helpers.stub(pr_api, {
			diff = function(_, _, cb)
				cb(DIFF, nil)
			end,
			fetch = function()
				fetches = fetches + 1
			end,
		}))
		diff.pick("owner/repo", 7, helpers.pr())
		assert.equals(0, fetches)
		assert.truthy(shown)
	end)

	it("reports one error when both requests fail", function()
		table.insert(restores, helpers.stub(pr_api, {
			diff = function(_, _, cb)
				cb(nil, { category = "gh pr", message = "boom" })
			end,
			fetch = function(_, _, cb)
				cb(nil, { category = "gh api", message = "boom too" })
			end,
		}))
		diff.pick("owner/repo", 7)
		local errors = vim.tbl_filter(function(n)
			return n.level == vim.log.levels.ERROR
		end, notified)
		assert.equals(1, #errors)
		assert.is_nil(shown)
	end)

	it("says when there's nothing to show", function()
		table.insert(restores, helpers.stub(pr_api, {
			diff = function(_, _, cb)
				cb("", nil)
			end,
		}))
		diff.pick("owner/repo", 7, helpers.pr())
		assert.is_nil(shown)
		assert.matches("no changes", notified[#notified].message)
	end)
end)

describe("diff picker", function()
	local restores

	before_each(function()
		helpers.snacks()
		restores = {}
	end)

	after_each(function()
		helpers.close_pickers()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	local DIFF = table.concat({
		"diff --git a/src/a.lua b/src/a.lua",
		"--- a/src/a.lua",
		"+++ b/src/a.lua",
		"@@ -10,3 +10,4 @@",
		" local a = 1",
		"+local b = 2",
		"diff --git a/README.md b/README.md",
		"--- a/README.md",
		"+++ b/README.md",
		"@@ -1 +1 @@",
		"-old",
		"+new docs",
		"",
	}, "\n")

	it("lists hunks with thread counts, previews them, and opens on <CR>", function()
		local pr = helpers.pr()
		local opened
		table.insert(restores, helpers.stub(diff, {
			open_file = function(_, path, line, opts)
				opened = { path = path, line = line, opts = opts }
			end,
		}))
		diff.show(pr, diff.parse(DIFF))
		local picker = helpers.picker(2)
		assert.truthy(picker)

		local first = picker:items()[1]
		assert.equals(1, #first.threads)
		local text = table.concat(vim.tbl_map(function(c)
			return c[1]
		end, picker.opts.format(first, picker)))
		assert.equals("M src/a.lua:11  +1  💬 1", text)

		helpers.pick_item(picker, function(i)
			return i.hunk.file
		end, "src/a.lua")
		helpers.wait_for(function()
			return picker.preview.item ~= nil
		end)
		local preview = vim.api.nvim_buf_get_lines(picker.preview.win.buf, 0, -1, false)
		assert.equals("@@ -10,3 +10,4 @@", preview[1])
		assert.truthy(helpers.find_row(preview, "┃   Why b?"))
		assert.is_nil(helpers.find_row(preview, require("prs.render").COPILOT_ICON))

		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return opened ~= nil
		end)
		assert.same({ path = "src/a.lua", line = 11, opts = { deleted = false } }, opened)
	end)

	it("flags Copilot comments in the preview with their severity", function()
		local pr = helpers.pr()
		pr.threads[1].comments[1].author = "copilot-pull-request-reviewer"
		pr.threads[1].comments[1].severity = "medium"
		diff.show(pr, diff.parse(DIFF))
		local picker = helpers.picker(2)
		helpers.pick_item(picker, function(i)
			return i.hunk.file
		end, "src/a.lua")
		helpers.wait_for(function()
			return picker.preview.item ~= nil
		end)
		local preview = vim.api.nvim_buf_get_lines(picker.preview.win.buf, 0, -1, false)
		local row = helpers.find_row(preview, "┃ @copilot-pull-request-reviewer · ")
		assert.truthy(row)
		assert.truthy(vim.endswith(preview[row + 1], " · " .. require("prs.render").COPILOT_ICON .. " Medium"))
	end)

	it("filters by path, or by content with --", function()
		diff.show(helpers.pr(), diff.parse(DIFF))
		local picker = helpers.picker(2)
		-- Matching is async: wait for the list to settle on `count` items.
		local function visible(query, count)
			-- input:set() only fills the prompt; typing would also run the matcher.
			picker.input:set(query)
			picker:find({ refresh = false })
			helpers.wait_for(function()
				return #picker:items() == count
			end, 2000)
			return vim.tbl_map(function(i)
				return i.hunk.file
			end, picker:items())
		end
		assert.same({ "README.md" }, visible("readme", 1))
		assert.same({ "src/a.lua", "README.md" }, visible("", 2))
		assert.same({ "README.md" }, visible("--new docs", 1))
		assert.same({ "src/a.lua" }, visible("--local b", 1))
	end)

	it("copies the path and opens the browser from the picker", function()
		local pr = helpers.pr()
		diff.show(pr, diff.parse(DIFF))
		local picker = helpers.picker(2)
		local url, copied
		table.insert(restores, helpers.stub(vim.ui, {
			open = function(u)
				url = u
			end,
		}))
		-- Never touch the real clipboard.
		table.insert(restores, helpers.stub(vim.fn, {
			setreg = function(reg, value)
				copied = { reg, value }
			end,
		}))
		helpers.picker_action(picker, "prs_copy_path")
		assert.same({ "+", "src/a.lua" }, copied)
		helpers.picker_action(picker, "prs_browser")
		assert.matches("/files#diff%-%x+R11$", url)
	end)
end)
