---Where the dashboard's floats go. Pure: sizes in, rectangles out. A rectangle is the
---float with its border, in cells of the host window.

local M = {}

---@class PrsRect
---@field id string
---@field row integer 0-based, in the host window
---@field col integer
---@field width integer border included
---@field height integer border included
---@field collapsed boolean? the section is on one line: no float, but the cursor can go to it

---@class PrsSlot
---@field id string
---@field wanted integer outer height that shows every row, virtual lines included
---@field column_title string? the title of the column, drawn on the row above the slot
---@field group_title string? the title of the group the slot starts, on the row above it
---@field empty string? a section with nothing in it: a one-row line with this text, after the others of its column, no float
---@field collapsed_text string? the line of the section when the column cannot hold it open
---@field collapsed_note string? faint, after `collapsed_text`: what changed in the section
---@field folded boolean? its column is folded: the section stays on one line, whatever the room

---A one-row title between the floats.
---@class PrsLabel
---@field id string
---@field kind 'column'|'group'|'empty'|'collapsed'|'hidden'
---@field text string
---@field note string? after the text, for a collapsed section
---@field row integer
---@field col integer
---@field width integer

---Room of a section that shows one line.
M.MIN_HEIGHT = 3
---Below this width the two columns become one.
M.MIN_TWO_COLUMNS = 70
M.PREVIEW_MIN = 4
M.PREVIEW_MAX = 12
---The header line.
M.HEADER = 1

---@param wanted integer[]
---@param room integer
---@param extra integer[]? rows each section needs besides the minimum, as of its titles
---@return integer[] heights 0 for the sections that don't fit
function M.allocate(wanted, room, extra)
	extra = extra or {}
	local mins, count, needed = {}, #wanted, 0
	for i = 1, count do
		mins[i] = M.MIN_HEIGHT + (extra[i] or 0)
		needed = needed + mins[i]
	end
	wanted = vim.tbl_map(function(height)
		return math.max(height, M.MIN_HEIGHT)
	end, wanted)
	for i = 1, #wanted do
		wanted[i] = math.max(wanted[i], mins[i])
	end
	while count > 0 and needed > room do
		needed = needed - mins[count]
		count = count - 1
	end
	local heights = {}
	for i = 1, #wanted do
		heights[i] = i <= count and mins[i] or 0
	end
	local left = room - needed
	local grew = true
	while left > 0 and grew do
		grew = false
		for i = 1, count do
			if left > 0 and heights[i] < wanted[i] then
				heights[i] = heights[i] + 1
				left = left - 1
				grew = true
			end
		end
	end
	return heights
end

---Rows the preview takes when nothing makes it shrink.
---@param height integer host window height
---@param min_height integer
---@return integer
function M.preview_wanted(height, min_height)
	return math.max(min_height, math.min(M.PREVIEW_MAX, math.floor(height / 3)))
end

---@param slot PrsSlot
---@return integer
local function wanted_of(slot)
	if slot.folded then
		return 1
	end
	return math.max(slot.wanted, M.MIN_HEIGHT)
end

---@param slot PrsSlot
---@param drop_groups boolean?
---@return integer rows of the titles drawn above the slot
local function title_rows(slot, drop_groups)
	return (slot.column_title and 1 or 0) + ((slot.group_title and not drop_groups and not slot.folded) and 1 or 0)
end

---What a column asks for.
---@param slots PrsSlot[]
---@return integer full rows with every section open, titles included
---@return integer least rows with every section on one line, one of them open at the minimum
local function needs(slots)
	local full, least, open = 0, 0, false
	for _, slot in ipairs(slots) do
		if slot.empty then
			full, least = full + 1, least + 1
		else
			full = full + wanted_of(slot) + title_rows(slot)
			least = least + 1 + title_rows(slot, true)
			open = open or not slot.folded
		end
	end
	return full, open and (least + M.MIN_HEIGHT - 1) or least
end

---@class PrsStackOut
---@field sections PrsRect[]
---@field labels PrsLabel[]
---@field collapsed PrsRect[] the sections on one line: they have a row, and no float
---@field hidden PrsRect[] the sections left out for lack of room: a rect to reach them, nearest to the focused one first

---The slots of a column, as an accordion. When every section fits open, they are. When not, the
---focused section (the first of `focus` in the column, else the first slot) opens in full, never
---cropped, and every other section is one line. When the focused section and the lines do not fit,
---the titles of the groups go, then the lines furthest from the focused section hide, each run of
---them behind a `+N hidden` line: their rects stay in `out.hidden`, so a move can reach them. A
---focused section taller than the column takes the column, and its float shows `+N more`; the
---hidden lines then have no row of their own.
---@param out PrsStackOut
---@param slots PrsSlot[]
---@param col integer
---@param width integer
---@param top integer
---@param room integer
---@param focus string[]? ids that open first
local function stack(out, slots, col, width, top, room, focus)
	local column, empties = {}, {}
	for _, slot in ipairs(slots) do
		table.insert(slot.empty and empties or column, slot)
	end
	room = math.max(0, room - #empties)

	local focused
	for _, id in ipairs(focus or {}) do
		for i, slot in ipairs(column) do
			if slot.id == id and not slot.folded then
				focused = focused or i
			end
		end
	end
	if not focused then
		for i, slot in ipairs(column) do
			if not slot.folded then
				focused = i
				break
			end
		end
	end

	local visible = {}
	for i = 1, #column do
		visible[i] = true
	end
	local drop_groups, hidden_lines = false, true
	---Rows of the column with the focused section at `focused_rows`: the lines, the titles, and one
	---line (with the column title of its first section) for each run of hidden sections.
	local function cost(focused_rows)
		local total, in_run = 0, false
		for i, slot in ipairs(column) do
			if visible[i] then
				in_run = false
				total = total + (i == focused and focused_rows or 1) + title_rows(slot, drop_groups)
			else
				if hidden_lines then
					total = total + (in_run and 0 or 1) + (slot.column_title and 1 or 0)
				end
				in_run = true
			end
		end
		return total
	end
	local function full()
		local total = 0
		for _, slot in ipairs(column) do
			total = total + wanted_of(slot) + title_rows(slot)
		end
		return total
	end

	local accordion = full() > room
	local heights = {}
	if accordion then
		local wanted = focused and wanted_of(column[focused]) or 1
		if cost(wanted) > room then
			drop_groups = true
		end
		while cost(wanted) > room do
			local far, far_distance
			for i in ipairs(column) do
				if visible[i] and i ~= focused then
					local distance = focused and math.abs(i - focused) or (#column - i + 1)
					if not far_distance or distance > far_distance or (distance == far_distance and i > far) then
						far, far_distance = i, distance
					end
				end
			end
			if not far then
				break
			end
			visible[far] = false
		end
		if cost(wanted) > room then
			hidden_lines = false
		end
		for i = 1, #column do
			heights[i] = visible[i] and 1 or 0
		end
		if focused then
			heights[focused] = math.max(M.MIN_HEIGHT, math.min(wanted, room - (cost(0))))
		end
	else
		for i, slot in ipairs(column) do
			heights[i] = wanted_of(slot)
		end
	end

	local row = top
	local function emit_title(slot, kind)
		local text = slot[kind .. "_title"]
		if text then
			table.insert(out.labels, {
				id = kind .. ":" .. slot.id,
				kind = kind,
				text = text,
				row = row,
				col = col,
				width = width,
			})
			row = row + 1
		end
	end
	local i = 1
	while i <= #column do
		local slot = column[i]
		if visible[i] then
			emit_title(slot, "column")
			if not drop_groups and not slot.folded then
				emit_title(slot, "group")
			end
			if heights[i] >= M.MIN_HEIGHT then
				table.insert(out.sections, { id = slot.id, row = row, col = col, width = width, height = heights[i] })
				row = row + heights[i]
			else
				table.insert(out.labels, {
					id = "collapsed:" .. slot.id,
					kind = "collapsed",
					text = slot.collapsed_text or (" ▸ " .. slot.id),
					note = slot.collapsed_note,
					row = row,
					col = col,
					width = width,
				})
				table.insert(
					out.collapsed,
					{ id = slot.id, row = row, col = col, width = width, height = 1, collapsed = true }
				)
				row = row + 1
			end
			i = i + 1
		else
			local last = i
			while last < #column and not visible[last + 1] do
				last = last + 1
			end
			if hidden_lines then
				emit_title(slot, "column")
			end
			local after = focused and i > focused
			local at = row
			if hidden_lines then
				table.insert(out.labels, {
					id = "hidden:" .. slot.id,
					kind = "hidden",
					text = string.format("+%d hidden", last - i + 1),
					row = row,
					col = col,
					width = width,
				})
				row = row + 1
			else
				at = after and (top + room) or (top - 1)
			end
			local rects = {}
			for k = i, last do
				table.insert(rects, { id = column[k].id, row = at, col = col, width = width, height = 1, collapsed = true, hidden = true })
			end
			if not after then
				rects = vim.fn.reverse(rects)
			end
			vim.list_extend(out.hidden, rects)
			i = last + 1
		end
	end
	for _, slot in ipairs(empties) do
		local id = "empty:" .. slot.id
		table.insert(out.labels, { id = id, kind = "empty", text = slot.empty, row = row, col = col, width = width })
		row = row + 1
	end
end

---Columns of hysteresis: once stacked, the two columns come back only this far past the breakpoint.
M.HYSTERESIS = 2

---Preview height of `dashboard.preview.min_height` unless the options say otherwise.
M.PREVIEW_MIN_HEIGHT = 8

---@class PrsPreviewOptions
---@field min_height integer? rows the preview shrinks to before a section is collapsed (default `PREVIEW_MIN_HEIGHT`)
---@field hide_when_small boolean? when the sections still do not fit with the preview at its minimum, the preview goes
---@field force boolean? `true`: shown whatever its size (the `P` key); `false`: hidden

---@class PrsLayoutOptions
---@field stack_below integer? width under which several columns become one (default `MIN_TWO_COLUMNS`)
---@field min_width integer? least width of an open column: under it the columns stack (default none)
---@field folded_width integer? least width of the strip of a folded column (default `FOLDED_WIDTH`)
---@field strips_width integer? width of all the strips together, when some are wider than `folded_width`
---@field total_columns integer? how many columns there are (default 2)
---@field open_columns integer? how many are not folded (default `total_columns`)
---@field stacked boolean? the layout of the last draw, which the hysteresis keeps
---@field focus string[]? section ids that open first when a column cannot show every section open: the focused one first, then the last one of each other column
---@field preview PrsPreviewOptions?

---Width of the strip of a folded column.
M.FOLDED_WIDTH = 6

---The width under which the columns become one: `stack_below` as soon as there are two columns,
---and what the open columns need at `min_width` each, with a strip for each folded one.
---@param opts PrsLayoutOptions?
---@return integer
function M.stack_threshold(opts)
	opts = opts or {}
	local total = opts.total_columns or 2
	local open = opts.open_columns or total
	local below = total >= 2 and (opts.stack_below or M.MIN_TWO_COLUMNS) or 0
	local strips = opts.strips_width or (total - open) * (opts.folded_width or M.FOLDED_WIDTH)
	return math.max(below, (opts.min_width or 0) * open + strips)
end

---One column from `stack_threshold` columns of width. A layout that is stacked already stays so
---until `HYSTERESIS` more, so a window resized one column at the breakpoint does not flicker.
---@param width integer
---@param opts PrsLayoutOptions?
---@return boolean
function M.is_stacked(width, opts)
	local below = M.stack_threshold(opts)
	if opts and opts.stacked then
		return width < below + M.HYSTERESIS
	end
	return width < below
end

---@class PrsLayoutColumn
---@field name string
---@field slots PrsSlot[]
---@field folded boolean? a strip when the columns are side by side, a line a section when stacked
---@field strip_width integer? what its strip needs to show the name whole, when folded

---@class PrsColumnRect
---@field name string
---@field col integer
---@field width integer
---@field folded boolean

---@class PrsStrip
---@field id string `column:<name>`
---@field name string
---@field row integer
---@field col integer
---@field width integer
---@field height integer

---@class PrsGeometry
---@field stacked boolean one column: the columns of the data one under the other
---@field sections PrsRect[] the sections that are open, in the order of the slots: each one is a float
---@field collapsed PrsRect[] the sections on one line (`collapsed`, one row high): a label, no float
---@field hidden PrsRect[] the sections left out for lack of room, to move to: the nearest to the focused one first
---@field labels PrsLabel[] the titles of the columns and groups, the collapsed sections and the empty ones
---@field columns PrsColumnRect[] the columns that have sections, in order
---@field strips PrsStrip[] the folded columns, side by side only: a float with no section in it
---@field preview PrsRect?
---@field accordion boolean some section is on one line because the column could not hold them all open

---@param columns PrsLayoutColumn[]|{ mine: PrsSlot[]?, others: PrsSlot[]? }
---@return PrsLayoutColumn[] the columns that have slots
local function normalize(columns)
	local list = columns
	if columns[1] == nil then
		list = { { name = "mine", slots = columns.mine or {} }, { name = "others", slots = columns.others or {} } }
	end
	return vim.tbl_filter(function(column)
		return #column.slots > 0
	end, list)
end

---The preview shrinks first, down to `preview.min_height`; then the sections collapse (see `stack`),
---and the preview goes when `hide_when_small` says so. `preview.force` has the last word.
---Side by side, the columns share the width, except the folded ones, which are strips of
---at least `folded_width`, wider for a long name, never so wide that an open column falls under
---`min_width`. Stacked, the sections of a folded column stay on one line.
---@param width integer host window width
---@param height integer host window height
---@param columns PrsLayoutColumn[]|{ mine: PrsSlot[]?, others: PrsSlot[]? } the columns, in order
---@param opts PrsLayoutOptions?
---@return PrsGeometry
function M.compute(width, height, columns, opts)
	opts = opts or {}
	local options = opts.preview or {}
	local list = normalize(columns)
	local open = 0
	for _, column in ipairs(list) do
		open = open + (column.folded and 0 or 1)
	end
	if open == 0 then
		for _, column in ipairs(list) do
			column.folded = false
		end
		open = #list
	end
	local folded_width = opts.folded_width or M.FOLDED_WIDTH
	local wanted, strips_width = {}, 0
	for _, column in ipairs(list) do
		if column.folded then
			wanted[column.name] = math.max(folded_width, column.strip_width or 0)
			strips_width = strips_width + wanted[column.name]
		end
	end
	local stacked = M.is_stacked(
		width,
		vim.tbl_extend("force", opts, {
			total_columns = #list,
			open_columns = open,
			folded_width = folded_width,
			strips_width = strips_width,
		})
	)
	---@type { slots: PrsSlot[], col: integer, width: integer }[]
	local blocks, rects, strips = {}, {}, {}
	if stacked or #list <= 1 then
		local slots = {}
		for _, column in ipairs(list) do
			for _, slot in ipairs(column.slots) do
				slots[#slots + 1] = column.folded and #list > 1 and vim.tbl_extend("force", slot, { folded = true }) or slot
			end
			table.insert(rects, { name = column.name, col = 0, width = width, folded = column.folded == true })
		end
		blocks[1] = { slots = slots, col = 0, width = width }
	else
		local spare = width - (opts.min_width or 0) * open - strips_width
		while spare < 0 do
			local widest
			for name, strip in pairs(wanted) do
				if strip > folded_width and (not widest or strip > wanted[widest]) then
					widest = name
				end
			end
			if not widest then
				break
			end
			wanted[widest] = wanted[widest] - 1
			strips_width, spare = strips_width - 1, spare + 1
		end
		local room = width - strips_width
		local base, col, seen = math.floor(room / open), 0, 0
		for _, column in ipairs(list) do
			local wide = wanted[column.name] or 0
			if column.folded then
				table.insert(strips, { id = "column:" .. column.name, name = column.name, row = M.HEADER, col = col, width = wide })
			else
				seen = seen + 1
				wide = seen == open and (room - base * (open - 1)) or base
				table.insert(blocks, { slots = column.slots, col = col, width = wide })
			end
			table.insert(rects, { name = column.name, col = col, width = wide, folded = column.folded == true })
			col = col + wide
		end
	end

	local avail = height - M.HEADER
	local full, least = 0, 0
	for _, block in ipairs(blocks) do
		local block_full, block_least = needs(block.slots)
		full, least = math.max(full, block_full), math.max(least, block_least)
	end
	local preview_height = 0
	if options.force ~= false then
		local min_height = options.min_height or M.PREVIEW_MIN_HEIGHT
		preview_height = M.preview_wanted(height, min_height)
		preview_height = math.min(preview_height, math.max(min_height, avail - full))
		if options.hide_when_small and options.force ~= true and avail - preview_height < full then
			preview_height = 0
		end
		preview_height = math.min(preview_height, avail - least)
		if preview_height < M.PREVIEW_MIN then
			preview_height = 0
		end
	end

	local out = { sections = {}, labels = {}, collapsed = {}, hidden = {} }
	for _, block in ipairs(blocks) do
		stack(out, block.slots, block.col, block.width, M.HEADER, avail - preview_height, opts.focus)
	end
	for _, strip in ipairs(strips) do
		strip.height = avail - preview_height
	end
	local preview = preview_height > 0
			and { id = "preview", row = height - preview_height, col = 0, width = width, height = preview_height }
		or nil
	return {
		sections = out.sections,
		collapsed = out.collapsed,
		hidden = out.hidden,
		labels = out.labels,
		columns = rects,
		strips = strips,
		preview = preview,
		stacked = stacked,
		accordion = #out.collapsed > 0 or #out.hidden > 0,
	}
end

---@param prs PrsInboxPr[]
---@return PrsInboxPr[] the same PRs, a repo after the other: repos in order of first appearance
function M.group_by_repo(prs)
	local order, by_repo = {}, {}
	for _, pr in ipairs(prs) do
		if not by_repo[pr.repo] then
			by_repo[pr.repo] = {}
			table.insert(order, pr.repo)
		end
		table.insert(by_repo[pr.repo], pr)
	end
	local grouped = {}
	for _, repo in ipairs(order) do
		vim.list_extend(grouped, by_repo[repo])
	end
	return grouped
end

---@class PrsStackEntry
---@field repo string
---@field pr PrsInboxPr
---@field prefix string the glyphs of the stack before the title, "" for a root
---@field depth integer
---@field context boolean a parent the section does not hold, shown only for its children
---@field parent PrsInboxPr? the PR it is based on, when that one is open too
---@field position integer? place in its stack, from 1 (none for a PR alone)
---@field total integer? size of its stack

---@param pr PrsInboxPr
---@return string
local function pr_key(pr)
	return pr.repo .. "#" .. pr.number
end

---@class PrsStackNode
---@field pr PrsInboxPr
---@field context boolean
---@field parent PrsInboxPr?
---@field children PrsStackNode[]

---@param node PrsStackNode
---@param trail string
---@param is_last boolean
---@param depth integer
---@param out PrsStackEntry[]
local function walk(node, trail, is_last, depth, out)
	local prefix = depth > 0 and (trail .. (is_last and "└─ " or "├─ ")) or ""
	table.insert(out, {
		repo = node.pr.repo,
		pr = node.pr,
		prefix = prefix,
		depth = depth,
		context = node.context,
		parent = node.parent,
	})
	local below = depth > 0 and (trail .. (is_last and "   " or "│  ")) or ""
	for i, child in ipairs(node.children) do
		walk(child, below, i == #node.children, depth + 1, out)
	end
end

---Puts each PR under the one whose branch it is based on (`base` is the `head` of another open PR
---of the repo): the parent first, its children right after, one level more indented each time.
---A parent the section does not hold comes first as a context row, once, above its children. The
---rest keeps its order, a repo after the other (repos in order of first appearance).
---@param prs PrsInboxPr[] the section, in order
---@param known PrsInboxPr[] every PR the dashboard holds: where the parents are looked for
---@return PrsStackEntry[]
function M.stack(prs, known)
	local by_head, held = {}, {}
	for _, pr in ipairs(known) do
		local head = pr.repo .. "\0" .. (pr.head or "")
		if (pr.head or "") ~= "" and not by_head[head] then
			by_head[head] = pr
		end
	end
	for _, pr in ipairs(prs) do
		held[pr_key(pr)] = pr
	end
	local nodes, roots = {}, {}
	local function add(pr, parent)
		local key = pr_key(pr)
		if nodes[key] then
			return
		end
		local node = { pr = held[key] or pr, context = held[key] == nil, parent = parent, children = {} }
		nodes[key] = node
		table.insert(parent and nodes[pr_key(parent)].children or roots, node)
	end
	for _, pr in ipairs(prs) do
		local chain, seen, current = {}, {}, pr
		while current and not seen[pr_key(current)] do
			seen[pr_key(current)] = true
			table.insert(chain, 1, current)
			current = by_head[current.repo .. "\0" .. (current.base or "")]
		end
		for i, ancestor in ipairs(chain) do
			add(ancestor, chain[i - 1])
		end
	end
	local out = {}
	for _, root in ipairs(roots) do
		local first = #out + 1
		walk(root, "", true, 0, out)
		if #out > first then
			for i = first, #out do
				out[i].position, out[i].total = i - first + 1, #out - first + 1
			end
		end
	end
	return M.group_by_repo(out) --[[@as PrsStackEntry[] ]]
end

---@alias PrsLineAbove { kind: 'repo'|'rule'|'age'|'blank'|'description', repo: string?, text: string?, count: integer?, gutter: string|false? }

---The virtual lines above each row of a section: an empty line and then the repo header before the
---first PR of a repo (no empty line at the top of the section), the rule between two PRs of one
---repo (none before the child of a stack), and the age step before the first row under a week
---old when rows a week old or more come before it in its repo (on a row that would get a rule, the
---step takes its place). A context row is skipped by the age step.
---@param entries { repo: string, old: boolean, depth: integer?, context: boolean?, folded: boolean? }[] the rows, grouped by repo; a folded one stands for a whole repo and has no header
---@return PrsLineAbove[][] above by row
function M.plan(entries)
	local above, old_before = {}, {}
	for i, entry in ipairs(entries) do
		above[i] = {}
		local new_repo = i == 1 or entries[i - 1].repo ~= entry.repo
		if new_repo then
			if i > 1 then
				table.insert(above[i], { kind = "blank" })
			end
			if not entry.folded then
				table.insert(above[i], { kind = "repo", repo = entry.repo })
			end
		end
		local crossing = not entry.context and old_before[entry.repo] == true and not entry.old
		if crossing then
			table.insert(above[i], { kind = "age" })
		elseif not new_repo and (entry.depth or 0) == 0 then
			table.insert(above[i], { kind = "rule" })
		end
		if not entry.context then
			old_before[entry.repo] = entry.old
		end
	end
	return above
end

---@param above PrsLineAbove[][]
---@return integer rows the section takes on screen with every row shown
function M.screen_rows(above)
	local rows = #above
	for _, lines in ipairs(above) do
		rows = rows + #lines
	end
	return rows
end

---What goes first when a float is shorter than its rows, the least useful first.
local STRIP_ORDER = { "description", "age", "blank", "rule", "repo" }

---Takes the virtual lines off a section, a kind after the other and from the bottom up, until it fits
---`height` rows or has none left: the rows of the PRs are never touched. Strips rather than shrinks:
---the focused section keeps every PR in view, and no scroll is needed while the PRs themselves fit.
---@param above PrsLineAbove[][]
---@param height integer inner height of the float
---@return PrsLineAbove[][] above the same lists when they fit already, else a copy without the stripped lines
function M.strip(above, height)
	local rows = M.screen_rows(above)
	if rows <= height then
		return above
	end
	local out = vim.tbl_map(function(lines)
		return vim.list_slice(lines)
	end, above)
	for _, kind in ipairs(STRIP_ORDER) do
		for i = #out, 1, -1 do
			for j = #out[i], 1, -1 do
				if rows > height and out[i][j].kind == kind then
					table.remove(out[i], j)
					rows = rows - 1
				end
			end
		end
		if rows <= height then
			break
		end
	end
	return out
end

---How many rows a float of `height` rows cuts off. When some do, the footer `+N more` takes
---the last row of the float, under the last row that fits.
---@param above PrsLineAbove[][]
---@param height integer inner height of the float
---@return integer hidden
---@return integer shown rows above the footer, at least one
function M.overflow(above, height)
	if M.screen_rows(above) <= height then
		return 0, #above
	end
	local used, shown = 0, 0
	for i, lines in ipairs(above) do
		if used + #lines + 1 > height - 1 then
			break
		end
		used = used + #lines + 1
		shown = i
	end
	shown = math.max(shown, 1)
	return #above - shown, shown
end

---@alias PrsDirection 'h'|'j'|'k'|'l'

---@param a PrsRect
---@param b PrsRect
---@return integer cells shared on the vertical axis
local function overlap_rows(a, b)
	return math.max(0, math.min(a.row + a.height, b.row + b.height) - math.max(a.row, b.row))
end

---@param a PrsRect
---@param b PrsRect
---@return integer cells shared on the horizontal axis
local function overlap_cols(a, b)
	return math.max(0, math.min(a.col + a.width, b.col + b.width) - math.max(a.col, b.col))
end

---The rectangle a move leads to, nil at the edge.
---@param rects PrsRect[]
---@param id string current
---@param direction PrsDirection
---@return string?
function M.neighbor(rects, id, direction)
	local current
	for _, rect in ipairs(rects) do
		if rect.id == id then
			current = rect
		end
	end
	if not current then
		return nil
	end
	local best, best_score
	for _, rect in ipairs(rects) do
		local score
		if rect.id ~= id then
			if direction == "l" and rect.col >= current.col + current.width then
				score = { rect.col, -overlap_rows(current, rect), math.abs(rect.row - current.row) }
			elseif direction == "h" and rect.col + rect.width <= current.col then
				score = { -(rect.col + rect.width), -overlap_rows(current, rect), math.abs(rect.row - current.row) }
			elseif
				direction == "j"
				and rect.row >= current.row + current.height
				and overlap_cols(current, rect) > 0
			then
				score = { rect.row, -overlap_cols(current, rect), 0 }
			elseif direction == "k" and rect.row + rect.height <= current.row and overlap_cols(current, rect) > 0 then
				score = { -(rect.row + rect.height), -overlap_cols(current, rect), 0 }
			end
		end
		if score then
			local better = not best_score
			if best_score then
				for i = 1, 3 do
					if score[i] ~= best_score[i] then
						better = score[i] < best_score[i]
						break
					end
				end
			end
			if better then
				best, best_score = rect.id, score
			end
		end
	end
	return best
end

return M
