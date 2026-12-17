local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local view = require("prs.view")

local REC = "recAAAAAAAAAAAAAA"
local URL = "https://airtable.com/appX1/tblY2/" .. REC
local PR_URL = "https://github.com/acme/api/pull/42"

---A stand-in for airtable.nvim's public API, recording the calls.
---@param with { hover: boolean, open: boolean }?
local function install_fake(with)
	with = with or { hover = true, open = true }
	local fake = { opened = {}, hovered = {} }
	fake.parse_record_url = function(url)
		return url:match("^https?://airtable%.com/app%w+/tbl%w+/[%w/]-(rec" .. ("%w"):rep(14) .. ")%f[%W]")
	end
	if with.open then
		fake.open_record = function(id_or_url, opts)
			table.insert(fake.opened, { target = id_or_url, opts = opts })
		end
	end
	if with.hover then
		fake.hover_record = function(id_or_url)
			table.insert(fake.hovered, id_or_url)
		end
	end
	package.loaded.airtable = fake
	return fake
end

local function floats()
	return vim.tbl_filter(function(win)
		return vim.api.nvim_win_get_config(win).relative ~= ""
	end, vim.api.nvim_list_wins())
end

describe("K and gb on an Airtable record link", function()
	local session, restores, fetched

	local function cursor_on(text)
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		local row = helpers.find_row(lines, text)
		vim.api.nvim_win_set_cursor(0, { row + 1, lines[row + 1]:find(text, 1, true) + 3 })
	end

	local function press(keys)
		vim.api.nvim_feedkeys(keys, "xt", false)
		vim.wait(30)
	end

	before_each(function()
		helpers.setup()
		require("prs.hover")._reset()
		require("prs.airtable")._reset()
		local _, restore_notify = helpers.capture_notifications()
		fetched = {}
		local other = helpers.pr({ repo = "acme/api", number = 42, title = "Other", url = PR_URL })
		local current = helpers.pr({ body = "Ticket " .. URL .. " and\nsee " .. PR_URL })
		restores = {
			restore_notify,
			helpers.stub(pr_api, {
				fetch = function(repo, number, cb)
					table.insert(fetched, repo .. "#" .. number)
					cb(vim.deepcopy(repo == "acme/api" and other or current), nil)
				end,
			}),
		}
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
		fetched = {}
	end)

	after_each(function()
		for _, win in ipairs(floats()) do
			pcall(vim.api.nvim_win_close, win, true)
		end
		vim.api.nvim_buf_delete(session.buf, { force = true })
		for i = #restores, 1, -1 do
			restores[i]()
		end
		package.loaded.airtable = nil
		package.preload.airtable = nil
	end)

	it("K hovers the record and leaves the PR alone, the focus where it was", function()
		local fake = install_fake()
		cursor_on("airtable.com")
		local win, cursor = vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0)
		press("K")
		assert.same({ URL }, fake.hovered)
		assert.same({}, fetched)
		assert.equals(win, vim.api.nvim_get_current_win())
		assert.same(cursor, vim.api.nvim_win_get_cursor(0))
		assert.equals("n", vim.api.nvim_get_mode().mode)
	end)

	it("gb opens the record in a split", function()
		local fake = install_fake()
		cursor_on("airtable.com")
		press("gb")
		assert.same({ { target = URL, opts = { split = true } } }, fake.opened)
		assert.same({}, fetched)
	end)

	it("gB opens it in the same window", function()
		local fake = install_fake()
		cursor_on("airtable.com")
		press("gB")
		assert.same({ { target = URL, opts = { split = false } } }, fake.opened)
	end)

	it("a PR link still opens its PR hover and its split", function()
		local fake = install_fake()
		cursor_on("acme/api/pull/42")
		press("K")
		assert.is_true(helpers.wait_for(function()
			return #floats() > 0
		end))
		assert.same({ "acme/api#42" }, fetched)
		assert.same({}, fake.hovered)
		press("gb")
		assert.same({}, fake.opened)
	end)

	it("falls back silently without airtable.nvim", function()
		package.loaded.airtable = nil
		package.preload.airtable = function()
			error("not installed")
		end
		local notified, restore = helpers.capture_notifications()
		cursor_on("airtable.com")
		assert.equals("K", vim.fn.maparg("K", "n", false, true).callback())
		press("gb")
		assert.same({}, floats())
		restore()
		for _, n in ipairs(notified) do
			assert.is_nil(n.title and n.title:find("Airtable", 1, true))
		end
	end)

	it("falls back silently with an airtable.nvim too old for hover_record or open_record", function()
		local fake = install_fake({ hover = false, open = false })
		cursor_on("airtable.com")
		assert.equals("K", vim.fn.maparg("K", "n", false, true).callback())
		press("gb")
		assert.same({}, fake.opened)
		assert.same({}, floats())
		install_fake({ hover = false, open = true })
		assert.equals("K", vim.fn.maparg("K", "n", false, true).callback())
	end)
end)
