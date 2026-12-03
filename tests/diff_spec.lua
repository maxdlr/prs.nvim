local diff = require("prs.diff")
local helpers = require("tests.helpers")
local pr_api = require("prs.pr")

local SAMPLE = table.concat({
	"diff --git a/src/a.lua b/src/a.lua",
	"index 111..222 100644",
	"--- a/src/a.lua",
	"+++ b/src/a.lua",
	"@@ -10,3 +10,4 @@ local function f()",
	" local a = 1",
	"+local b = 2",
	" local c = 3",
	"-local d = 4",
	"+local d = 5",
	"@@ -40,2 +41,0 @@",
	"-gone()",
	"-gone_too()",
	"diff --git a/new.txt b/new.txt",
	"new file mode 100644",
	"index 000..333",
	"--- /dev/null",
	"+++ b/new.txt",
	"@@ -0,0 +1,2 @@",
	"+hello",
	"+world",
	"\\ No newline at end of file",
	"diff --git a/old.txt b/old.txt",
	"deleted file mode 100644",
	"--- a/old.txt",
	"+++ /dev/null",
	"@@ -1,2 +0,0 @@",
	"-bye",
	"--- not a header, a deleted line",
	"diff --git a/img.png b/img.png",
	"index 444..555 100644",
	"Binary files a/img.png and b/img.png differ",
	"diff --git a/from.lua b/to.lua",
	"similarity index 100%",
	"rename from from.lua",
	"rename to to.lua",
	"",
}, "\n")

describe("diff.parse", function()
	local hunks = diff.parse(SAMPLE)

	it("splits files into hunks, in order", function()
		local files = vim.tbl_map(function(h)
			return h.file
		end, hunks)
		assert.same({ "src/a.lua", "src/a.lua", "new.txt", "old.txt", "img.png", "to.lua" }, files)
	end)

	it("reads hunk ranges and counts changes", function()
		local h = hunks[1]
		assert.equals("modified", h.status)
		assert.equals(10, h.new_start)
		assert.equals(4, h.new_count)
		assert.equals(2, h.adds)
		assert.equals(1, h.dels)
		assert.equals(6, #h.lines) -- header + 5 body lines
	end)

	it("points at the first changed line on the head side", function()
		assert.equals(11, hunks[1].line)
		-- Deletions only: where the lines used to be, on the head side.
		assert.equals(41, hunks[2].line)
		assert.equals(1, hunks[3].line)
	end)

	it("detects added, deleted, binary and renamed files", function()
		assert.equals("added", hunks[3].status)
		assert.equals("deleted", hunks[4].status)
		assert.equals(1, hunks[4].line) -- old-side line for deleted files
		assert.equals("modified", hunks[5].status)
		assert.same({ "(binary file)" }, hunks[5].lines)
		assert.equals("renamed", hunks[6].status)
		assert.equals("from.lua", hunks[6].old_path)
	end)

	it("keeps '--- ' lines inside a hunk as deletions", function()
		assert.equals(2, hunks[4].dels)
		assert.equals("--- not a header, a deleted line", hunks[4].lines[3])
	end)

	it("keeps '\\ No newline' markers without counting them", function()
		assert.equals(2, hunks[3].adds)
		assert.equals("\\ No newline at end of file", hunks[3].lines[#hunks[3].lines])
	end)
end)

describe("diff.threads_in", function()
	it("matches threads by path and head-side line range", function()
		local hunks = diff.parse(SAMPLE)
		local pr = helpers.pr()
		local found = diff.threads_in(hunks[1], pr.threads)
		assert.equals(1, #found)
		assert.equals("T1", found[1].id)
		assert.equals(0, #diff.threads_in(hunks[3], pr.threads))
	end)

	it("uses the base-side range for LEFT threads and skips outdated ones", function()
		local hunks = diff.parse(SAMPLE)
		local threads = {
			{ id = "L", path = "src/a.lua", line = 41, diff_side = "LEFT", comments = {} },
			{ id = "O", path = "src/a.lua", line = nil, original_line = 11, diff_side = "RIGHT", comments = {} },
		}
		assert.same({ "L" }, vim.tbl_map(function(t)
			return t.id
		end, diff.threads_in(hunks[2], threads)))
		assert.equals(0, #diff.threads_in(hunks[1], { threads[2] }))
	end)
end)

describe("diff.web_url", function()
	it("anchors the file and line in the Files tab", function()
		local url = diff.web_url(helpers.pr(), { file = "src/a.lua", line = 11 })
		assert.equals("https://github.com/owner/repo/pull/7/files#diff-" .. vim.fn.sha256("src/a.lua") .. "R11", url)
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
		table.insert(restores, helpers.stub(require("prs.files"), {
			open = function(_, path, line, opts)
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
		assert.is_nil(helpers.find_row(preview, require("prs.style").ICONS.copilot))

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
		assert.truthy(vim.endswith(preview[row + 1], " · " .. require("prs.style").ICONS.copilot .. " Medium"))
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
