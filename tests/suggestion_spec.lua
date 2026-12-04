local helpers = require("tests.helpers")
local markup = require("prs.markup")
local pr_api = require("prs.pr")
local render = require("prs.render")
local suggestion = require("prs.suggestion")

local HUNK = table.concat({
	"@@ -10,4 +10,5 @@ local M = {}",
	" local a = 1",
	"-local b = 1",
	"+local b = 2",
	"+local c = 3",
	"\\ No newline at end of file",
}, "\n")

describe("suggestion.commented_lines", function()
	it("takes the head-side lines that end the hunk", function()
		assert.same({ "local c = 3" }, suggestion.commented_lines(HUNK, 1))
		assert.same({ "local a = 1", "local b = 2", "local c = 3" }, suggestion.commented_lines(HUNK, 3))
		assert.same({ "local a = 1", "local b = 2", "local c = 3" }, suggestion.commented_lines(HUNK, 9))
	end)
end)

describe("suggestion.render", function()
	it("turns a suggestion block into a diff of the commented lines against it", function()
		local body, suggestions = suggestion.render("Use a constant:\n```suggestion\nlocal c = C\n```\nThanks", { "local c = 3" })
		assert.equals("Use a constant:\n```diff\n-local c = 3\n+local c = C\n```\nThanks", body)
		assert.same({ { row = 2, original = { "local c = 3" }, replacement = { "local c = C" } } }, suggestions)
	end)

	it("shows a suggestion that deletes the lines as only '-' lines", function()
		local body = suggestion.render("```suggestion\n```", { "a", "b" })
		assert.equals("```diff\n-a\n-b\n```", body)
	end)

	it("shows only the '+' lines when the commented lines are unknown", function()
		local body = suggestion.render("```suggestion\nnew\n```", nil)
		assert.equals("```diff\n+new\n```", body)
	end)

	it("keeps longer fences, so the suggestion can contain backticks", function()
		local body, suggestions = suggestion.render("````suggestion\n```lua\n```\n````", { "x" })
		assert.equals("````diff\n-x\n+```lua\n+```\n````", body)
		assert.same({ "```lua", "```" }, suggestions[1].replacement)
	end)

	it("leaves other code blocks and an unclosed suggestion alone", function()
		local text = "```lua\nx\n```\n```suggestion\ny"
		local body, suggestions = suggestion.render(text, { "z" })
		assert.equals(text, body)
		assert.is_nil(suggestions)
	end)
end)

describe("markup.clean", function()
	it("keeps code as written", function()
		local body = markup.clean("<b>Fix</b>\n```suggestion\n<div>  [x]: y</div>\n\n\n```\n<b>end</b>")
		assert.equals("**Fix**\n```suggestion\n<div>  [x]: y</div>\n\n\n```\n**end**", body)
	end)
end)

describe("suggested changes in the PR", function()
	local function thread(overrides)
		return vim.tbl_extend("force", {
			id = "S",
			path = "a.lua",
			line = 12,
			originalLine = 12,
			originalStartLine = 11,
			diffSide = "RIGHT",
			isResolved = false,
			comments = {
				nodes = {
					{
						id = "C1",
						author = { login = "copilot-pull-request-reviewer" },
						body = "Rename:\r\n```suggestion\r\nlocal b = 20\r\nlocal c = 30\r\n```",
						diffHunk = HUNK,
					},
					{ id = "C2", author = { login = "max" }, body = "ok" },
				},
			},
		}, overrides or {})
	end

	local function normalize(t)
		local raw = { number = 1, title = "", body = "", reviewThreads = { nodes = { t } } }
		return pr_api.normalize(raw, "owner/repo").threads[1]
	end

	it("shows the suggestion as a diff of the thread's lines, keeping the comment as written", function()
		local comment = normalize(thread()).comments[1]
		assert.equals("Rename:\n```diff\n-local b = 2\n-local c = 3\n+local b = 20\n+local c = 30\n```", comment.body)
		assert.equals("Rename:\n```suggestion\nlocal b = 20\nlocal c = 30\n```", comment.raw_body)
		assert.same({ "local b = 2", "local c = 3" }, comment.suggestions[1].original)
		assert.is_nil(normalize(thread()).comments[2].suggestions)
	end)

	it("doesn't guess the lines of a comment on the base side", function()
		local comment = normalize(thread({ diffSide = "LEFT" })).comments[1]
		assert.equals("Rename:\n```diff\n+local b = 20\n+local c = 30\n```", comment.body)
	end)

	it("labels the diff as a suggested change in the PR buffer", function()
		helpers.setup()
		local t = normalize(thread())
		local layout = render.layout(helpers.pr({ threads = { t } }))
		local row = helpers.find_row(layout.lines, "```diff", nil)
		-- The first "```diff" is the thread's hunk excerpt; the suggestion's comes after.
		local fence
		for i = row + 1, #layout.lines - 1 do
			if layout.lines[i + 1] == "```diff" then
				fence = i
				break
			end
		end
		assert.truthy(fence)
		local labelled = false
		for _, m in ipairs(layout.extmarks) do
			if m.line == fence and m.opts.virt_text_pos == "eol" then
				for _, chunk in ipairs(m.opts.virt_text) do
					labelled = labelled or chunk[1]:find("Suggested change", 1, true) ~= nil
				end
			end
		end
		assert.is_true(labelled)
	end)
end)
