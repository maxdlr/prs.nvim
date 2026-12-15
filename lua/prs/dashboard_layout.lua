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
---@field wanted integer outer height that shows every row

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
---@return integer[] heights 0 for the sections that don't fit
function M.allocate(wanted, room)
	wanted = vim.tbl_map(function(height)
		return math.max(height, M.MIN_HEIGHT)
	end, wanted)
	local count = #wanted
	while count > 0 and count * M.MIN_HEIGHT > room do
		count = count - 1
	end
	local heights = {}
	for i = 1, #wanted do
		heights[i] = i <= count and M.MIN_HEIGHT or 0
	end
	local left = room - count * M.MIN_HEIGHT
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
---@param column PrsSlot[]
---@param col integer
---@param width integer
---@param top integer
---@param room integer
local function stack(rects, column, col, width, top, room)
	local heights = M.allocate(
		vim.tbl_map(function(slot)
			return slot.wanted
		end, column),
		room
	)
	local row = top
	for i, slot in ipairs(column) do
		if heights[i] > 0 then
			table.insert(rects, { id = slot.id, row = row, col = col, width = width, height = heights[i] })
			row = row + heights[i]
		end
	end
end

---@class PrsGeometry
---@field sections PrsRect[] in the order of the slots
---@field preview PrsRect?

---@param width integer host window width
---@param height integer host window height
---@param columns { mine: PrsSlot[], others: PrsSlot[] } the sections shown, top to bottom
---@return PrsGeometry
function M.compute(width, height, columns)
	local preview_height = M.preview_height(height)
	local room = height - M.HEADER - preview_height
	local sections = {}
	local mine, others = columns.mine, columns.others
	if width < M.MIN_TWO_COLUMNS then
		local both = vim.list_extend(vim.list_extend({}, mine), others)
		stack(sections, both, 0, width, M.HEADER, room)
	elseif #mine == 0 or #others == 0 then
		stack(sections, #mine > 0 and mine or others, 0, width, M.HEADER, room)
	else
		local left = math.floor(width / 2)
		stack(sections, mine, 0, left, M.HEADER, room)
		stack(sections, others, left, width - left, M.HEADER, room)
	end
	local preview = preview_height > 0
			and { id = "preview", row = height - preview_height, col = 0, width = width, height = preview_height }
		or nil
	return { sections = sections, preview = preview }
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
