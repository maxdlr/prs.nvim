local helpers = require("tests.helpers")
local launcher = require("prs.launcher")
local context = require("prs.context")
local gh = require("prs.gh")
local actions = require("prs.actions")
local ui = require("prs.ui")

describe("launcher", function()
	local notified, restore_notify

	before_each(function()
		notified, restore_notify = helpers.capture_notifications()
	end)

	after_each(function()
		restore_notify()
	end)

	it("lists the configured actions, in order, naming lists after their config", function()
		helpers.setup({ menu = { actions = { "view", "list_review", "create" } } })
		local labels = vim.tbl_map(function(item)
			return item.label
		end, launcher.items())
		assert.same({ "View", "List · Review requested", "Create" }, labels)
	end)

	it("drops list actions with no matching list", function()
		helpers.setup({ lists = { { name = "Mine", author = "@me" } } })
		local labels = vim.tbl_map(function(item)
			return item.label
		end, launcher.items())
		assert.truthy(vim.tbl_contains(labels, "List · Mine"))
		assert.equals(1, #vim.tbl_filter(function(l)
			return l:match("^List")
		end, labels))
	end)

	it("warns about unknown actions", function()
		helpers.setup({ menu = { actions = { "view", "nope" } } })
		assert.equals(1, #launcher.items())
		assert.matches("nope", notified[1].message)
	end)

	it("says which protected branch you're on when it has no PR", function()
		helpers.setup()
		local restore = helpers.stub(context, {
			current = function(callback)
				callback({ repo = { name = "o/r", root = "/tmp" }, branch = "main" })
			end,
		})
		launcher.view()
		restore()
		assert.equals("you're on main", notified[1].message)
	end)

	it("creates a draft PR assigned to the configured assignee, titled from the last commit", function()
		helpers.setup({ create = { template = "missing-template.md" } })
		local cmds = {}
		local restore_ctx = helpers.stub(context, {
			repo = function(callback)
				callback({ name = "o/r", root = "/tmp", url = "u" })
			end,
		})
		local restore_gh = helpers.stub(gh, {
			system = function(cmd, _, on_exit)
				table.insert(cmds, cmd)
				local stdout = cmd[1] == "git" and "feat: thing\n" or "https://github.com/o/r/pull/9\n"
				on_exit({ code = 0, stdout = stdout, stderr = "" })
			end,
		})
		local restore_view = helpers.stub(require("prs.view"), { open = function() end })
		launcher.create()
		helpers.wait_for(function()
			return #cmds == 2
		end)
		restore_ctx()
		restore_gh()
		restore_view()
		assert.same({ "gh", "pr", "create", "--title", "feat: thing", "--draft", "--assignee", "@me", "--fill" }, cmds[2])
	end)
end)

describe("actions", function()
	it("computes what to add and remove from a multi-select", function()
		local add, remove = actions._diff_sets({ "a", "b" }, { "b", "c" })
		assert.same({ "c" }, add)
		assert.same({ "a" }, remove)
	end)
end)

describe("ui.ago", function()
	it("formats relative times", function()
		local now = os.time({ year = 2026, month = 1, day = 10, hour = 12 })
		-- Build the ISO string for `now - n` in UTC.
		local function iso(seconds_ago)
			return os.date("!%Y-%m-%dT%H:%M:%SZ", now - seconds_ago)
		end
		assert.equals("just now", ui.ago(iso(10), now))
		assert.equals("5m ago", ui.ago(iso(300), now))
		assert.equals("3h ago", ui.ago(iso(3 * 3600), now))
		assert.equals("2d ago", ui.ago(iso(2 * 86400), now))
	end)
end)
