local render = require("prs.render")
local helpers = require("tests.helpers")

describe("render.layout", function()
	before_each(function()
		helpers.setup()
	end)

	it("puts the title on the first line as an editable region", function()
		local layout = render.layout(helpers.pr(), { editable = true })
		assert.equals("# Fix login", layout.lines[1])
		local title = layout.regions[1]
		assert.equals("title", title.field)
		assert.equals(2, title.start_col)
		assert.equals(#"# Fix login", title.end_col)
		assert.is_true(title.single_line)
	end)

	it("makes the description an editable block", function()
		local layout = render.layout(helpers.pr(), { editable = true })
		local body = layout.regions[2]
		assert.equals("body", body.field)
		assert.equals("Line 1", layout.lines[body.start_row + 1])
		assert.equals("Line 2", layout.lines[body.end_row + 1])
		assert.equals("Line 1\nLine 2", body.baseline)
	end)

	it("renders an empty description as an empty region", function()
		local layout = render.layout(helpers.pr({ body = "" }), { editable = true })
		local body = layout.regions[2]
		assert.equals(body.start_row, body.end_row)
		assert.equals(0, body.end_col)
	end)

	it("uses unsaved values over the PR's", function()
		local layout = render.layout(helpers.pr(), { editable = true, values = { title = "Draft title" } })
		assert.equals("# Draft title", layout.lines[1])
		assert.equals("Fix login", layout.regions[1].baseline)
	end)

	it("shows metadata as text", function()
		local lines = render.layout(helpers.pr()).lines
		assert.truthy(helpers.find_row(lines, "#7  main ← fix-login  @max"))
		assert.truthy(helpers.find_row(lines, "Assignees  @max"))
		local reviewers = helpers.find_row(lines, "Reviewers  ✓ @alice  ○ @bob")
		assert.truthy(reviewers)
		assert.truthy(vim.startswith(
			lines[reviewers + 2],
			"Comments   3 comments   ○ 1 open   ✓ 1 resolved   @alice 2  @bob 1   last @alice "
		))
		assert.truthy(helpers.find_row(lines, "Checks     ✓ 1  ✗ 1   ✓ no conflicts   ○ review required"))
		assert.truthy(helpers.find_row(lines, "https://github.com/owner/repo/pull/7"))
	end)

	it("shows every thread with its hunk and comments", function()
		local layout = render.layout(helpers.pr())
		local lines = layout.lines
		assert.truthy(helpers.find_row(lines, "## Review threads"))
		local open = helpers.find_row(lines, "### `src/a.lua:12`")
		assert.truthy(open)
		assert.equals("```diff", lines[open + 2])
		assert.truthy(helpers.find_row(lines, "Why b?"))
		assert.truthy(helpers.find_row(lines, "### `src/b.lua:3`"))
		assert.truthy(helpers.find_row(lines, "Done"))

		local thread_sections = vim.tbl_filter(function(s)
			return s.kind == "thread"
		end, layout.sections)
		assert.equals(2, #thread_sections)
		assert.equals(open, thread_sections[1].row)
	end)

	it("lists the conversation", function()
		local lines = render.layout(helpers.pr()).lines
		assert.truthy(helpers.find_row(lines, "## Conversation  1"))
		assert.truthy(helpers.find_row(lines, "@alice  ✓ approved"))
		assert.truthy(helpers.find_row(lines, "Looks good"))
	end)

	it("makes each comment its own section starting at its author, the thread's carrying the thread", function()
		local layout = render.layout(helpers.pr())
		local comments = vim.tbl_filter(function(s)
			return s.kind == "comment"
		end, layout.sections)
		assert.same({ "PRRC_1", "PRRC_2", "PRR_1" }, vim.tbl_map(function(s)
			return s.comment.id
		end, comments))
		assert.equals("T1", comments[1].thread.id)
		assert.equals(helpers.find_row(layout.lines, "@alice ·"), comments[1].row)
		assert.is_nil(comments[3].thread)
		assert.equals(helpers.find_row(layout.lines, "@alice  ✓ approved"), comments[3].row)
	end)

	it("leaves threads and conversation out of the preview", function()
		local lines = render.layout(helpers.pr(), { preview = true }).lines
		assert.is_nil(helpers.find_row(lines, "## Review threads"))
		assert.is_nil(helpers.find_row(lines, "## Conversation"))
	end)
end)

describe("the Comments row", function()
	before_each(function()
		helpers.setup()
	end)

	local function text(pr)
		return table.concat(vim.tbl_map(function(c)
			return c[1]
		end, render.comments_chunks(pr)))
	end

	local function comment(author, at, body)
		return { author = author, created_at = at, body = body or "x" }
	end

	it("counts written comments only, flags outdated open threads, and caps the authors", function()
		local pr = helpers.pr({
			comments = {
				comment("alice", "2026-01-01T00:00:00Z"),
				comment("dan", "2026-01-05T00:00:00Z"),
				comment("erin", "2026-01-01T00:00:00Z"),
				-- A bare approval: a verdict, not a comment.
				comment("frank", "2026-01-09T00:00:00Z", ""),
			},
		})
		pr.threads[1].is_outdated = true
		pr.threads[2].is_outdated = true
		local stats = require("prs.pr").comment_stats(pr)
		assert.same({ total = 5, open = 1, outdated = 1, resolved = 1 }, {
			total = stats.total,
			open = stats.open,
			outdated = stats.outdated,
			resolved = stats.resolved,
		})
		assert.equals("dan", stats.last.author)
		assert.matches("^5 comments   ○ 1 open %(1 outdated%)   ✓ 1 resolved   @alice 2  @bob 1  @dan 1  %+1   last @dan ", text(pr))
	end)

	it("is a dash when nobody commented", function()
		assert.equals("—", text(helpers.pr({ comments = {}, threads = {} })))
	end)
end)

describe("render helpers", function()
	it("keeps the last lines of a hunk, without its header", function()
		assert.same({ "b", "c" }, render.hunk_tail("@@ -1 +1 @@\na\nb\nc\n", 2))
		assert.same({ "a" }, render.hunk_tail("@@ -1 +1 @@\na", 5))
	end)

	it("formats thread locations", function()
		assert.equals("a.lua:3", render.thread_location({ path = "a.lua", line = 3 }))
		assert.equals("a.lua:1-3", render.thread_location({ path = "a.lua", line = 3, start_line = 1 }))
		assert.equals("a.lua:9", render.thread_location({ path = "a.lua", original_line = 9 }))
	end)

	it("names the draft state", function()
		assert.equals("DRAFT", require("prs.style").pr_state(helpers.pr({ is_draft = true })))
		assert.equals("MERGED", require("prs.style").pr_state(helpers.pr({ state = "MERGED" })))
	end)
end)
