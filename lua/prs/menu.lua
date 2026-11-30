-- Snacks-picker menus: the colored action menus (launcher, PR buffer <CR>) and the
-- choice pickers used to edit metadata.

local ui = require("prs.ui")

local M = {}

---@class PrsMenuItem
---@field label string
---@field icon string?
---@field color string? hex or highlight group for icon + label
---@field desc string? dimmed, after the label
---@field action fun()|false false: a separator / heading row

-- Border and title in `color` on the picker's outer box.
---@param color string?
local function layout_with_border(color)
	local layout = { preset = "select" }
	if color then
		local hl = ui.fg(color)
		layout.layout = {
			wo = {
				winhighlight = "FloatBorder:" .. hl .. ",FloatTitle:" .. hl,
			},
		}
	end
	return layout
end

---@param title string
---@param items PrsMenuItem[]
---@param opts { border_color: string?, on_cancel: fun()? }?
function M.open(title, items, opts)
	opts = opts or {}
	local picker_items = {}
	for i, item in ipairs(items) do
		table.insert(picker_items, {
			idx = i,
			text = item.label .. " " .. (item.desc or ""),
			menu_item = item,
		})
	end

	local confirmed = false
	Snacks.picker.pick({
		source = "prs_menu",
		title = title,
		items = picker_items,
		layout = layout_with_border(opts.border_color),
		sort = { fields = { "score:desc", "idx" } },
		format = function(item)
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
		end,
		confirm = function(picker, item)
			if not item or item.menu_item.action == false then
				return
			end
			confirmed = true
			picker:close()
			vim.schedule(item.menu_item.action)
		end,
		on_close = function()
			if not confirmed and opts.on_cancel then
				vim.schedule(opts.on_cancel)
			end
		end,
	})
end

---@class PrsChoice
---@field value string
---@field label string?
---@field color string? hex, shows a colored dot
---@field desc string?

-- Pick one or more values. <Tab> toggles, <CR> confirms the toggled set (or the
-- current item when nothing is toggled). `selected` values start toggled on, so
-- untoggling one removes it.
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

	Snacks.picker.pick({
		source = "prs_choose",
		title = title .. (opts.multi and "  <Tab> toggle · <CR> apply" or ""),
		items = items,
		layout = layout_with_border(opts.border_color),
		sort = { fields = { "score:desc", "idx" } },
		format = function(item)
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
		end,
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
