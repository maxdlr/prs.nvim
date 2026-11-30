local helpers = require("tests.helpers")
local render = require("prs.render")
local regions = require("prs.regions")

describe("regions", function()
	local buf, all, r, static, lines

	before_each(function()
		helpers.setup()
		local layout = render.layout(helpers.pr({ body = "Line 1\nLine 2" }), { editable = true })
		lines = layout.lines
		buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
		all = regions.attach(buf, layout.regions)
		r = {}
		for _, region in ipairs(all) do
			r[region.field] = region
		end
		static = regions.static_text(buf, all)
	end)

	after_each(function()
		vim.api.nvim_buf_delete(buf, { force = true })
	end)

	local function row(text)
		return helpers.find_row(lines, text)
	end

	it("reads each region's text", function()
		assert.same({ title = "Fix login", body = "Line 1\nLine 2" }, regions.values(buf, all))
	end)

	it("grows when text is typed at either end of the title", function()
		vim.api.nvim_buf_set_text(buf, 0, 11, 0, 11, { "!!" })
		vim.api.nvim_buf_set_text(buf, 0, 2, 0, 2, { "WIP " })
		assert.equals("WIP Fix login!!", regions.text(buf, r.title))
		assert.equals(static, regions.static_text(buf, all))
	end)

	it("includes lines opened below and above the description", function()
		local last = row("Line 2")
		vim.api.nvim_buf_set_text(buf, last, 6, last, 6, { "", "Line 3" })
		local first = row("Line 1")
		vim.api.nvim_buf_set_text(buf, first, 0, first, 0, { "Line 0", "" })
		assert.equals("Line 0\nLine 1\nLine 2\nLine 3", regions.text(buf, r.body))
		assert.equals(static, regions.static_text(buf, all))
	end)

	it("keeps the following static text intact when the last line is deleted (dd)", function()
		local last = row("Line 2")
		vim.api.nvim_buf_set_lines(buf, last, last + 1, false, {})
		regions.normalize(buf, all)
		assert.equals("Line 1", regions.text(buf, r.body))
		assert.equals(static, regions.static_text(buf, all))
	end)

	it("detects edits to static text and joined line breaks", function()
		local heading = row("## Description")
		vim.api.nvim_buf_set_lines(buf, heading, heading + 1, false, { "## Hacked" })
		assert.are_not.equal(static, regions.static_text(buf, all))
		vim.api.nvim_buf_set_lines(buf, heading, heading + 1, false, { "## Description" })
		assert.equals(static, regions.static_text(buf, all))
		local first = row("Line 1")
		vim.api.nvim_buf_set_text(buf, first - 1, 0, first, 0, { "" })
		assert.are_not.equal(static, regions.static_text(buf, all))
	end)

	it("finds the region at a position, end inclusive", function()
		assert.equals(r.title, regions.at(buf, all, 0, 2))
		assert.equals(r.title, regions.at(buf, all, 0, 11))
		assert.is_nil(regions.at(buf, all, 0, 1))
		assert.equals(r.body, regions.at(buf, all, row("Line 2"), 3))
		assert.is_nil(regions.at(buf, all, row("## Description"), 0))
	end)

	it("draws the placeholder only for an empty region, and borders every body row", function()
		local first, last = row("Line 1"), row("Line 2")
		vim.api.nvim_buf_set_text(buf, first, 0, last, 6, { "" })
		regions.decorate(buf, all)
		local marks = vim.api.nvim_buf_get_extmarks(buf, regions.DECOR_NS, 0, -1, { details = true })
		local placeholders = vim.tbl_filter(function(m)
			return m[4].virt_text_pos == "eol"
		end, marks)
		assert.equals(1, #placeholders)
		assert.equals(render.NO_DESCRIPTION, placeholders[1][4].virt_text[1][1])

		vim.api.nvim_buf_set_text(buf, first, 0, first, 0, { "a", "b", "c" })
		regions.decorate(buf, all)
		local bordered = {}
		for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, regions.DECOR_NS, 0, -1, { details = true })) do
			if m[4].virt_text_pos == "inline" then
				bordered[m[2]] = true
			end
		end
		assert.same({ [first] = true, [first + 1] = true, [first + 2] = true }, bordered)
	end)
end)
