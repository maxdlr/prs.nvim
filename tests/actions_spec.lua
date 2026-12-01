-- The PR buffer's <CR> menu: each metadata action, from choice to `gh` command.
local helpers = require("tests.helpers")
local actions = require("prs.actions")
local menu = require("prs.menu")
local pr_api = require("prs.pr")
local view = require("prs.view")
local context = require("prs.context")

describe("PR actions", function()
	local session, restores, edits, refreshed, notified, choose_calls, next_choice

	local function stub(mod, fns)
		table.insert(restores, helpers.stub(mod, fns))
	end

	before_each(function()
		helpers.setup()
		restores, edits, refreshed, choose_calls = {}, {}, 0, {}
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		session = { repo = "owner/repo", number = 7, pr = helpers.pr({ author = "max", assignees = { "max" } }) }

		stub(menu, {
			-- Records what the user was offered and answers with `next_choice`.
			choose = function(title, choices, opts, on_done)
				table.insert(choose_calls, { title = title, choices = choices, opts = opts })
				on_done(next_choice)
			end,
		})
		stub(pr_api, {
			assignable_users = function(_, cb)
				cb({ "max", "alice", "bob", "carl" }, nil)
			end,
			repo_labels = function(_, cb)
				cb({ { name = "bug", color = "d73a4a" }, { name = "ui", color = "00ff00" } }, nil)
			end,
			branches = function(_, cb)
				cb({ "main", "develop", "fix-login" }, nil)
			end,
			edit_list = function(repo, number, kind, add, remove, cb)
				table.insert(edits, { kind = kind, add = add, remove = remove, repo = repo, number = number })
				cb(true, nil)
			end,
			set_base = function(_, _, base, cb)
				table.insert(edits, { kind = "base", base = base })
				cb(true, nil)
			end,
			set_draft = function(_, _, draft, cb)
				table.insert(edits, { kind = "draft", draft = draft })
				cb(true, nil)
			end,
		})
		stub(view, {
			refresh = function()
				refreshed = refreshed + 1
			end,
		})
	end)

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	local function values(choices)
		return vim.tbl_map(function(c)
			return c.value
		end, choices)
	end

	it("edits assignees: offers repo users, preselects current, sends the difference", function()
		next_choice = { "alice", "bob" }
		actions.edit_assignees(session)
		assert.same({ "max", "alice", "bob", "carl" }, values(choose_calls[1].choices))
		assert.same({ "max" }, choose_calls[1].opts.selected)
		assert.is_true(choose_calls[1].opts.multi)
		assert.same({ kind = "assignee", add = { "alice", "bob" }, remove = { "max" }, repo = "owner/repo", number = 7 }, edits[1])
		assert.equals(1, refreshed)
	end)

	it("sends nothing when the selection didn't change", function()
		next_choice = { "max" }
		actions.edit_assignees(session)
		assert.equals(0, #edits)
		assert.equals(0, refreshed)
	end)

	it("edits reviewers: current ones first, author excluded, teams as org/slug", function()
		session.pr.reviewers = {
			{ login = "alice", state = "APPROVED" },
			{ login = "core", state = "REQUESTED", team = true },
		}
		next_choice = { "alice", "bob" }
		actions.edit_reviewers(session)
		local offered = values(choose_calls[1].choices)
		assert.same({ "alice", "owner/core", "bob", "carl" }, offered)
		assert.same({ "alice", "owner/core" }, choose_calls[1].opts.selected)
		assert.equals("approved", choose_calls[1].choices[1].desc)
		assert.same({ "bob" }, edits[1].add)
		assert.same({ "owner/core" }, edits[1].remove)
	end)

	it("edits labels with their colors", function()
		next_choice = { "ui" }
		actions.edit_labels(session)
		assert.equals("#d73a4a", choose_calls[1].choices[1].color)
		assert.same({ "bug" }, choose_calls[1].opts.selected)
		assert.same({ "ui" }, edits[1].add)
		assert.same({ "bug" }, edits[1].remove)
	end)

	it("changes the base, never offering the head branch", function()
		next_choice = { "develop" }
		actions.edit_base(session)
		assert.same({ "main", "develop" }, values(choose_calls[1].choices))
		assert.equals("current", choose_calls[1].choices[1].desc)
		assert.same({ kind = "base", base = "develop" }, edits[1])
	end)

	it("keeps the base when the current one is picked again", function()
		next_choice = { "main" }
		actions.edit_base(session)
		assert.equals(0, #edits)
	end)

	it("toggles draft both ways", function()
		actions.toggle_draft(session)
		session.pr.is_draft = true
		actions.toggle_draft(session)
		assert.same({ { kind = "draft", draft = true }, { kind = "draft", draft = false } }, edits)
		assert.equals(2, refreshed)
	end)

	it("reports a failed write and doesn't refresh", function()
		restores[#restores + 1] = helpers.stub(pr_api, {
			set_draft = function(_, _, _, cb)
				cb(false, { category = "gh pr", message = "not allowed" })
			end,
		})
		actions.toggle_draft(session)
		assert.equals(0, refreshed)
		assert.equals("not allowed", notified[#notified].message)
	end)

	it("reports a failed lookup without opening a picker", function()
		restores[#restores + 1] = helpers.stub(pr_api, {
			assignable_users = function(_, cb)
				cb(nil, { category = "gh api", message = "HTTP 404" })
			end,
		})
		actions.edit_assignees(session)
		assert.equals(0, #choose_calls)
		assert.equals("HTTP 404", notified[#notified].message)
	end)

	it("refuses to check out a PR of another repo", function()
		stub(context, {
			repo = function(cb)
				cb({ name = "someone/else", root = "/tmp" })
			end,
		})
		actions.checkout(session)
		assert.matches("isn't a clone of owner/repo", notified[#notified].message)
	end)

	describe("menu", function()
		local opened

		before_each(function()
			stub(menu, {
				open = function(title, items)
					opened = { title = title, items = items }
				end,
			})
			stub(view, {
				thread_at_cursor = function()
					return nil
				end,
			})
		end)

		local function labels()
			return vim.tbl_map(function(i)
				return i.label
			end, opened.items)
		end

		it("offers draft/ready only on open PRs, labelled by the current state", function()
			actions.open(session)
			assert.truthy(vim.tbl_contains(labels(), "Convert to draft"))
			session.pr.is_draft = true
			actions.open(session)
			assert.truthy(vim.tbl_contains(labels(), "Mark ready for review"))
			session.pr.state = "MERGED"
			actions.open(session)
			assert.falsy(vim.tbl_contains(labels(), "Mark ready for review"))
			assert.falsy(vim.tbl_contains(labels(), "Convert to draft"))
		end)

		it("offers merge and close only on open PRs", function()
			actions.open(session)
			assert.truthy(vim.tbl_contains(labels(), "Merge…"))
			assert.truthy(vim.tbl_contains(labels(), "Close PR…"))
			session.pr.state = "MERGED"
			actions.open(session)
			assert.falsy(vim.tbl_contains(labels(), "Merge…"))
			assert.falsy(vim.tbl_contains(labels(), "Close PR…"))
		end)

		it("leads with the thread's actions when the cursor is on a thread", function()
			session.expanded = {}
			restores[#restores + 1] = helpers.stub(view, {
				thread_at_cursor = function()
					return session.pr.threads[1]
				end,
			})
			actions.open(session)
			assert.same(
				{ "Resolve thread", "Collapse thread", "Open thread file" },
				{ opened.items[1].label, opened.items[2].label, opened.items[3].label }
			)
			assert.equals("src/a.lua:12", opened.items[1].desc)
		end)
	end)

	describe("merge and close", function()
		local confirms, writes

		before_each(function()
			confirms, writes = {}, {}
			stub(menu, {
				confirm = function(title, lines, label, on_confirm)
					table.insert(confirms, { title = title, lines = lines, label = label, on_confirm = on_confirm })
				end,
			})
			stub(pr_api, {
				merge_methods = function(_, cb)
					cb({ "merge", "squash" }, nil)
				end,
				merge = function(_, number, method, cb)
					table.insert(writes, { kind = "merge", number = number, method = method })
					cb(true, nil)
				end,
				close = function(_, number, cb)
					table.insert(writes, { kind = "close", number = number })
					cb(true, nil)
				end,
			})
		end)

		it("offers the repo's allowed methods, merge commit first, and writes nothing before confirming", function()
			next_choice = { "squash" }
			actions.merge(session)
			assert.same({ "merge", "squash" }, values(choose_calls[1].choices))
			assert.equals(1, #confirms)
			assert.matches("squash", confirms[1].lines[2])
			assert.equals(0, #writes)
			confirms[1].on_confirm()
			assert.same({ { kind = "merge", number = 7, method = "squash" } }, writes)
			assert.equals(1, refreshed)
		end)

		it("skips the method choice when the repo allows a single one", function()
			restores[#restores + 1] = helpers.stub(pr_api, {
				merge_methods = function(_, cb)
					cb({ "rebase" }, nil)
				end,
			})
			actions.merge(session)
			assert.equals(0, #choose_calls)
			assert.matches("rebase", confirms[1].lines[2])
		end)

		it("does nothing when the method choice is dismissed", function()
			next_choice = {}
			actions.merge(session)
			assert.equals(0, #confirms)
		end)

		it("reports a repo with no merge method", function()
			restores[#restores + 1] = helpers.stub(pr_api, {
				merge_methods = function(_, cb)
					cb({}, nil)
				end,
			})
			actions.merge(session)
			assert.equals(0, #confirms)
			assert.matches("no merge method", notified[#notified].message)
		end)

		it("refuses to merge or close a PR whose head is protected", function()
			session.pr.head = "main"
			actions.merge(session)
			actions.close(session)
			assert.equals(0, #confirms)
			assert.equals(0, #choose_calls)
			assert.matches("protected", notified[#notified].message)
		end)

		it("closes only after confirming", function()
			actions.close(session)
			assert.equals(0, #writes)
			confirms[1].on_confirm()
			assert.same({ { kind = "close", number = 7 } }, writes)
			assert.equals(1, refreshed)
		end)

		it("reports a failed merge and doesn't refresh", function()
			restores[#restores + 1] = helpers.stub(pr_api, {
				merge = function(_, _, _, cb)
					cb(false, { category = "gh pr", message = "not mergeable" })
				end,
			})
			next_choice = { "merge" }
			actions.merge(session)
			confirms[1].on_confirm()
			assert.equals(0, refreshed)
			assert.equals("not mergeable", notified[#notified].message)
		end)
	end)

	describe("checks", function()
		local opened

		before_each(function()
			opened = nil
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
			actions.checks(session)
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
			stub(pr_api, {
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
			stub(actions, {
				show_log = function(_, log)
					shown = log
				end,
			})
			local check = { name = "ci", state = "failure", url = "https://x/actions/runs/9/job/1", run_id = "9", job_id = "1" }
			actions.check_menu(session, check)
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
			actions.check_menu(session, { name = "ci", state = "success", url = "u", run_id = "9" })
			assert.same({ "Show log", "Open in browser" }, vim.tbl_map(function(i)
				return i.label
			end, opened.items))
		end)

		it("reports a log that can't be fetched", function()
			stub(pr_api, {
				check_log = function(_, _, cb)
					cb(nil, { category = "gh run", message = "log expired" })
				end,
			})
			actions.check_menu(session, { name = "ci", state = "failure", url = "u", run_id = "9" })
			opened.items[1].action()
			assert.equals("log expired", notified[#notified].message)
		end)

		it("shows a log in a read-only scratch buffer, truncated to its last lines", function()
			local lines = {}
			for i = 1, 6000 do
				lines[i] = "line " .. i
			end
			actions.show_log({ name = "ci" }, table.concat(lines, "\n"))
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
			actions.checks(session)
			assert.is_nil(opened)
			assert.matches("no checks", notified[#notified].message)
		end)
	end)
end)
