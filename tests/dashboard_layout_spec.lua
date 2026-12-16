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

describe("dashboard_layout accordion", function()
	local NO_PREVIEW = { force = false }

	---@param geometry PrsGeometry
	---@return PrsRect[]
	local function every(geometry)
		return vim.list_extend(vim.list_extend({}, geometry.sections), geometry.collapsed)
	end

	---@param ids string[]
	---@param wanted integer
	---@return PrsSlot[]
	local function slots(ids, wanted)
		return vim.tbl_map(function(id)
			return { id = id, wanted = wanted, collapsed_text = " ▸ " .. id }
		end, ids)
	end

	---@param rects PrsRect[]
	---@return string[]
	local function ids_of(rects)
		return vim.tbl_map(function(rect)
			return rect.id
		end, rects)
	end

	it("collapses nothing while every section fits open", function()
		local geometry = layout.compute(100, 60, { mine = slots({ "a", "b", "c" }, 8), others = {} })
		assert.same({ "a", "b", "c" }, ids_of(geometry.sections))
		assert.same({}, geometry.collapsed)
		assert.is_false(geometry.accordion)
	end)

	it("keeps the focused section open and turns the others into one line each", function()
		local column = { mine = slots({ "a", "b", "c" }, 20), others = {} }
		local geometry = layout.compute(100, 30, column, { focus = { "b" }, preview = NO_PREVIEW })
		assert.same({ "b" }, ids_of(geometry.sections))
		assert.is_true(geometry.accordion)
		local rows = {}
		for _, rect in ipairs(geometry.collapsed) do
			assert.equals(1, rect.height)
			assert.is_true(rect.collapsed)
			rows[rect.id] = rect.row
		end
		assert.same({ 1, 22 }, { rows.a, rows.c })
		assert.same({ 2, 20 }, { geometry.sections[1].row, geometry.sections[1].height })
		assert.is_truthy(vim.iter(geometry.labels):find(function(label)
			return label.id == "collapsed:a" and label.kind == "collapsed" and label.text == " ▸ a"
		end))
	end)

	it("gives the focused section the room left, and no more than it wants", function()
		local column = { mine = slots({ "a", "b" }, 12), others = {} }
		local geometry = layout.compute(100, 20, column, { focus = { "a" }, preview = NO_PREVIEW })
		assert.equals(12, geometry.sections[1].height)
		assert.same({ "a" }, ids_of(geometry.sections))
		geometry = layout.compute(100, 12, column, { focus = { "b" }, preview = NO_PREVIEW })
		assert.same({ "b" }, ids_of(geometry.sections))
		assert.equals(11, geometry.sections[1].height)
	end)

	it("keeps the other sections on one line even when room is left", function()
		local column = { mine = slots({ "a", "b", "c" }, 8), others = {} }
		local geometry = layout.compute(100, 22, column, { focus = { "c" }, preview = NO_PREVIEW })
		assert.same({ "c" }, ids_of(geometry.sections))
		assert.same({ "a", "b" }, ids_of(geometry.collapsed))
		assert.equals(8, geometry.sections[1].height)
	end)

	it("never overlaps two rows nor goes past the room, titles included", function()
		local column = {}
		for i = 1, 6 do
			table.insert(column, { id = "s" .. i, wanted = 8, group_title = "G" .. i, collapsed_text = " ▸ s" .. i })
		end
		for _, focus in ipairs({ "s1", "s4", "s6" }) do
			for room = 4, 70 do
				local geometry = layout.compute(
					100,
					room + 1,
					{ mine = column, others = {} },
					{ focus = { focus }, preview = NO_PREVIEW }
				)
				local used = {}
				local function take(row, height, what)
					for r = row, row + height - 1 do
						assert.is_nil(used[r], string.format("%s overlaps at %d (room %d)", what, r, room))
						assert.is_true(r >= 1 and r <= room, string.format("%s outside at %d (room %d)", what, r, room))
						used[r] = true
					end
				end
				for _, rect in ipairs(geometry.sections) do
					take(rect.row, rect.height, rect.id)
				end
				for _, label in ipairs(geometry.labels) do
					if label.kind ~= "collapsed" then
						take(label.row, 1, label.id)
					end
				end
				for _, rect in ipairs(geometry.collapsed) do
					take(rect.row, 1, "collapsed " .. rect.id)
				end
			end
		end
	end)

	it("drops the group titles first, then hides the lines, before the focused one gives in", function()
		local column = {}
		for i = 1, 6 do
			table.insert(column, { id = "s" .. i, wanted = 8, group_title = "G" .. i, collapsed_text = " ▸ s" .. i })
		end
		local geometry = layout.compute(100, 9, { mine = column, others = {} }, { focus = { "s1" }, preview = NO_PREVIEW })
		assert.same({ "s1" }, ids_of(geometry.sections))
		assert.equals(8, geometry.sections[1].height)
		assert.equals(0, #geometry.collapsed)
		assert.equals(5, #geometry.hidden)
		for _, label in ipairs(geometry.labels) do
			assert.not_equals("group", label.kind)
		end
		geometry = layout.compute(100, 6, { mine = column, others = {} }, { focus = { "s1" }, preview = NO_PREVIEW })
		assert.same({ "s1" }, ids_of(geometry.sections))
		assert.equals(5, geometry.sections[1].height)
	end)

	it("works in each column of the two columns, with the focus of each", function()
		local columns = { mine = slots({ "a", "b" }, 20), others = slots({ "c", "d" }, 20) }
		local geometry =
			layout.compute(160, 30, columns, { stack_below = 120, focus = { "b", "c" }, preview = NO_PREVIEW })
		assert.is_false(geometry.stacked)
		assert.same({ "b", "c" }, ids_of(geometry.sections))
		assert.same({ "a", "d" }, ids_of(geometry.collapsed))
		local rects = {}
		for _, rect in ipairs(every(geometry)) do
			rects[rect.id] = rect
		end
		assert.same({ 0, 80 }, { rects.a.col, rects.c.col })
	end)

	it("works in the one column, the focused section first and the last one of the other column next", function()
		local columns = { mine = slots({ "a", "b" }, 14), others = slots({ "c", "d" }, 14) }
		local geometry =
			layout.compute(100, 36, columns, { stack_below = 120, focus = { "d", "a" }, preview = NO_PREVIEW })
		assert.is_true(geometry.stacked)
		assert.same({ "d" }, ids_of(geometry.sections))
		assert.same({ "a", "b", "c" }, ids_of(geometry.collapsed))
	end)

	it("lets <C-j> and <C-k> walk the sections on one line as well, in order", function()
		local geometry = layout.compute(
			100,
			30,
			{ mine = slots({ "a", "b", "c" }, 20), others = {} },
			{ focus = { "a" }, preview = NO_PREVIEW }
		)
		local rects = every(geometry)
		assert.equals("b", layout.neighbor(rects, "a", "j"))
		assert.equals("c", layout.neighbor(rects, "b", "j"))
		assert.equals("a", layout.neighbor(rects, "b", "k"))
		assert.is_nil(layout.neighbor(rects, "c", "j"))
	end)

	it("lets <C-l> reach a section on one line of the other column", function()
		local columns = { mine = slots({ "a" }, 20), others = slots({ "c", "d" }, 20) }
		local geometry =
			layout.compute(160, 30, columns, { stack_below = 120, focus = { "a", "c" }, preview = NO_PREVIEW })
		local rects = every(geometry)
		assert.equals("c", layout.neighbor(rects, "a", "l"))
		assert.equals("d", layout.neighbor(rects, "c", "j"))
		assert.equals("a", layout.neighbor(rects, "d", "h"))
	end)
end)

describe("dashboard_layout preview", function()
	local function slot_list(count, wanted)
		local list = {}
		for i = 1, count do
			table.insert(list, { id = "s" .. i, wanted = wanted, collapsed_text = " ▸ s" .. i })
		end
		return list
	end

	it("takes a third of the window, between 8 and 12 rows, when the sections fit", function()
		local columns = { mine = slot_list(1, 5), others = {} }
		assert.equals(12, layout.compute(100, 60, columns).preview.height)
		assert.equals(10, layout.compute(100, 30, columns).preview.height)
		assert.equals(8, layout.compute(100, 20, columns).preview.height)
	end)

	it("shrinks to its minimum before any section collapses", function()
		local columns = { mine = slot_list(2, 14), others = {} }
		local options = { focus = { "s1" } }
		local geometry = layout.compute(100, 50, columns, options)
		assert.equals(12, geometry.preview.height)
		assert.is_false(geometry.accordion)
		geometry = layout.compute(100, 40, columns, options)
		assert.equals(11, geometry.preview.height)
		assert.is_false(geometry.accordion)
		geometry = layout.compute(100, 37, columns, options)
		assert.equals(8, geometry.preview.height)
		assert.is_false(geometry.accordion)
		geometry = layout.compute(100, 36, columns, options)
		assert.equals(8, geometry.preview.height)
		assert.is_true(geometry.accordion)
	end)

	it("takes its minimum from the options", function()
		local columns = { mine = slot_list(2, 14), others = {} }
		local geometry = layout.compute(100, 34, columns, { preview = { min_height = 5 } })
		assert.equals(5, geometry.preview.height)
		assert.is_false(geometry.accordion)
	end)

	it("stays at its minimum with hide_when_small off, and the sections collapse", function()
		local columns = { mine = slot_list(3, 14), others = {} }
		local geometry = layout.compute(100, 30, columns, { focus = { "s1" }, preview = { min_height = 8 } })
		assert.equals(8, geometry.preview.height)
		assert.is_true(geometry.accordion)
	end)

	it("goes with hide_when_small, and the sections take its room", function()
		local columns = { mine = slot_list(3, 14), others = {} }
		local geometry = layout.compute(100, 30, columns, {
			focus = { "s1" },
			preview = { min_height = 8, hide_when_small = true },
		})
		assert.is_nil(geometry.preview)
		assert.equals("s1", geometry.sections[1].id)
		assert.equals(1, #geometry.sections)
		assert.equals(14, geometry.sections[1].height)
		assert.equals(2, #geometry.collapsed)
	end)

	it("stays when every section fits with it, hide_when_small or not", function()
		local columns = { mine = slot_list(1, 10), others = {} }
		assert.is_not_nil(layout.compute(100, 40, columns, { preview = { hide_when_small = true } }).preview)
	end)

	it("is hidden by force = false and shown by force = true at any size", function()
		local columns = { mine = slot_list(3, 14), others = {} }
		assert.is_nil(layout.compute(100, 60, columns, { preview = { force = false } }).preview)
		local small = { preview = { force = true, hide_when_small = true, min_height = 8 } }
		assert.is_not_nil(layout.compute(100, 30, columns, small).preview)
	end)

	it("gives way to the least the sections need, whatever the options", function()
		local columns = { mine = slot_list(3, 14), others = {} }
		for height = 5, 40 do
			local geometry = layout.compute(100, height, columns, { focus = { "s1" }, preview = { force = true } })
			local bottom = 0
			for _, rect in ipairs(vim.list_extend(vim.list_extend({}, geometry.sections), geometry.collapsed)) do
				bottom = math.max(bottom, rect.row + rect.height)
			end
			assert.is_true(bottom <= (geometry.preview and geometry.preview.row or height))
		end
	end)
end)

describe("dashboard_layout.strip", function()
	local function plan()
		return layout.plan({
			{ repo = "a/x", old = false },
			{ repo = "a/x", old = false },
			{ repo = "a/y", old = false },
		})
	end

	it("leaves a section that fits alone", function()
		local above = plan()
		assert.equals(above, layout.strip(above, layout.screen_rows(above)))
	end)

	it("takes the virtual lines off, the rows of the PRs never", function()
		local above = plan()
		table.insert(above[1], 1, { kind = "description", text = "what it is" })
		local full = layout.screen_rows(above)
		local stripped = layout.strip(above, full - 1)
		assert.equals(full - 1, layout.screen_rows(stripped))
		assert.equals(full, layout.screen_rows(above))
		assert.equals(3, #stripped)
		assert.equals(3, layout.screen_rows(layout.strip(above, 3)))
		assert.same({ 0, 3 }, { layout.overflow(layout.strip(above, 3), 3) })
	end)

	it("strips the description first, the repo headers last", function()
		local above = plan()
		table.insert(above[1], 1, { kind = "description", text = "x" })
		local kinds = {}
		for _, lines in ipairs(layout.strip(above, layout.screen_rows(above) - 1)) do
			for _, line in ipairs(lines) do
				kinds[line.kind] = true
			end
		end
		assert.is_nil(kinds.description)
		assert.is_true(kinds.repo)
		kinds = {}
		for _, lines in ipairs(layout.strip(above, 5)) do
			for _, line in ipairs(lines) do
				kinds[line.kind] = true
			end
		end
		assert.is_nil(kinds.rule)
		assert.is_nil(kinds.blank)
	end)
end)

describe("dashboard_layout columns", function()
	---@param name string
	---@param ids string[]
	---@param folded boolean?
	---@return PrsLayoutColumn
	local function column(name, ids, folded)
		local slots = vim.tbl_map(function(id)
			return slot(id, 5)
		end, ids)
		return { name = name, slots = slots, folded = folded }
	end

	local three = function(folded)
		return {
			column("mine", { "a" }),
			column("others", { "b" }, folded == "others"),
			column("bumps & ff cleans", { "c" }, folded == "bumps & ff cleans"),
		}
	end

	it("splits the width equally between any number of columns, in order", function()
		local geometry = layout.compute(150, 40, three(), { stack_below = 70, min_width = 50 })
		local rects = by_id(geometry)
		assert.is_false(geometry.stacked)
		assert.same({ 0, 50 }, { rects.a.col, rects.a.width })
		assert.same({ 50, 50 }, { rects.b.col, rects.b.width })
		assert.same({ 100, 50 }, { rects.c.col, rects.c.width })
		assert.same({ "mine", "others", "bumps & ff cleans" }, vim.tbl_map(function(c)
			return c.name
		end, geometry.columns))
	end)

	it("gives the odd cells to the last column", function()
		local rects = by_id(layout.compute(152, 40, three(), { stack_below = 70, min_width = 50 }))
		assert.same({ 50, 50, 52 }, { rects.a.width, rects.b.width, rects.c.width })
	end)

	it("stacks when an open column would get under min_width, mine, others, then the rest", function()
		local geometry = layout.compute(149, 60, three(), { stack_below = 70, min_width = 50 })
		local rects = by_id(geometry)
		assert.is_true(geometry.stacked)
		assert.same({ 0, 0, 0 }, { rects.a.col, rects.b.col, rects.c.col })
		assert.is_true(rects.a.row < rects.b.row and rects.b.row < rects.c.row)
	end)

	it("takes the larger of stack_below and min_width times the open columns", function()
		local two = { column("mine", { "a" }), column("others", { "b" }) }
		assert.is_true(layout.compute(119, 40, two, { stack_below = 120, min_width = 50 }).stacked)
		assert.is_false(layout.compute(120, 40, two, { stack_below = 120, min_width = 50 }).stacked)
		assert.is_true(layout.compute(129, 40, two, { stack_below = 70, min_width = 65 }).stacked)
		assert.is_false(layout.compute(130, 40, two, { stack_below = 70, min_width = 65 }).stacked)
		assert.equals(130, layout.stack_threshold({ stack_below = 70, min_width = 65 }))
	end)

	it("keeps the hysteresis once stacked", function()
		local opts = { stack_below = 70, min_width = 50, stacked = true }
		assert.is_true(layout.compute(150, 40, three(), opts).stacked)
		assert.is_true(layout.compute(151, 40, three(), opts).stacked)
		assert.is_false(layout.compute(152, 40, three(), opts).stacked)
	end)

	it("keeps the two built-in columns working with the old shape", function()
		local geometry = layout.compute(160, 40, { mine = { slot("a", 5) }, others = { slot("c", 5) } })
		assert.same({ 0, 80 }, { by_id(geometry).a.col, by_id(geometry).a.width })
		assert.same({}, geometry.strips)
	end)

	it("folds a column to a strip and shares its width between the others", function()
		local geometry = layout.compute(146, 40, three("others"), { stack_below = 70, min_width = 50, folded_width = 6 })
		local rects = by_id(geometry)
		assert.is_false(geometry.stacked)
		assert.is_nil(rects.b)
		assert.same({ 0, 70 }, { rects.a.col, rects.a.width })
		assert.same({ 70, 6 }, { geometry.strips[1].col, geometry.strips[1].width })
		assert.same({ 76, 70 }, { rects.c.col, rects.c.width })
		assert.equals("column:others", geometry.strips[1].id)
		assert.is_true(geometry.columns[2].folded)
	end)

	it("makes a strip as wide as it needs, never under folded_width", function()
		local columns = three("others")
		columns[2].strip_width = 20
		local geometry = layout.compute(160, 40, columns, { stack_below = 70, min_width = 50, folded_width = 6 })
		assert.equals(20, geometry.strips[1].width)
		assert.same({ 70, 70 }, { by_id(geometry).a.width, by_id(geometry).c.width })
		columns[2].strip_width = 3
		assert.equals(6, layout.compute(160, 40, three("others"), { min_width = 50, folded_width = 6 }).strips[1].width)
	end)

	it("counts the real width of the strips in the stacking math", function()
		assert.equals(120, layout.stack_threshold({ min_width = 50, total_columns = 3, open_columns = 2, strips_width = 20 }))
		local columns = three("others")
		columns[2].strip_width = 20
		assert.is_true(layout.compute(119, 40, columns, { stack_below = 70, min_width = 50 }).stacked)
		assert.is_false(layout.compute(120, 40, columns, { stack_below = 70, min_width = 50 }).stacked)
	end)

	it("keeps the open columns at min_width when the strips are too wide", function()
		local columns = three("others")
		columns[2].strip_width = 20
		local geometry = layout.compute(121, 40, columns, { stack_below = 70, min_width = 50, stacked = true })
		assert.is_true(geometry.stacked)
		local capped = layout.compute(130, 40, columns, { stack_below = 70, min_width = 50 })
		assert.is_true(capped.strips[1].width <= 20)
		assert.is_true(by_id(capped).a.width >= 50 and by_id(capped).c.width >= 50)
	end)

	it("lets a fold bring the columns back side by side", function()
		assert.is_true(layout.compute(120, 40, three(), { stack_below = 70, min_width = 50 }).stacked)
		assert.is_false(layout.compute(120, 40, three("others"), { stack_below = 70, min_width = 50 }).stacked)
	end)

	it("keeps every section of a folded column on one line when stacked", function()
		local columns = {
			column("mine", { "a" }),
			column("others", { "b", "c" }, true),
		}
		local geometry = layout.compute(60, 40, columns, { stack_below = 70, min_width = 50 })
		assert.is_true(geometry.stacked)
		assert.same({ "a" }, vim.tbl_map(function(r)
			return r.id
		end, geometry.sections))
		assert.same({ "b", "c" }, vim.tbl_map(function(r)
			return r.id
		end, geometry.collapsed))
		assert.same({}, geometry.strips)
		for _, rect in ipairs(geometry.collapsed) do
			assert.equals(1, rect.height)
		end
	end)

	it("never folds every column", function()
		local columns = { column("mine", { "a" }, true), column("others", { "b" }, true) }
		local geometry = layout.compute(160, 40, columns, { stack_below = 70, min_width = 50 })
		assert.same({}, geometry.strips)
		assert.is_not_nil(by_id(geometry).a)
		assert.is_not_nil(by_id(geometry).b)
	end)

	it("does not fold a column that is alone", function()
		local geometry = layout.compute(160, 40, { column("mine", { "a" }, true) }, { min_width = 50 })
		assert.same({}, geometry.strips)
		assert.same({ 0, 160 }, { by_id(geometry).a.col, by_id(geometry).a.width })
	end)

	it("leaves out a column with nothing in it", function()
		local geometry = layout.compute(160, 40, { column("mine", { "a" }), column("others", {}) }, {})
		assert.equals(1, #geometry.columns)
		assert.equals(160, by_id(geometry).a.width)
	end)

	it("lets the preview use the rows a strip does not need", function()
		local geometry = layout.compute(146, 40, three("others"), { stack_below = 70, min_width = 50 })
		assert.is_not_nil(geometry.preview)
		assert.equals(geometry.strips[1].height, 40 - 1 - geometry.preview.height)
	end)
end)

describe("dashboard_layout focused section", function()
	local NO_PREVIEW = { force = false }

	---@param count integer
	---@param wanted integer
	---@return PrsSlot[]
	local function many(count, wanted)
		local out = {}
		for i = 1, count do
			table.insert(out, { id = "s" .. i, wanted = wanted, collapsed_text = " ▸ s" .. i })
		end
		return out
	end

	---@param rects PrsRect[]
	---@return string[]
	local function ids(rects)
		return vim.tbl_map(function(rect)
			return rect.id
		end, rects)
	end

	it("opens in full, whatever room the others would want", function()
		local geometry = layout.compute(100, 30, { mine = many(3, 20) }, { focus = { "s2" }, preview = NO_PREVIEW })
		assert.same({ "s2" }, ids(geometry.sections))
		assert.equals(20, geometry.sections[1].height)
		assert.same({ "s1", "s3" }, ids(geometry.collapsed))
		assert.equals(0, #geometry.hidden)
	end)

	it("opens nothing else when everything fits", function()
		local geometry = layout.compute(100, 40, { mine = many(3, 5) }, { focus = { "s2" }, preview = NO_PREVIEW })
		assert.equals(3, #geometry.sections)
		assert.is_false(geometry.accordion)
	end)

	it("hides the lines furthest from the focused section first, with a +N hidden line", function()
		local geometry = layout.compute(100, 13, { mine = many(6, 8) }, { focus = { "s3" }, preview = NO_PREVIEW })
		assert.same({ "s3" }, ids(geometry.sections))
		assert.equals(8, geometry.sections[1].height)
		assert.same({ "s1", "s2", "s4" }, ids(geometry.collapsed))
		local hidden = vim.tbl_filter(function(label)
			return label.kind == "hidden"
		end, geometry.labels)
		assert.same({ "+2 hidden" }, vim.tbl_map(function(label)
			return label.text
		end, hidden))
		assert.is_true(geometry.accordion)
	end)

	it("keeps a rect for each hidden section, the nearest to the focused one first", function()
		local geometry = layout.compute(100, 13, { mine = many(6, 8) }, { focus = { "s3" }, preview = NO_PREVIEW })
		assert.same({ "s5", "s6" }, ids(geometry.hidden))
		local bottom = vim.tbl_filter(function(rect)
			return rect.id == "s5" or rect.id == "s6"
		end, geometry.hidden)
		assert.same({ "s5", "s6" }, ids(bottom))
		for _, rect in ipairs(geometry.hidden) do
			assert.is_true(rect.hidden and rect.collapsed)
		end
		local all = vim.list_extend(vim.list_extend({}, geometry.sections), geometry.collapsed)
		vim.list_extend(all, geometry.hidden)
		assert.equals("s5", layout.neighbor(all, "s4", "j"))
		assert.equals("s1", layout.neighbor(all, "s2", "k"))
	end)

	it("lets the focus walk down through the hidden sections, one by one", function()
		local all = function(focus)
			local geometry = layout.compute(100, 13, { mine = many(6, 8) }, { focus = { focus }, preview = NO_PREVIEW })
			local rects = vim.list_extend(vim.list_extend({}, geometry.sections), geometry.collapsed)
			return vim.list_extend(rects, geometry.hidden)
		end
		local at, seen = "s1", { "s1" }
		for _ = 1, 5 do
			at = assert(layout.neighbor(all(at), at, "j"))
			table.insert(seen, at)
		end
		assert.same({ "s1", "s2", "s3", "s4", "s5", "s6" }, seen)
	end)

	it("takes the whole column when taller than it, with no line of its own for the hidden ones", function()
		local geometry = layout.compute(100, 12, { mine = many(3, 30) }, { focus = { "s2" }, preview = NO_PREVIEW })
		assert.same({ "s2" }, ids(geometry.sections))
		assert.same({ 1, 11 }, { geometry.sections[1].row, geometry.sections[1].height })
		assert.equals(0, #geometry.collapsed)
		assert.equals(2, #geometry.hidden)
		for _, label in ipairs(geometry.labels) do
			assert.not_equals("hidden", label.kind)
		end
	end)

	it("never overlaps rows nor leaves the column", function()
		for _, focus in ipairs({ "s1", "s3", "s6" }) do
			for room = 4, 60 do
				local geometry =
					layout.compute(100, room + 1, { mine = many(6, 8) }, { focus = { focus }, preview = NO_PREVIEW })
				local used = {}
				local function take(row, height, what)
					for r = row, row + height - 1 do
						assert.is_nil(used[r], string.format("%s overlaps at %d (room %d)", what, r, room))
						assert.is_true(r >= 1 and r <= room, string.format("%s outside at %d (room %d)", what, r, room))
						used[r] = true
					end
				end
				for _, rect in ipairs(geometry.sections) do
					take(rect.row, rect.height, rect.id)
				end
				for _, label in ipairs(geometry.labels) do
					take(label.row, 1, label.id)
				end
			end
		end
	end)

	it("works in each column, side by side", function()
		local columns = { mine = many(4, 12), others = {} }
		for _, slot in ipairs(many(4, 12)) do
			slot.id = "o" .. slot.id
			table.insert(columns.others, slot)
		end
		local geometry =
			layout.compute(160, 16, columns, { stack_below = 120, focus = { "s2", "os3" }, preview = NO_PREVIEW })
		assert.is_false(geometry.stacked)
		assert.same({ "s2", "os3" }, ids(geometry.sections))
		assert.is_true(geometry.sections[1].height >= 12 and geometry.sections[2].height >= 12)
	end)

	it("works stacked", function()
		local geometry = layout.compute(100, 20, { mine = many(3, 8), others = {} }, { focus = { "s2" }, preview = NO_PREVIEW })
		assert.same({ "s2" }, ids(geometry.sections))
	end)

	it("shrinks the preview first", function()
		local geometry = layout.compute(100, 40, { mine = many(3, 12) }, { focus = { "s2" } })
		assert.is_not_nil(geometry.preview)
		assert.equals(12, geometry.sections[1].height)
	end)
end)
