---Maps the `dashboard.*` options onto legolar.nvim options and builds the legolar tree of the dashboard.
---The one place that knows both shapes.

local config = require("prs.config")
local layout = require("legolar.layout")

local M = {}

---Room of a section that shows one line.
M.MIN_HEIGHT = 3
---Least preview, below which it goes.
M.PREVIEW_MIN = 4
---The header line.
M.HEADER = 1
---Columns of hysteresis: once stacked, the columns come back only this far past the breakpoint.
M.HYSTERESIS = 2
---Preview height of `dashboard.preview.min_height` unless the options say otherwise.
M.PREVIEW_MIN_HEIGHT = 8

---Under the pickers and hover floats of other plugins, which sit at 50.
M.ZINDEX = 20

---The `dashboard.*` options as legolar options, with the look and behavior the dashboard has.
---@return table
function M.legolar_options()
	local dashboard = config.options.dashboard
	return {
		stack_below = dashboard.stack_below,
		hysteresis = M.HYSTERESIS,
		min_width = dashboard.columns.min_width or 0,
		min_height = M.MIN_HEIGHT,
		fold = "line",
		cut_marker = "line",
		overflow = "accordion",
		spare_rows = "even",
		titles = "label",
		relayout_on_focus = "auto",
		neighbors = "geometric",
		nav_folded = true,
		zindex = M.ZINDEX,
		focusable = false,
		own = true,
		restore_win_options = true,
		search = false,
		buffer_per_view = true,
		strip_border = false,
		pane_normal = false,
		label_normal = true,
		hidden_text = " +%d hidden",
		border_hl = {
			active = "PrsDashboardBorderActive",
			inactive = "PrsDashboardBorder",
			title_active = "PrsDashboardBorderActive",
			title_inactive = "PrsDashboardBorder",
		},
		label_hl = {
			column = "PrsDashboardColumn",
			group = "PrsDashboardGroup",
			empty = "PrsDashboardGroup",
			hidden = "PrsDashboardGroup",
			collapsed = "PrsDashboardFolded",
			note = "PrsDashboardNew",
			cut = "PrsDashboardGroup",
		},
	}
end

---The host window options the dashboard sets, over legolar's.
M.WINDOW_OPTIONS = { cursorline = false, list = false, fillchars = "eob: ", winhighlight = "" }

---The properties of the preview pane that follow the options and `P`.
---@param force boolean? `true`: shown at any size, `false`: hidden, nil: it follows the room
---@return table
function M.preview_props(force)
	local preview = config.options.dashboard.preview
	local min_height = preview.min_height or M.PREVIEW_MIN_HEIGHT
	return {
		height = function(_, host_height)
			return layout.preview_wanted(host_height, min_height) - 2
		end,
		min = min_height,
		hide_when_small = preview.hide_when_small,
		force = force,
	}
end

---@class PrsTreeColumn
---@field name string
---@field panes table[] legolar panes, in order
---@field strip_width integer? the least width of its strip
---@field strip_lines fun(column: table): table[]? the lines of its strip when folded

---The tree of the dashboard: the columns side by side (one under the other when narrow), the preview under them.
---@param columns PrsTreeColumn[]
---@param preview_buf integer
---@return table
function M.tree(columns, preview_buf)
	local children = {}
	for _, column in ipairs(columns) do
		children[#children + 1] = layout.col(column.panes, {
			id = "column:" .. column.name,
			strip_width = column.strip_width,
			strip_lines = column.strip_lines,
		})
	end
	local preview = vim.tbl_extend("force", M.preview_props(), {
		id = "preview",
		buf = preview_buf,
		title = "Preview",
		shrink = true,
		reachable = false,
		border_default = true,
		drop_below = M.PREVIEW_MIN,
		wo = { wrap = true, linebreak = true, conceallevel = 2 },
	})
	return layout.col({
		layout.row(children, { id = "columns", folded_width = config.options.dashboard.columns.folded_width }),
		preview,
	})
end

return M
