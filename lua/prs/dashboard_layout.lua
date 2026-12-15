---Where the dashboard's floats go. Pure: sizes in, rectangles out. A rectangle is the
---float with its border, in cells of the host window.

local M = {}

---@class PrsRect
---@field id string
---@field row integer 0-based, in the host window
---@field col integer
---@field width integer border included
---@field height integer border included

---@class PrsSlot
---@field id string
---@field wanted integer outer height that shows every row, virtual lines included
---@field column_title string? the title of the column, drawn on the row above the slot
---@field group_title string? the title of the group the slot starts, on the row above it

---A one-row title between the floats.
---@class PrsLabel
---@field id string
---@field kind 'column'|'group'
---@field text string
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

---@param height integer host window height
---@return integer outer height of the preview, 0 when there is no room
function M.preview_height(height)
	local wanted = math.max(M.PREVIEW_MIN, math.min(M.PREVIEW_MAX, math.floor(height / 3)))
	if height - M.HEADER - wanted < M.MIN_HEIGHT then
		return 0
	end
	return wanted
end

---@param rects PrsRect[]
---@param labels PrsLabel[]
---@param column PrsSlot[]
---@param col integer
---@param width integer
---@param top integer
---@param room integer
local function stack(rects, labels, column, col, width, top, room)
	local wanted, extra = {}, {}
	for i, slot in ipairs(column) do
		extra[i] = (slot.column_title and 1 or 0) + (slot.group_title and 1 or 0)
		wanted[i] = slot.wanted + extra[i]
	end
	local heights = M.allocate(wanted, room, extra)
	local row = top
	for i, slot in ipairs(column) do
		if heights[i] > 0 then
			for _, kind in ipairs({ "column", "group" }) do
				local text = slot[kind .. "_title"]
				if text then
					local id = kind .. ":" .. slot.id
					table.insert(labels, { id = id, kind = kind, text = text, row = row, col = col, width = width })
					row = row + 1
				end
			end
			local height = heights[i] - extra[i]
			table.insert(rects, { id = slot.id, row = row, col = col, width = width, height = height })
			row = row + height
		end
	end
end

---Columns of hysteresis: once stacked, the two columns come back only this far past the breakpoint.
M.HYSTERESIS = 2

---@class PrsLayoutOptions
---@field stack_below integer? width under which the two columns become one (default `MIN_TWO_COLUMNS`)
---@field stacked boolean? the layout of the last draw, which the hysteresis keeps

---Two columns from `stack_below` columns of width. A layout that is stacked already stays so
---until `stack_below + HYSTERESIS`, so a window resized one column at the breakpoint does not flicker.
---@param width integer
---@param opts PrsLayoutOptions?
---@return boolean
function M.is_stacked(width, opts)
	local below = opts and opts.stack_below or M.MIN_TWO_COLUMNS
	if opts and opts.stacked then
		return width < below + M.HYSTERESIS
	end
	return width < below
end

---@class PrsGeometry
---@field stacked boolean one column: the two columns of the data one under the other
---@field sections PrsRect[] in the order of the slots
---@field labels PrsLabel[] the titles of the columns and groups
---@field preview PrsRect?

---@param width integer host window width
---@param height integer host window height
---@param columns { mine: PrsSlot[], others: PrsSlot[] } the sections shown, top to bottom
---@param opts PrsLayoutOptions?
---@return PrsGeometry
function M.compute(width, height, columns, opts)
	local preview_height = M.preview_height(height)
	local room = height - M.HEADER - preview_height
	local sections, labels = {}, {}
	local mine, others = columns.mine, columns.others
	local stacked = M.is_stacked(width, opts)
	if stacked then
		local both = vim.list_extend(vim.list_extend({}, mine), others)
		stack(sections, labels, both, 0, width, M.HEADER, room)
	elseif #mine == 0 or #others == 0 then
		stack(sections, labels, #mine > 0 and mine or others, 0, width, M.HEADER, room)
	else
		local left = math.floor(width / 2)
		stack(sections, labels, mine, 0, left, M.HEADER, room)
		stack(sections, labels, others, left, width - left, M.HEADER, room)
	end
	local preview = preview_height > 0
			and { id = "preview", row = height - preview_height, col = 0, width = width, height = preview_height }
		or nil
	return { sections = sections, labels = labels, preview = preview, stacked = stacked }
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

---@alias PrsLineAbove { kind: 'repo'|'rule'|'age', repo: string? }

---The virtual lines above each row of a section: the repo header before the first PR of a
---repo, the rule between two PRs of one repo, and the age step before the first row a week
---old when rows come before it (on a row that would get a rule, the step takes its place).
---@param entries { repo: string, old: boolean }[] the rows, grouped by repo
---@return PrsLineAbove[][] above by row
function M.plan(entries)
	local first_old
	for i, entry in ipairs(entries) do
		if entry.old then
			first_old = i
			break
		end
	end
	local above = {}
	for i, entry in ipairs(entries) do
		above[i] = {}
		local new_repo = i == 1 or entries[i - 1].repo ~= entry.repo
		if new_repo then
			table.insert(above[i], { kind = "repo", repo = entry.repo })
		end
		if i == first_old and i > 1 then
			table.insert(above[i], { kind = "age" })
		elseif not new_repo then
			table.insert(above[i], { kind = "rule" })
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
