local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local list = require("prs.list")
local context = require("prs.context")
local view = require("prs.view")
local repo_api = require("prs.repo")

local RAW = vim.json.encode({
	{
		number = 3,
		title = "Draft thing",
		author = { login = "max" },
		isDraft = true,
		state = "OPEN",
		headRefName = "draft-thing",
		baseRefName = "main",
		updatedAt = "2026-01-01T00:00:00Z",
		reviewDecision = "",
		labels = { { name = "wip" } },
		url = "u3",
	},
	{
		number = 2,
		title = "Ready thing",
		author = { login = "alice" },
		isDraft = false,
		state = "OPEN",
		headRefName = "ready-thing",
		baseRefName = "main",
		updatedAt = "2026-01-01T00:00:00Z",
		reviewDecision = "APPROVED",
		labels = {},
		url = "u2",
	},
})

describe("list picker", function()
	local restores, opened, fetched, notified

	before_each(function()
		helpers.setup()
		helpers.snacks()
		restores, opened, fetched = {}, nil, 0
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		table.insert(restores, helpers.stub(context, {
			repo = function(cb)
				cb({ name = "o/r", root = "/tmp", url = "u" })
			end,
			branch = function(cb)
				cb("feat", nil)
			end,
		}))
		table.insert(restores, helpers.stub(repo_api, {
			list = function(_, _, cb)
				local items = {}
				for _, raw in ipairs(vim.json.decode(RAW)) do
					table.insert(items, {
						number = raw.number,
						title = raw.title,
						author = raw.author.login,
						is_draft = raw.isDraft,
						state = raw.state,
						head = raw.headRefName,
						base = raw.baseRefName,
						updated_at = raw.updatedAt,
						labels = {},
						url = raw.url,
					})
				end
				cb(items, nil)
			end,
		}))
		table.insert(restores, helpers.stub(pr_api, {
			fetch = function(repo, number, cb)
				fetched = fetched + 1
				cb(helpers.pr({ repo = repo, number = number, title = "Full #" .. number }), nil)
			end,
		}))
		table.insert(restores, helpers.stub(view, {
			open = function(repo, number)
				opened = { repo = repo, number = number }
			end,
		}))
	end)

	after_each(function()
		helpers.close_pickers()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	it("lists PRs, previews the hovered one, and opens it on <CR>", function()
		list.open("Open")
		local picker = helpers.picker(2)
		assert.truthy(picker)
		assert.equals("Open · o/r", picker.title)

		local text = table.concat(vim.tbl_map(function(c)
			return c[1]
		end, list.format(picker:items()[1].pr)))
		assert.is_true(vim.startswith(text, require("prs.style").ICONS.draft .. " #3 "), text)
		assert.matches("Draft thing  @max  draft%-thing", text)

		helpers.wait_for(function()
			local lines = vim.api.nvim_buf_get_lines(picker.preview.win.buf, 0, 1, false)
			return lines[1] == "# Full #3"
		end)
		assert.equals("# Full #3", vim.api.nvim_buf_get_lines(picker.preview.win.buf, 0, 1, false)[1])

		helpers.pick_item(picker, function(i)
			return i.pr.number
		end, 2)
		helpers.picker_action(picker, "confirm")
		helpers.wait_for(function()
			return opened ~= nil
		end)
		assert.same({ repo = "o/r", number = 2 }, opened)
	end)

	it("says so when a list is empty", function()
		restores[#restores + 1] = helpers.stub(repo_api, {
			list = function(_, _, cb)
				cb({}, nil)
			end,
		})
		list.open("Open")
		assert.is_nil(Snacks.picker.get()[1])
		assert.equals("no pull requests", notified[#notified].message)
	end)

	it("refuses an unknown list name", function()
		list.open("Nope")
		assert.matches('no list named "Nope"', notified[#notified].message)
	end)
end)
