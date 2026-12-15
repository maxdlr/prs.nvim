local airtable = require("prs.airtable")
local helpers = require("tests.helpers")

local REC = "recAAAAAAAAAAAAAA"
local REC2 = "recBBBBBBBBBBBBBB"
local URL = "https://airtable.com/appX1/tblY2/" .. REC
local URL2 = "https://airtable.com/appX1/tblY2/viwZ3/" .. REC2

---A stand-in for airtable.nvim's public API, recording the calls.
---@return table fake
local function install_fake()
	local fake = { opened = {}, picks = {} }
	fake.parse_record_url = function(url)
		return url:match("^https?://airtable%.com/app%w+/tbl%w+/[%w/]-(rec" .. ("%w"):rep(14) .. ")%f[%W]")
	end
	fake.open_record = function(id_or_url, opts)
		table.insert(fake.opened, { target = id_or_url, opts = opts })
	end
	fake.pick_record = function(opts, on_pick)
		table.insert(fake.picks, { opts = opts, on_pick = on_pick })
	end
	package.loaded.airtable = fake
	return fake
end

describe("prs.airtable", function()
	local fake, notified, restore_notify

	before_each(function()
		helpers.setup()
		_G.prs_test_clipboard.reset()
		vim.fn.setreg("p", "")
		airtable._reset()
		fake = install_fake()
		notified, restore_notify = helpers.capture_notifications()
	end)

	after_each(function()
		restore_notify()
		package.loaded.airtable = nil
		airtable._reset()
	end)

	describe("without airtable.nvim", function()
		it("finds no link, offers nothing, and does not fail", function()
			package.loaded.airtable = nil
			package.preload.airtable = function()
				error("not installed")
			end
			assert.is_nil(airtable.api())
			assert.same({}, airtable.links("see " .. URL))
			local actions = require("prs.actions")
			assert.is_nil(actions.airtable_open_item("see " .. URL))
			assert.is_nil(actions.airtable_copy_item("https://github.com/o/r/pull/1"))
			package.preload.airtable = nil
		end)

		it("ignores an airtable.nvim without the public API", function()
			package.loaded.airtable = { setup = function() end }
			assert.is_nil(airtable.api())
		end)
	end)

	describe("links", function()
		it("finds every record link once, in order, with the text of a markdown link", function()
			local body = table.concat({
				"Ticket: [Login bug](" .. URL .. ").",
				"Again " .. URL .. ", and " .. URL2 .. "!",
				"Not a record: https://airtable.com/appX1/tblY2 nor https://example.com/" .. REC,
			}, "\n")
			local links = airtable.links(body)
			assert.same({
				{ id = REC, url = URL, text = "Login bug" },
				{ id = REC2, url = URL2, text = REC2 },
			}, links)
		end)

		it("reads a body once per session", function()
			local calls = 0
			local parse = fake.parse_record_url
			fake.parse_record_url = function(url)
				calls = calls + 1
				return parse(url)
			end
			airtable.links(URL)
			airtable.links(URL)
			assert.equals(1, calls)
		end)

		it("answers nothing for an empty or missing body", function()
			assert.same({}, airtable.links(""))
			assert.same({}, airtable.links(nil))
		end)
	end)

	describe("open_links", function()
		it("opens a single record in a split", function()
			airtable.open_links(airtable.links(URL))
			assert.same({ { target = URL, opts = { split = true } } }, fake.opened)
		end)

		it("lists several records in a menu, and opens the chosen one in a split", function()
			local menus = {}
			local restore = helpers.stub(require("honcho"), {
				menu = function(title, items)
					table.insert(menus, { title = title, items = items })
				end,
			})
			airtable.open_links(airtable.links("[Bug](" .. URL .. ") " .. URL2))
			restore()
			assert.equals("Airtable records", menus[1].title)
			assert.same({ "Bug", REC2 }, vim.tbl_map(function(item)
				return item.label
			end, menus[1].items))
			assert.equals(REC, menus[1].items[1].desc)
			menus[1].items[2].action()
			assert.same({ { target = URL2, opts = { split = true } } }, fake.opened)
		end)

		it("says so when there is no link", function()
			airtable.open_links({})
			assert.same({}, fake.opened)
			assert.is_truthy(notified[1].message:find("no Airtable record", 1, true))
		end)
	end)

	describe("the real menu", function()
		before_each(function()
			helpers.snacks()
		end)

		after_each(function()
			helpers.close_pickers()
		end)

		it("gives the window, cursor and mode back when dismissed", function()
			local buf = vim.api.nvim_create_buf(false, true)
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c" })
			vim.api.nvim_set_current_buf(buf)
			local win = vim.api.nvim_get_current_win()
			vim.api.nvim_win_set_cursor(win, { 2, 0 })
			airtable.open_links(airtable.links(URL .. " " .. URL2))
			local picker = assert(helpers.picker())
			picker:close()
			vim.wait(100)
			assert.equals(win, vim.api.nvim_get_current_win())
			assert.same({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
			assert.equals("n", vim.api.nvim_get_mode().mode)
			assert.same({}, fake.opened)
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	describe("copy_for_airtable", function()
		it("puts the record URL in +, the PR URL in p, and opens the record; nothing more", function()
			vim.fn.setreg("+", "")
			vim.fn.setreg("p", "")
			airtable.copy_for_airtable("https://github.com/o/r/pull/7")
			assert.equals(1, #fake.picks)
			assert.same({}, fake.opened)
			fake.picks[1].on_pick(REC, URL)
			assert.equals(URL, vim.fn.getreg("+"))
			assert.equals("https://github.com/o/r/pull/7", vim.fn.getreg("p"))
			assert.same({ { target = REC, opts = { split = true } } }, fake.opened)
		end)

		it("writes to the fake clipboard of the tests, never the system one", function()
			assert.equals("prs-test", vim.g.clipboard.name)
			fake.pick_record = function(_, on_pick)
				on_pick(REC, URL)
			end
			airtable.copy_for_airtable("https://github.com/o/r/pull/7")
			assert.same({ { URL }, "v" }, _G.prs_test_clipboard.store["+"])
		end)

		it("copies nothing when the picker is dismissed", function()
			vim.fn.setreg("+", "kept")
			airtable.copy_for_airtable("https://github.com/o/r/pull/7")
			assert.equals("kept", vim.fn.getreg("+"))
		end)
	end)

	describe("in the PR buffer", function()
		local actions = require("prs.actions")
		local view = require("prs.view")

		local function labels(session)
			local restore = helpers.stub(view, {
				section_at_cursor = function()
					return nil
				end,
				thread_at_cursor = function()
					return nil
				end,
				comment_at_cursor = function()
					return nil
				end,
				reviewer_at_cursor = function()
					return nil
				end,
			})
			local items = actions.items(session)
			restore()
			return vim.tbl_map(function(item)
				return item.label
			end, items), items
		end

		it("offers both actions in the <CR> menu when the description links a record", function()
			local session = { repo = "o/r", number = 7, pr = helpers.pr({ body = "See " .. URL }) }
			local names, items = labels(session)
			assert.is_true(vim.tbl_contains(names, "Open Airtable record"))
			assert.is_true(vim.tbl_contains(names, "Copy for Airtable"))
			for _, item in ipairs(items) do
				if item.label == "Open Airtable record" then
					item.action()
				end
			end
			assert.same({ { target = URL, opts = { split = true } } }, fake.opened)
		end)

		it("offers only Copy for Airtable without a link", function()
			local names = labels({ repo = "o/r", number = 7, pr = helpers.pr({ body = "nothing" }) })
			assert.is_false(vim.tbl_contains(names, "Open Airtable record"))
			assert.is_true(vim.tbl_contains(names, "Copy for Airtable"))
		end)

		it("can be bound through <Plug> mappings, which act on the PR buffer", function()
			vim.g.loaded_prs = nil
			vim.cmd("runtime plugin/prs.lua")
			assert.is_truthy(vim.fn.maparg("<Plug>(prs-airtable-open)", "n") ~= "")
			assert.is_truthy(vim.fn.maparg("<Plug>(prs-airtable-copy)", "n") ~= "")
			local restore = helpers.stub(view, {
				session = function()
					return { pr = helpers.pr({ body = URL, url = "https://github.com/o/r/pull/7" }) }
				end,
			})
			airtable.at_cursor("open")
			airtable.at_cursor("copy")
			restore()
			assert.same({ { target = URL, opts = { split = true } } }, fake.opened)
			assert.equals(1, #fake.picks)
		end)
	end)
end)
