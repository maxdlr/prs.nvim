local helpers = require("tests.helpers")
local checks = require("prs.checks")
local menu = require("prs.menu")
local repo_api = require("prs.repo")
local view = require("prs.view")

describe("checks", function()
	local session, restores, refreshed, notified, opened

	local function stub(mod, fns)
		table.insert(restores, helpers.stub(mod, fns))
	end

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	before_each(function()
		helpers.setup()
		restores, refreshed, opened = {}, 0, nil
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		session = { repo = "owner/repo", number = 7, pr = helpers.pr() }
		stub(view, {
			refresh = function()
				refreshed = refreshed + 1
			end,
		})
		stub(menu, {
			open = function(title, items)
				opened = { title = title, items = items }
			end,
		})
	end)

	it("lists failing checks first and opens their run", function()
		session.pr.checks = {
			{ name = "b-ok", state = "success", url = "u1" },
			{ name = "a-fail", state = "failure", url = "u2" },
			{ name = "c-wait", state = "pending" },
		}
		checks.open(session)
		assert.same({ "a-fail", "c-wait", "b-ok" }, vim.tbl_map(function(i)
			return i.label
		end, opened.items))
		local url
		local restore = helpers.stub(vim.ui, {
			open = function(u)
				url = u
			end,
		})
		opened.items[1].action()
		restore()
		assert.equals("u2", url)
	end)

	it("offers logs, re-run and browser for a failed Actions check, re-running only after confirming", function()
		local confirms, reruns, logs = {}, {}, {}
		stub(menu, {
			confirm = function(title, lines, label, on_confirm)
				table.insert(confirms, { title = title, lines = lines, label = label, on_confirm = on_confirm })
			end,
		})
		stub(repo_api, {
			check_log = function(_, check, cb)
				table.insert(logs, check.run_id)
				cb("a log", nil)
			end,
			rerun_failed = function(_, run_id, cb)
				table.insert(reruns, run_id)
				cb(true, nil)
			end,
		})
		local shown
		stub(checks, {
			show_log = function(_, log)
				shown = log
			end,
		})
		local check = { name = "ci", state = "failure", url = "https://x/actions/runs/9/job/1", run_id = "9", job_id = "1" }
		checks.check_menu(session, check)
		assert.same(
			{ "Show failed log", "Re-run failed jobs…", "Open in browser" },
			vim.tbl_map(function(i)
				return i.label
			end, opened.items)
		)
		opened.items[1].action()
		assert.same({ "9" }, logs)
		assert.equals("a log", shown)

		opened.items[2].action()
		assert.equals(0, #reruns)
		assert.matches("run 9", confirms[1].lines[1])
		confirms[1].on_confirm()
		assert.same({ "9" }, reruns)
		assert.equals(1, refreshed)
	end)

	it("offers no re-run for a passing Actions check", function()
		checks.check_menu(session, { name = "ci", state = "success", url = "u", run_id = "9" })
		assert.same({ "Show log", "Open in browser" }, vim.tbl_map(function(i)
			return i.label
		end, opened.items))
	end)

	it("reports a log that can't be fetched", function()
		stub(repo_api, {
			check_log = function(_, _, cb)
				cb(nil, { category = "gh run", message = "log expired" })
			end,
		})
		checks.check_menu(session, { name = "ci", state = "failure", url = "u", run_id = "9" })
		opened.items[1].action()
		assert.equals("log expired", notified[#notified].message)
	end)

	it("shows a log in a read-only scratch buffer, truncated to its last lines", function()
		local lines = {}
		for i = 1, 6000 do
			lines[i] = "line " .. i
		end
		checks.show_log({ name = "ci" }, table.concat(lines, "\n"))
		local buf = vim.api.nvim_get_current_buf()
		local shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		assert.matches("truncated", shown[1])
		assert.equals("line 6000", shown[#shown])
		assert.equals(5001, #shown)
		assert.is_false(vim.bo[buf].modifiable)
		assert.equals("nofile", vim.bo[buf].buftype)
		vim.cmd("close")
	end)

	it("says so when there are no checks", function()
		session.pr.checks = {}
		checks.open(session)
		assert.is_nil(opened)
		assert.matches("no checks", notified[#notified].message)
	end)
end)
