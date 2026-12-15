local dashboard = require("prs.dashboard")
local emoji = require("prs.emoji")
local helpers = require("tests.helpers")
local render = require("prs.render")

describe("emoji", function()
	before_each(function()
		emoji._reset()
	end)

	it("turns known shortcodes into their emoji, as many as the text holds", function()
		assert.equals("✨ add 🐛 fix", emoji.replace(":sparkles: add :bug: fix"))
		assert.equals("👍", emoji.replace(":+1:"))
		assert.equals("💯", emoji.replace(":100:"))
	end)

	it("keeps an unknown code and its colons as text", function()
		assert.equals("a :nope_not_a_code: b", emoji.replace("a :nope_not_a_code: b"))
		assert.equals("✨ :nope:", emoji.replace(":sparkles: :nope:"))
	end)

	it("leaves a text without a code alone, and does not load the list for it", function()
		assert.equals("fix: the thing", emoji.replace("fix: the thing"))
		assert.equals("plain", emoji.replace("plain"))
		assert.is_false(emoji._loaded())
	end)

	it("leaves what only looks like a code as it is", function()
		assert.equals("at 10:30:45 sharp", emoji.replace("at 10:30:45 sharp"))
	end)

	it("loads the list the first time a code is seen, once", function()
		assert.is_false(emoji._loaded())
		emoji.replace(":memo: notes")
		assert.is_true(emoji._loaded())
	end)

	it("holds the whole gemoji list", function()
		local count = 0
		for _ in pairs(require("prs.emoji_data")) do
			count = count + 1
		end
		assert.is_true(count > 1800)
	end)

	it("is in the titles of the dashboard rows, which keep their width", function()
		local pr = {
			repo = "acme/api",
			number = 1,
			title = ":sparkles: A rather long title that has to be cut somewhere around here",
			created_at = "2026-12-01T10:00:00Z",
			open_threads = 0,
			reviews = {},
		}
		for _, width in ipairs({ 50, 61, 80 }) do
			local row = dashboard.format_row(pr, width, os.time({ year = 2026, month = 12, day = 3 }), {})
			assert.equals(width, vim.fn.strdisplaywidth(row.text))
			assert.is_truthy(row.text:find("✨", 1, true))
			assert.is_nil(row.text:find(":sparkles:", 1, true))
		end
	end)

	it("keeps the emoji whole when the title is cut", function()
		local pr = {
			repo = "acme/api",
			number = 1,
			title = ":sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles::sparkles:",
			created_at = "2026-12-01T10:00:00Z",
			open_threads = 0,
			reviews = {},
		}
		local row = dashboard.format_row(pr, 40, os.time({ year = 2026, month = 12, day = 3 }), {})
		assert.equals(40, vim.fn.strdisplaywidth(row.text))
		assert.is_truthy(row.text:find("…", 1, true))
		assert.is_truthy(row.text:find("✨…", 1, true))
	end)

	it("is in the title of the PR buffer and its preview, the baseline being the same text", function()
		helpers.setup()
		local layout = render.layout(helpers.pr({ title = ":bug: fix login" }), { editable = true })
		assert.equals("# 🐛 fix login", layout.lines[1])
		local title = layout.regions[1]
		assert.equals("🐛 fix login", title.baseline)
		assert.equals(#"# 🐛 fix login", title.end_col)
		local preview = render.layout(helpers.pr({ title = ":bug: fix login" }), { preview = true })
		assert.equals("# 🐛 fix login", preview.lines[1])
	end)
end)
