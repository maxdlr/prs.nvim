local helpers = require("tests.helpers")
local markup = require("prs.markup")
local pr_api = require("prs.pr")
local render = require("prs.render")
local suggestion = require("prs.suggestion")
local LABEL = require("prs.style").SUGGESTION.text

local HUNK = table.concat({
	"@@ -10,4 +10,5 @@ local M = {}",
	" local a = 1",
	"-local b = 1",
	"+local b = 2",
	"+local c = 3",
	"\\ No newline at end of file",
}, "\n")

describe("suggestion.commented_lines", function()
	it("takes the head-side lines that end the hunk, and the ones above as context", function()
		assert.same({ original = { "local c = 3" }, context = { "local a = 1", "local b = 2" } }, suggestion.commented_lines(HUNK, 1))
		assert.same({ original = { "local b = 2", "local c = 3" }, context = { "local a = 1" } }, suggestion.commented_lines(HUNK, 2))
		assert.same({ original = { "local a = 1", "local b = 2", "local c = 3" }, context = {} }, suggestion.commented_lines(HUNK, 9))
	end)
end)

describe("suggestion.render", function()
	it("turns a suggestion block into a diff of the commented lines against it", function()
		local commented = { original = { "local c = 3" }, context = { "local b = 2" } }
		local body, suggestions = suggestion.render("Use a constant:\n```suggestion\nlocal c = C\n```\nThanks", commented)
		assert.equals("Use a constant:\n" .. LABEL .. "\n```diff\n-local c = 3\n+local c = C\n```\nThanks", body)
		assert.same({
			{ row = 2, original = { "local c = 3" }, context = { "local b = 2" }, replacement = { "local c = C" } },
		}, suggestions)
	end)

	it("shows a suggestion that deletes the lines as only '-' lines", function()
		local body = suggestion.render("```suggestion\n```", { original = { "a", "b" }, context = {} })
		assert.equals(LABEL .. "\n```diff\n-a\n-b\n```", body)
	end)

	it("shows only the '+' lines when the commented lines are unknown", function()
		local body = suggestion.render("```suggestion\nnew\n```", nil)
		assert.equals(LABEL .. "\n```diff\n+new\n```", body)
	end)

	it("keeps longer fences, so the suggestion can contain backticks", function()
		local body, suggestions = suggestion.render("````suggestion\n```lua\n```\n````", { original = { "x" }, context = {} })
		assert.equals(LABEL .. "\n````diff\n-x\n+```lua\n+```\n````", body)
		assert.same({ "```lua", "```" }, suggestions[1].replacement)
	end)

	it("leaves other code blocks and an unclosed suggestion alone", function()
		local text = "```lua\nx\n```\n```suggestion\ny"
		local body, suggestions = suggestion.render(text, { original = { "z" }, context = {} })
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
		assert.equals("Rename:\n" .. LABEL .. "\n```diff\n-local b = 2\n-local c = 3\n+local b = 20\n+local c = 30\n```", comment.body)
		assert.equals("Rename:\n```suggestion\nlocal b = 20\nlocal c = 30\n```", comment.raw_body)
		assert.same({ "local b = 2", "local c = 3" }, comment.suggestions[1].original)
		assert.is_nil(normalize(thread()).comments[2].suggestions)
	end)

	it("doesn't guess the lines of a comment on the base side", function()
		local comment = normalize(thread({ diffSide = "LEFT" })).comments[1]
		assert.equals("Rename:\n" .. LABEL .. "\n```diff\n+local b = 20\n+local c = 30\n```", comment.body)
	end)

	local function layout_of(t)
		helpers.setup()
		return render.layout(helpers.pr({ threads = { t } }))
	end

	local function marks_on(layout, text)
		local row = assert(helpers.find_row(layout.lines, text))
		assert.equals(text, layout.lines[row + 1])
		return vim.tbl_filter(function(m)
			return m.line == row
		end, layout.extmarks)
	end

	local function hl_of(layout, text)
		for _, m in ipairs(marks_on(layout, text)) do
			if m.opts.hl_group and not m.opts.hl_eol then
				return m.opts.hl_group
			end
		end
	end

	it("labels the diff with a line of its own, drawn as a pill", function()
		local layout = layout_of(normalize(thread()))
		local row = assert(helpers.find_row(layout.lines, "Suggested change"))
		assert.equals("```diff", layout.lines[row + 2])
		local pill_bg = false
		for _, m in ipairs(layout.extmarks) do
			if m.line == row and m.opts.hl_group and m.opts.hl_group:match("^PrsBg") then
				pill_bg = true
			end
		end
		assert.is_true(pill_bg)
	end)

	it("colors removed lines red and added ones green, in the suggestion and the thread's excerpt", function()
		local layout = layout_of(normalize(thread()))
		assert.equals("Removed", hl_of(layout, "-local b = 2"))
		assert.equals("Added", hl_of(layout, "+local b = 20"))
		assert.equals("Removed", hl_of(layout, "-local b = 1"))
		assert.equals("Added", hl_of(layout, "+local c = 3"))
		assert.is_nil(hl_of(layout, " local a = 1"))
	end)

	it("leaves lines starting with - or + alone outside diff blocks", function()
		local t = thread()
		t.comments.nodes[1].body = "- a list item\n```lua\n-x\n```"
		local layout = layout_of(normalize(t))
		assert.is_nil(hl_of(layout, "- a list item"))
		assert.is_nil(hl_of(layout, "-x"))
	end)
end)

describe("suggestion.locate", function()
	local FILE = { "local M = {}", "local a = 1", "local b = 2", "local c = 3", "return M" }
	local S = { original = { "local c = 3" }, context = { "local a = 1", "local b = 2" }, replacement = { "local c = C" } }

	it("finds the lines where the thread says", function()
		assert.equals(4, suggestion.locate(FILE, S, 4))
	end)

	it("finds them where they moved, when they're in one place only", function()
		local moved = vim.list_extend({ "-- new", "-- lines" }, FILE)
		assert.equals(6, suggestion.locate(moved, S, 4))
	end)

	it("checks the lines above too, so a common line isn't matched just anywhere", function()
		local s = { original = { "end" }, context = { "  x()" }, replacement = { "end -- x" } }
		local lines = { "if a then", "  y()", "end", "if b then", "  x()", "end" }
		assert.equals(6, suggestion.locate(lines, s, 3))
	end)

	it("refuses when the lines are in several places, none where expected", function()
		local twice = vim.list_extend(vim.deepcopy(FILE), FILE)
		local start, reason = suggestion.locate(twice, S, 2)
		assert.is_nil(start)
		assert.equals("its lines are in 2 places, not at line 2", reason)
		assert.equals(9, suggestion.locate(twice, S, 9))
	end)

	it("refuses when the lines changed, and says when it's already applied", function()
		local changed = vim.deepcopy(FILE)
		changed[4] = "local c = 4"
		assert.same({ nil, "the lines it replaces aren't in the file anymore" }, { suggestion.locate(changed, S, 4) })
		changed[4] = "local c = C"
		assert.same({ nil, "it's already applied" }, { suggestion.locate(changed, S, 4) })
	end)

	it("refuses a suggestion whose lines are unknown", function()
		local s = { context = {}, replacement = { "y" } }
		assert.same({ nil, "it's on the base side of the diff" }, { suggestion.locate(FILE, s, 4) })
	end)
end)

describe("applying a suggestion", function()
	local apply = require("prs.apply")
	local files = require("prs.files")
	local root, path, restores, notified, checked_out

	local S = {
		original = { "local c = 3" },
		context = { "local a = 1", "local b = 2" },
		replacement = { "local c = 30", "local d = 4" },
	}
	local FILE = { "local M = {}", "local a = 1", "local b = 2", "local c = 3", "return M" }

	local function thread(overrides)
		return vim.tbl_extend("force", { id = "T", path = "a.lua", line = 4, is_outdated = false, comments = {} }, overrides or {})
	end

	local function file_buf()
		local buf = vim.fn.bufnr(path)
		return buf ~= -1 and buf or nil
	end

	before_each(function()
		helpers.setup()
		root = vim.fn.tempname()
		vim.fn.mkdir(root, "p")
		path = root .. "/a.lua"
		vim.fn.writefile(FILE, path)
		checked_out = 0
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		restores = {
			restore_notify,
			helpers.stub(files, {
				with_checkout = function(_, on_ready)
					checked_out = checked_out + 1
					on_ready(root)
				end,
			}),
		}
	end)

	after_each(function()
		local buf = file_buf()
		if buf then
			vim.api.nvim_buf_delete(buf, { force = true })
		end
		vim.fn.delete(root, "rf")
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	it("replaces the lines in the file's buffer, unsaved, and shows it there", function()
		apply.apply(helpers.pr(), thread(), S)
		local buf = file_buf()
		assert.equals(buf, vim.api.nvim_get_current_buf())
		assert.same(
			{ "local M = {}", "local a = 1", "local b = 2", "local c = 30", "local d = 4", "return M" },
			vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		)
		assert.is_true(vim.bo[buf].modified)
		assert.same(FILE, vim.fn.readfile(path))
		assert.equals(4, vim.api.nvim_win_get_cursor(0)[1])
		assert.equals("a.lua:4, unsaved: review it, then :w", notified[#notified].message)
		vim.cmd("silent undo")
		assert.same(FILE, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
	end)

	it("applies on top of the buffer's unsaved edits, where the lines moved", function()
		local buf = vim.fn.bufadd(path)
		vim.fn.bufload(buf)
		vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- local", "-- edit" })
		apply.apply(helpers.pr(), thread(), S)
		assert.same({ "local c = 30", "local d = 4" }, vim.api.nvim_buf_get_lines(buf, 5, 7, false))
		assert.equals("-- local", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
		assert.equals("a.lua:4 (found at line 6), unsaved: review it, then :w", notified[#notified].message)
	end)

	it("changes nothing when the lines aren't found, and stays where it is", function()
		vim.fn.writefile({ "local a = 1", "local b = 2", "local c = 99" }, path)
		local before = vim.api.nvim_get_current_buf()
		apply.apply(helpers.pr(), thread({ line = 3 }), S)
		assert.equals(before, vim.api.nvim_get_current_buf())
		assert.same({ "local a = 1", "local b = 2", "local c = 99" }, vim.api.nvim_buf_get_lines(file_buf(), 0, -1, false))
		assert.is_false(vim.bo[file_buf()].modified)
		assert.equals(
			"a.lua:3: not applied, the lines it replaces aren't in the file anymore",
			notified[#notified].message
		)
	end)

	it("says it's already applied when applied twice", function()
		apply.apply(helpers.pr(), thread(), S)
		apply.apply(helpers.pr(), thread(), S)
		assert.equals("a.lua:4: not applied, it's already applied", notified[#notified].message)
		assert.equals(1, #vim.tbl_filter(function(l)
			return l == "local d = 4"
		end, vim.api.nvim_buf_get_lines(file_buf(), 0, -1, false)))
	end)

	it("refuses an outdated thread without touching the checkout", function()
		apply.apply(helpers.pr(), thread({ is_outdated = true }), S)
		assert.equals(0, checked_out)
		assert.equals("a.lua:4: not applied, the thread is outdated, the code changed since the comment", notified[#notified].message)
	end)

	it("refuses a file missing from the working tree", function()
		apply.apply(helpers.pr(), thread({ path = "gone.lua" }), S)
		assert.equals("gone.lua:4: not applied, gone.lua doesn't exist in the working tree", notified[#notified].message)
	end)
end)
