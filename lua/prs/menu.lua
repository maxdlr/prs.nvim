local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

---@class PrsMenuItem
---@field label string
---@field icon string?
---@field color string? hex or highlight group for icon + label
---@field desc string? dimmed, after the label
---@field action fun()|false false: a separator / heading row

-- For every picker's `main`. On close, snacks focuses its "main" window, which by
-- default skips non-file buffers: from a PR buffer (acwrite) focus would land in another
-- window, and what the action opens or moves would happen there.
M.MAIN = { current = true }

-- The list's sign/prefix gutter plus breathing room.
local PAD_X = 8
-- Prompt line, its separator, one spare row.
local PAD_Y = 3

-- The "select" preset defaults to 80-100 columns and 40% of the screen, far too big
-- for a handful of short rows: sized to the content instead.
---@param title string
---@param rows string[] display text of every row
---@param color string?
function M.fit_layout(title, rows, color)
	local widest = vim.fn.strdisplaywidth(title) + 4
	for _, row in ipairs(rows) do
		widest = math.max(widest, vim.fn.strdisplaywidth(row))
	end
	local width = math.min(widest + PAD_X, math.max(20, vim.o.columns - 4))
	local height = math.min(#rows + PAD_Y, math.max(5, math.floor(vim.o.lines * 0.6)))

	local box = {
		width = width,
		min_width = width,
		max_width = width,
		height = height,
		min_height = height,
		max_height = height,
	}
	if color then
		local hl = ui.fg(color)
		box.wo = { winhighlight = "FloatBorder:" .. hl .. ",FloatTitle:" .. hl }
	end
	return { preset = "select", layout = box }
end

---@param chunks { [1]: string }[]
---@return string
local function chunks_text(chunks)
	return table.concat(vim.tbl_map(function(c)
		return c[1]
	end, chunks))
end

---Keeps the cursor off separator rows. In `on_change` rather than on the move keys, so
---every way of moving (the user's own keys, mouse, scrolling, the first row) is covered.
---@return fun(picker: snacks.Picker, item: snacks.picker.Item?)
local function skip_separators()
	local last = 0
	return function(picker, item)
		local list = picker.list
		local from = list.cursor
		if item and item.menu_item.action == false then
			local dir = from >= last and 1 or -1
			for _, step in ipairs({ dir, -dir }) do
				local i = from + step
				local candidate = list:get(i)
				while candidate and candidate.menu_item.action == false do
					i = i + step
					candidate = list:get(i)
				end
				if candidate then
					from = i
					list:view(i)
					break
				end
			end
		end
		last = from
	end
end

---@param title string
---@param items PrsMenuItem[]
---@param opts { border_color: string?, on_cancel: fun()?, focus: integer? }? focus: 1-based index of the row the cursor starts on
function M.open(title, items, opts)
	opts = opts or {}
	local picker_items = {}
	for i, item in ipairs(items) do
		table.insert(picker_items, {
			idx = i,
			-- Nothing to match in a separator or an explanation line: typing to filter
			-- hides them instead of picking letters out of them.
			text = item.action == false and "" or (item.label .. " " .. (item.desc or "")),
			menu_item = item,
		})
	end

	local function format(item)
		local entry = item.menu_item
		if entry.action == false then
			return { { entry.label, "Comment" } }
		end
		local hl = ui.fg(entry.color, "Normal")
		local chunks = {}
		if entry.icon then
			table.insert(chunks, { entry.icon .. "  ", hl })
		end
		table.insert(chunks, { entry.label, hl })
		if entry.desc then
			table.insert(chunks, { "  " .. entry.desc, "Comment" })
		end
		return chunks
	end

	local confirmed = false
	Snacks.picker.pick({
		source = "prs_menu",
		main = M.MAIN,
		title = title,
		items = picker_items,
		layout = M.fit_layout(title, vim.tbl_map(function(item)
			return chunks_text(format(item))
		end, picker_items), opts.border_color),
		sort = { fields = { "score:desc", "idx" } },
		format = format,
		-- Line numbers would count the separators as choices.
		win = { list = { wo = { number = false, relativenumber = false } } },
		on_change = skip_separators(),
		confirm = function(picker, item)
			if not item or item.menu_item.action == false then
				return
			end
			confirmed = true
			picker:close()
			vim.schedule(item.menu_item.action)
		end,
		on_show = function(picker)
			if opts.focus then
				picker.list:view(opts.focus)
			end
		end,
		on_close = function()
			if not confirmed and opts.on_cancel then
				vim.schedule(opts.on_cancel)
			end
		end,
	})
end

---Confirmation modal: `lines` explain what happens, the cursor starts on "Cancel" so
---a stray <CR> never confirms.
---@param title string
---@param lines string[]
---@param confirm_label string
---@param on_confirm fun()
function M.confirm(title, lines, confirm_label, on_confirm)
	local items = {}
	for _, line in ipairs(lines) do
		table.insert(items, { label = line, action = false })
	end
	table.insert(items, { label = "───────────", action = false })
	table.insert(items, { icon = style.ICONS.cancel, label = "Cancel", color = style.MENU.muted, action = function() end })
	table.insert(items, { icon = style.ICONS.confirm, label = confirm_label, color = style.MENU.danger, action = on_confirm })
	M.open(title, items, { focus = #lines + 2 })
end

---@class PrsChoice
---@field value string
---@field label string?
---@field color string? hex, shows a colored dot
---@field desc string?

-- <Tab> toggles, <CR> confirms the toggled set (or the current item when nothing is
-- toggled). `selected` values start toggled on, so untoggling one removes it.
---@param title string
---@param choices PrsChoice[]
---@param opts { multi: boolean?, selected: string[]?, border_color: string? }
---@param on_done fun(values: string[])
function M.choose(title, choices, opts, on_done)
	local selected = {}
	for _, value in ipairs(opts.selected or {}) do
		selected[value] = true
	end

	local items = {}
	for i, choice in ipairs(choices) do
		table.insert(items, {
			idx = i,
			text = choice.label or choice.value,
			choice = choice,
		})
	end

	local function format(item)
		local choice = item.choice
		local chunks = {}
		if choice.color then
			table.insert(chunks, { "● ", ui.fg(choice.color) })
		end
		table.insert(chunks, { choice.label or choice.value })
		if choice.desc then
			table.insert(chunks, { "  " .. choice.desc, "Comment" })
		end
		return chunks
	end

	local full_title = title .. (opts.multi and "  <Tab> toggle · <CR> apply" or "")
	Snacks.picker.pick({
		source = "prs_choose",
		main = M.MAIN,
		title = full_title,
		items = items,
		layout = M.fit_layout(full_title, vim.tbl_map(function(item)
			return chunks_text(format(item))
		end, items), opts.border_color),
		sort = { fields = { "score:desc", "idx" } },
		format = format,
		on_show = function(picker)
			if not opts.multi then
				return
			end
			local initial = vim.tbl_filter(function(item)
				return selected[item.choice.value]
			end, items)
			picker.list:set_selected(initial)
		end,
		confirm = function(picker, item)
			local values
			if opts.multi then
				local chosen = picker:selected()
				-- Nothing toggled at all (not even the preselection): take the cursor item.
				if #chosen == 0 and next(selected) == nil and item then
					chosen = { item }
				end
				values = vim.tbl_map(function(i)
					return i.choice.value
				end, chosen)
			else
				values = item and { item.choice.value } or {}
			end
			picker:close()
			vim.schedule(function()
				on_done(values)
			end)
		end,
	})
end

return M
