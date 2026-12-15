local layout = require("prs.dashboard_layout")

---@param id string
---@param wanted integer
---@return PrsSlot
local function slot(id, wanted)
	return { id = id, wanted = wanted }
end

---@param geometry PrsGeometry
---@return table<string, PrsRect>
local function by_id(geometry)
	local rects = {}
	for _, rect in ipairs(geometry.sections) do
		rects[rect.id] = rect
	end
	return rects
end

describe("dashboard_layout.allocate", function()
	it("gives each section the room it wants when there is enough", function()
		assert.same({ 5, 4 }, layout.allocate({ 5, 4 }, 30))
	end)

	it("shares the room evenly when it falls short, one row each in turn", function()
		assert.same({ 5, 5 }, layout.allocate({ 9, 9 }, 10))
		assert.same({ 4, 3, 3 }, layout.allocate({ 9, 9, 9 }, 10))
	end)

	it("never goes under the one-line minimum", function()
		assert.same({ 3, 3 }, layout.allocate({ 3, 3 }, 6))
	end)

	it("drops the last sections that cannot even get the minimum", function()
		assert.same({ 4, 3, 0 }, layout.allocate({ 5, 5, 5 }, 7))
		assert.same({ 0 }, layout.allocate({ 5 }, 2))
	end)

	it("never spends more than the room", function()
		for room = 0, 40 do
			local total = 0
			for _, height in ipairs(layout.allocate({ 12, 3, 8, 20 }, room)) do
				total = total + height
			end
			assert.is_true(total <= room)
		end
	end)
end)

describe("dashboard_layout.compute", function()
	it("puts mine on the left and others on the right, under the header", function()
		local geometry = layout.compute(100, 40, { mine = { slot("a", 6), slot("b", 6) }, others = { slot("c", 6) } })
		local rects = by_id(geometry)
		assert.same(
			{ row = 1, col = 0, width = 50, height = 6 },
			{ row = rects.a.row, col = rects.a.col, width = rects.a.width, height = rects.a.height }
		)
		assert.equals(7, rects.b.row)
		assert.same({ 1, 50, 50 }, { rects.c.row, rects.c.col, rects.c.width })
	end)

	it("gives the whole width to the one column left", function()
		local rects = by_id(layout.compute(100, 40, { mine = {}, others = { slot("c", 6) } }))
		assert.same({ 0, 100 }, { rects.c.col, rects.c.width })
	end)

	it("stacks everything in one column when the window is narrow", function()
		local rects = by_id(layout.compute(60, 40, { mine = { slot("a", 5) }, others = { slot("c", 5) } }))
		assert.same({ 0, 60 }, { rects.a.col, rects.a.width })
		assert.same({ 0, 60, 6 }, { rects.c.col, rects.c.width, rects.c.row })
	end)

	it("puts the preview at the bottom, full width, and keeps the sections above it", function()
		local geometry = layout.compute(100, 40, { mine = { slot("a", 50) }, others = {} })
		local preview = geometry.preview
		assert.same({ 100, 0 }, { preview.width, preview.col })
		assert.equals(40, preview.row + preview.height)
		local rect = geometry.sections[1]
		assert.equals(preview.row, rect.row + rect.height)
	end)

	it("leaves the preview out of a window too small for it", function()
		local geometry = layout.compute(100, 6, { mine = { slot("a", 5) }, others = {} })
		assert.is_nil(geometry.preview)
	end)

	it("never lets two rectangles of a column overlap", function()
		local geometry =
			layout.compute(100, 30, { mine = { slot("a", 20), slot("b", 20), slot("c", 20) }, others = {} })
		local last = 1
		for _, rect in ipairs(geometry.sections) do
			assert.is_true(rect.row >= last)
			last = rect.row + rect.height
		end
		assert.is_true(last <= geometry.preview.row)
	end)
end)

describe("dashboard_layout.neighbor", function()
	local rects

	before_each(function()
		rects = {
			{ id = "a", row = 1, col = 0, width = 50, height = 6 },
			{ id = "b", row = 7, col = 0, width = 50, height = 6 },
			{ id = "c", row = 1, col = 50, width = 50, height = 10 },
			{ id = "d", row = 11, col = 50, width = 50, height = 4 },
		}
	end)

	it("moves down and up inside a column", function()
		assert.equals("b", layout.neighbor(rects, "a", "j"))
		assert.equals("a", layout.neighbor(rects, "b", "k"))
		assert.equals("d", layout.neighbor(rects, "c", "j"))
	end)

	it("stops at the edges", function()
		assert.is_nil(layout.neighbor(rects, "a", "k"))
		assert.is_nil(layout.neighbor(rects, "b", "j"))
		assert.is_nil(layout.neighbor(rects, "a", "h"))
		assert.is_nil(layout.neighbor(rects, "c", "l"))
	end)

	it("crosses to the section of the other column it faces the most", function()
		assert.equals("c", layout.neighbor(rects, "a", "l"))
		assert.equals("c", layout.neighbor(rects, "b", "l"))
		assert.equals("a", layout.neighbor(rects, "c", "h"))
		assert.equals("b", layout.neighbor(rects, "d", "h"))
	end)

	it("moves nowhere in a single column", function()
		local column = {
			{ id = "a", row = 1, col = 0, width = 80, height = 5 },
			{ id = "b", row = 6, col = 0, width = 80, height = 5 },
		}
		assert.is_nil(layout.neighbor(column, "a", "l"))
		assert.is_nil(layout.neighbor(column, "b", "h"))
		assert.equals("b", layout.neighbor(column, "a", "j"))
	end)

	it("answers nil for an unknown section", function()
		assert.is_nil(layout.neighbor(rects, "zz", "j"))
	end)
end)
