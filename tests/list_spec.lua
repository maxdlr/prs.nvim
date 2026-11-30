local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local list = require("prs.list")
local context = require("prs.context")
local view = require("prs.view")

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

describe("pr.list", function()
	local calls, restore

	before_each(function()
		calls, restore = helpers.stub_system(function()
			return { stdout = RAW }
		end)
	end)

	after_each(function()
		restore()
	end)

	local function run(config, opts)
		local items
		pr_api.list(config, vim.tbl_extend("force", { repo = "o/r", limit = 50 }, opts or {}), function(result)
			items = result
		end)
		helpers.wait_for(function()
			return items ~= nil
		end)
		return items, table.concat(calls[#calls].cmd, " ")
	end

	it("passes state, search and author through", function()
		local _, cmd = run({ name = "x", state = "open", search = "review-requested:@me", author = "@me" })
		assert.equals(
			"gh pr list -R o/r --json number,title,author,isDraft,state,headRefName,baseRefName,updatedAt,reviewDecision,labels,url --limit 50 --state open --search review-requested:@me --author @me",
			cmd
		)
	end)

	it("resolves @branch to the current branch", function()
		local _, cmd = run({ name = "x", head = "@branch" }, { branch = "feat" })
		assert.matches("%-%-head feat$", cmd)
	end)

	it("normalizes items, an empty review decision as none", function()
		local items = run({ name = "x" })
		assert.equals(2, #items)
		assert.equals("max", items[1].author)
		assert.is_true(items[1].is_draft)
		assert.same({ "wip" }, items[1].labels)
		assert.is_nil(items[1].review_decision)
		assert.equals("APPROVED", items[2].review_decision)
	end)

	it("hides drafts when draft = false", function()
		local items = run({ name = "x", draft = false })
		assert.same({ 2 }, vim.tbl_map(function(i)
			return i.number
		end, items))
	end)
end)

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
		table.insert(restores, helpers.stub(pr_api, {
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
		assert.matches("^ #3    ", text)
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
		restores[#restores + 1] = helpers.stub(pr_api, {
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
