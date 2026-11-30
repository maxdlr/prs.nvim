local diff = require("prs.diff")
local helpers = require("tests.helpers")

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
