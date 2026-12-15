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

describe("dashboard_layout titles", function()
	---@param geometry PrsGeometry
	---@return table<string, PrsLabel>
	local function labels_by_id(geometry)
		local labels = {}
		for _, label in ipairs(geometry.labels) do
			labels[label.id] = label
		end
		return labels
	end

	it("reserves a row for the column title and one for the group title above a section", function()
		local first = { id = "a", wanted = 6, column_title = "My PRs", group_title = "To do" }
		local second = { id = "b", wanted = 6, group_title = "Waiting" }
		local geometry = layout.compute(100, 40, { mine = { first, second }, others = {} })
		local rects, labels = by_id(geometry), labels_by_id(geometry)
		assert.same({ 1, 2, 3 }, { labels["column:a"].row, labels["group:a"].row, rects.a.row })
		assert.equals(6, rects.a.height)
		assert.same({ 9, 10 }, { labels["group:b"].row, rects.b.row })
		assert.equals("My PRs", labels["column:a"].text)
		assert.equals("group", labels["group:b"].kind)
	end)

	it("draws no title for a section without one", function()
		local geometry = layout.compute(100, 40, { mine = { slot("a", 6) }, others = {} })
		assert.same({}, geometry.labels)
		assert.equals(1, geometry.sections[1].row)
	end)

	it("never spends more than the room, titles included, and drops the titles of a dropped section", function()
		local column = {}
		for i = 1, 6 do
			table.insert(column, { id = "s" .. i, wanted = 8, group_title = "G" .. i })
		end
		for room = 4, 40 do
			local geometry = layout.compute(100, room + 1, { mine = column, others = {} })
			local last = 1
			for _, rect in ipairs(geometry.sections) do
				assert.is_true(rect.row > last)
				last = rect.row + rect.height
			end
			assert.is_true(last <= room + 1)
			assert.equals(#geometry.sections, #geometry.labels)
		end
	end)
end)

describe("dashboard_layout stacking", function()
	local both = { mine = { slot("a", 5) }, others = { slot("c", 5) } }

	it("keeps two columns on a wide window", function()
		local geometry = layout.compute(160, 40, both, { stack_below = 120 })
		local rects = by_id(geometry)
		assert.is_false(geometry.stacked)
		assert.same({ 0, 80 }, { rects.a.col, rects.a.width })
		assert.same({ 80, 80 }, { rects.c.col, rects.c.width })
	end)

	it("makes one column of a narrow window, mine first, full width", function()
		local geometry = layout.compute(100, 40, both, { stack_below = 120 })
		local rects = by_id(geometry)
		assert.is_true(geometry.stacked)
		assert.same({ 0, 100, 1 }, { rects.a.col, rects.a.width, rects.a.row })
		assert.same({ 0, 100, 6 }, { rects.c.col, rects.c.width, rects.c.row })
	end)

	it("stacks one column under the breakpoint and not at it", function()
		assert.is_false(layout.compute(120, 40, both, { stack_below = 120 }).stacked)
		assert.is_false(layout.compute(121, 40, both, { stack_below = 120 }).stacked)
		assert.is_true(layout.compute(119, 40, both, { stack_below = 120 }).stacked)
	end)

	it("stays stacked for two more columns, so the breakpoint does not flicker", function()
		local stacked = { stack_below = 120, stacked = true }
		assert.is_true(layout.compute(120, 40, both, stacked).stacked)
		assert.is_true(layout.compute(121, 40, both, stacked).stacked)
		assert.is_false(layout.compute(122, 40, both, stacked).stacked)
		assert.is_true(layout.compute(119, 40, both, { stack_below = 120, stacked = false }).stacked)
		assert.is_false(layout.compute(120, 40, both, { stack_below = 120, stacked = false }).stacked)
	end)

	it("moves with <C-j>/<C-k> in the visual order of the one column, and nowhere sideways", function()
		local column = {
			mine = { slot("a", 5), slot("b", 5) },
			others = { slot("c", 5), slot("d", 5) },
		}
		local geometry = layout.compute(100, 60, column, { stack_below = 120 })
		local order = { "a", "b", "c", "d" }
		for i, id in ipairs(order) do
			assert.equals(order[i + 1], layout.neighbor(geometry.sections, id, "j"))
			assert.equals(order[i - 1], layout.neighbor(geometry.sections, id, "k"))
			assert.is_nil(layout.neighbor(geometry.sections, id, "l"))
			assert.is_nil(layout.neighbor(geometry.sections, id, "h"))
		end
	end)

	it("puts an empty section on one line after the floats of its column, with no float", function()
		local mine = { { id = "a", wanted = 5, column_title = "My PRs" }, { id = "b", wanted = 1, empty = "B (0)" } }
		local geometry = layout.compute(140, 40, { mine = mine, others = {} })
		assert.same({ "a" }, vim.tbl_map(function(rect)
			return rect.id
		end, geometry.sections))
		local label = vim.iter(geometry.labels):find(function(l)
			return l.kind == "empty"
		end)
		assert.same({ "empty:b", "B (0)", 1 + 1 + 5 }, { label.id, label.text, label.row })
	end)

	it("puts the column title of Others' PRs above its first section in the one column", function()
		local mine = { { id = "a", wanted = 5, column_title = "My PRs" } }
		local others = { { id = "c", wanted = 5, column_title = "Others' PRs" } }
		local geometry = layout.compute(100, 40, { mine = mine, others = others }, { stack_below = 120 })
		local rows = {}
		for _, label in ipairs(geometry.labels) do
			rows[label.text] = { label.row, label.col, label.width }
		end
		assert.same({ 1, 0, 100 }, rows["My PRs"])
		assert.same({ 7, 0, 100 }, rows["Others' PRs"])
	end)
end)

describe("dashboard_layout rows", function()
	local function entry(repo, old)
		return { repo = repo, old = old == true }
	end

	it("groups the PRs by repo, repos in order of first appearance, each in its own order", function()
		local prs =
			{ { repo = "o/b", n = 1 }, { repo = "o/a", n = 2 }, { repo = "o/b", n = 3 }, { repo = "o/a", n = 4 } }
		local order = vim.tbl_map(function(pr)
			return pr.n
		end, layout.group_by_repo(prs))
		assert.same({ 1, 3, 2, 4 }, order)
	end)

	local function kinds(entries)
		return vim.tbl_map(function(lines)
			return vim.tbl_map(function(line)
				return line.kind
			end, lines)
		end, layout.plan(entries))
	end

	it("puts a header before each repo, an empty line before all but the first, a rule between two PRs", function()
		local above = layout.plan({ entry("a"), entry("a"), entry("b"), entry("b") })
		assert.same(
			{ { "repo" }, { "rule" }, { "blank", "repo" }, { "rule" } },
			kinds({ entry("a"), entry("a"), entry("b"), entry("b") })
		)
		assert.equals("b", above[3][2].repo)
	end)

	it("puts the age step before the first row under a week old, only when old rows of its repo come before", function()
		assert.same({ { "repo" }, { "age" }, { "rule" } }, kinds({ entry("a", true), entry("a"), entry("a") }))
		assert.same({ { "repo" }, { "rule" } }, kinds({ entry("a"), entry("a") }))
		assert.same({ { "repo" }, { "rule" } }, kinds({ entry("a", true), entry("a", true) }))
		assert.same({ { "repo" }, { "blank", "repo" } }, kinds({ entry("a", true), entry("b") }))
	end)

	it("puts no rule before the child of a stack, and skips a context row for the age step", function()
		local child = { repo = "a", old = false, depth = 1 }
		assert.same({ { "repo" }, {}, { "rule" } }, kinds({ entry("a"), child, entry("a") }))
		local context = { repo = "a", old = false, context = true }
		assert.same({ { "repo" }, { "rule" }, { "age" } }, kinds({ entry("a", true), context, entry("a") }))
	end)

	it("counts the screen rows, virtual lines included", function()
		assert.equals(7, layout.screen_rows(layout.plan({ entry("a"), entry("a"), entry("b") })))
		assert.equals(0, layout.screen_rows({}))
	end)

	it("counts the rows a short float cuts off, the footer taking a row", function()
		local above = layout.plan({ entry("a"), entry("a"), entry("a"), entry("a") })
		assert.same({ 1, 3 }, { layout.overflow(above, 7) })
		assert.same({ 0, 4 }, { layout.overflow(above, 8) })
		assert.same({ 2, 2 }, { layout.overflow(above, 5) })
		assert.same({ 3, 1 }, { layout.overflow(above, 1) })
	end)

	describe("stack", function()
		local function pr(number, head, base, repo)
			return { repo = repo or "o/a", number = number, head = head, base = base }
		end

		local function shape(entries)
			return vim.tbl_map(function(e)
				return string.format("%s%d%s", e.prefix, e.pr.number, e.context and "*" or "")
			end, entries)
		end

		it("puts a child right after its parent, indented with tree glyphs, nested levels included", function()
			local a, b, c, d = pr(1, "a", "main"), pr(2, "b", "a"), pr(3, "c", "b"), pr(4, "d", "a")
			local entries = layout.stack({ a, b, c, d }, { a, b, c, d })
			assert.same({ "1", "├─ 2", "│  └─ 3", "└─ 4" }, shape(entries))
			assert.same(
				{ 0, 1, 2, 1 },
				vim.tbl_map(function(e)
					return e.depth
				end, entries)
			)
		end)

		it("keeps the order of the others, and puts a stack where its first PR was", function()
			local a, x, b = pr(1, "a", "main"), pr(2, "x", "main"), pr(3, "b", "a")
			assert.same({ "1", "└─ 3", "2" }, shape(layout.stack({ a, x, b }, { a, x, b })))
		end)

		it("shows a parent the section does not hold once, as a context row above its children", function()
			local parent, one, two = pr(1, "p", "main"), pr(2, "one", "p"), pr(3, "two", "p")
			local entries = layout.stack({ one, two }, { parent, one, two })
			assert.same({ "1*", "├─ 2", "└─ 3" }, shape(entries))
			assert.is_true(entries[1].context)
			assert.is_false(entries[2].context)
		end)

		it("only stacks PRs of the same repo, and survives a loop", function()
			local a, b = pr(1, "a", "main", "o/a"), pr(2, "b", "a", "o/b")
			assert.same({ "1", "2" }, shape(layout.stack({ a, b }, { a, b })))
			local x, y = pr(3, "x", "y"), pr(4, "y", "x")
			assert.equals(2, #layout.stack({ x, y }, { x, y }))
		end)

		it("numbers the PRs of a stack and links each child to its parent", function()
			local a, b, c, x = pr(1, "a", "main"), pr(2, "b", "a"), pr(3, "c", "b"), pr(4, "x", "main")
			local entries = layout.stack({ a, b, c, x }, { a, b, c, x })
			assert.same({ 1, 2, 3 }, { entries[1].position, entries[2].position, entries[3].position })
			assert.equals(3, entries[1].total)
			assert.is_nil(entries[4].position)
			assert.is_nil(entries[1].parent)
			assert.equals(2, entries[3].parent.number)
		end)

		it("groups the stacks by repo", function()
			local a, b, c = pr(1, "a", "main", "o/a"), pr(2, "b", "main", "o/b"), pr(3, "c", "a", "o/a")
			assert.same({ "1", "└─ 3", "2" }, shape(layout.stack({ a, b, c }, { a, b, c })))
		end)
	end)
end)
