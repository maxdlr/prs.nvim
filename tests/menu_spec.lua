local helpers = require("tests.helpers")
local menu = require("prs.menu")

describe("menu.open", function()
	before_each(function()
		helpers.snacks()
	end)

	after_each(function()
		helpers.close_pickers()
	end)

	it("shows icon, label and description, and runs the confirmed action", function()
		local ran
		menu.open("Test", {
			{ icon = "X", label = "First", desc = "one", color = "#ff0000", action = function()
				ran = "first"
			end },
			{ label = "── section", action = false },
			{ label = "Second", action = function()
				ran = "second"
			end },
		})
		local picker = helpers.picker(3)
		assert.truthy(picker)
		local formatted = picker.opts.format(picker:items()[1], picker)
		assert.same({ "X  ", "First", "  one" }, vim.tbl_map(function(c)
			return c[1]
		end, formatted))
		helpers.pick_item(picker, function(i)
			return i.menu_item.label
		end, "Second")
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return ran ~= nil
		end)
		assert.equals("second", ran)
		assert.is_true(picker.closed)
	end)

	it("ignores confirming a separator", function()
		local ran = false
		menu.open("Test", {
			{ label = "── section", action = false },
			{ label = "Go", action = function()
				ran = true
			end },
		})
		local picker = helpers.picker(2)
		helpers.pick_item(picker, function(i)
			return i.menu_item.label
		end, "── section")
		helpers.picker_action(picker, "confirm")
		assert.is_falsy(picker.closed)
		assert.is_false(ran)
	end)

	it("never rests the cursor on a separator, and numbers no rows", function()
		local function go() end
		menu.open("Test", {
			{ label = "── one", action = false },
			{ label = "A", action = go },
			{ label = "── two", action = false },
			{ label = "── three", action = false },
			{ label = "B", action = go },
		})
		local picker = helpers.picker(5)
		local function at(label)
			return helpers.wait_for(function()
				local item = picker:current()
				return item ~= nil and item.menu_item.label == label
			end, 1000)
		end
		assert.is_true(at("A"))
		helpers.picker_action(picker, "list_down")
		assert.is_true(at("B"))
		helpers.picker_action(picker, "list_up")
		assert.is_true(at("A"))
		helpers.picker_action(picker, "list_up")
		assert.is_true(at("A"))
		assert.is_false(vim.wo[picker.list.win.win].number)
		assert.is_false(vim.wo[picker.list.win.win].relativenumber)
	end)

	it("hides explanation and separator rows when filtering, shows them again after", function()
		menu.confirm("Merge #4", { "Your branch is left as it is." }, "Yes, merge", function() end)
		local picker = helpers.picker(4)
		local function visible(query, count)
			picker.input:set(query)
			picker:find({ refresh = false })
			helpers.wait_for(function()
				return #picker:items() == count
			end, 2000)
			return vim.tbl_map(function(i)
				return i.menu_item.label
			end, picker:items())
		end
		assert.same({ "Yes, merge" }, visible("y", 1))
		assert.equals(4, #visible("", 4))
	end)

	it("calls on_cancel when closed without choosing", function()
		local cancelled = false
		menu.open("Test", { { label = "Go", action = function() end } }, {
			on_cancel = function()
				cancelled = true
			end,
		})
		local picker = helpers.picker(1)
		picker:close()
		helpers.wait_for(function()
			return cancelled
		end)
		assert.is_true(cancelled)
	end)

	it("sizes the window to its rows, not the preset's 80-100 columns", function()
		menu.open("Short", {
			{ label = "One", action = function() end },
			{ label = "Two", desc = "longer description", action = function() end },
		})
		local picker = helpers.picker(2)
		vim.wait(100)
		local width = vim.api.nvim_win_get_width(picker.list.win.win)
		local height = vim.api.nvim_win_get_height(picker.list.win.win)
		assert.is_true(width < 40, "width " .. width)
		assert.is_true(width >= #"Two  longer description", "width " .. width)
		assert.is_true(height >= 2 and height <= 3, "height " .. height)
	end)

	it("caps the height of long lists", function()
		local items = {}
		for i = 1, 200 do
			table.insert(items, { label = "branch-" .. i, action = function() end })
		end
		menu.open("Many", items)
		local picker = helpers.picker(200)
		vim.wait(100)
		assert.is_true(vim.api.nvim_win_get_height(picker.list.win.win) <= math.floor(vim.o.lines * 0.6))
	end)

	it("colors the outer border", function()
		menu.open("Test", { { label = "Go", action = function() end } }, { border_color = "#123456" })
		helpers.picker(1)
		local found = false
		for _, win in ipairs(vim.api.nvim_list_wins()) do
			if vim.wo[win].winhighlight:match("FloatBorder:PrsFg123456") then
				found = true
			end
		end
		assert.is_true(found)
	end)
end)

describe("menu.confirm", function()
	before_each(function()
		helpers.snacks()
	end)

	after_each(function()
		helpers.close_pickers()
	end)

	local function cursor_label(picker)
		return picker:current().menu_item.label
	end

	it("starts on Cancel, so <CR> alone confirms nothing", function()
		local confirmed = false
		menu.confirm("Merge #7", { "Explains what happens." }, "Yes, merge", function()
			confirmed = true
		end)
		local picker = helpers.picker(4)
		helpers.wait_for(function()
			return picker:current() and cursor_label(picker) == "Cancel"
		end)
		assert.equals("Cancel", cursor_label(picker))
		helpers.picker_action(picker, "confirm")
		vim.wait(50)
		assert.is_false(confirmed)
	end)

	it("runs the action only when the confirm row is chosen", function()
		local confirmed = false
		menu.confirm("Merge #7", { "Explains what happens." }, "Yes, merge", function()
			confirmed = true
		end)
		local picker = helpers.picker(4)
		helpers.pick_item(picker, function(i)
			return i.menu_item.label
		end, "Yes, merge")
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return confirmed
		end)
		assert.is_true(confirmed)
	end)
end)

describe("menu.choose", function()
	local choices = {
		{ value = "alice", label = "@alice" },
		{ value = "bob", label = "@bob" },
		{ value = "carl", label = "@carl" },
	}

	before_each(function()
		helpers.snacks()
	end)

	after_each(function()
		helpers.close_pickers()
	end)

	local function values_of(picker)
		return vim.tbl_map(function(i)
			return i.choice.value
		end, picker:selected())
	end

	it("returns the current item in single mode", function()
		local got
		menu.choose("Pick", choices, {}, function(values)
			got = values
		end)
		local picker = helpers.picker(3)
		helpers.pick_item(picker, function(i)
			return i.choice.value
		end, "bob")
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.same({ "bob" }, got)
	end)

	it("preselects the current values in multi mode, and applies toggles", function()
		local got
		menu.choose("Pick", choices, { multi = true, selected = { "alice", "bob" } }, function(values)
			got = values
		end)
		local picker = helpers.picker(3)
		helpers.wait_for(function()
			return #picker:selected() == 2
		end)
		assert.same({ "alice", "bob" }, values_of(picker))

		-- Untoggle bob, toggle carl.
		picker.list:select(helpers.pick_item(picker, function(i)
			return i.choice.value
		end, "bob"))
		picker.list:select(helpers.pick_item(picker, function(i)
			return i.choice.value
		end, "carl"))
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return got ~= nil
		end)
		table.sort(got)
		assert.same({ "alice", "carl" }, got)
	end)

	it("returns nothing when every preselected value is untoggled", function()
		local got
		menu.choose("Pick", choices, { multi = true, selected = { "alice" } }, function(values)
			got = values
		end)
		local picker = helpers.picker(3)
		helpers.wait_for(function()
			return #picker:selected() == 1
		end)
		picker.list:select(helpers.pick_item(picker, function(i)
			return i.choice.value
		end, "alice"))
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.same({}, got)
	end)

	it("takes the current item when nothing was selected at all", function()
		local got
		menu.choose("Pick", choices, { multi = true }, function(values)
			got = values
		end)
		local picker = helpers.picker(3)
		helpers.pick_item(picker, function(i)
			return i.choice.value
		end, "carl")
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.same({ "carl" }, got)
	end)
end)
