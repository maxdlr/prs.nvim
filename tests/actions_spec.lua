local helpers = require("tests.helpers")
local actions = require("prs.actions")
local menu = require("prs.menu")
local pr_api = require("prs.pr")
local view = require("prs.view")
local repo_api = require("prs.repo")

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
		stub(repo_api, {
			assignable_users = function(_, cb)
				cb({ "max", "alice", "bob", "carl" }, nil)
			end,
			labels = function(_, cb)
				cb({ { name = "bug", color = "d73a4a" }, { name = "ui", color = "00ff00" } }, nil)
			end,
			branches = function(_, cb)
				cb({ "main", "develop", "fix-login" }, nil)
			end,
		})
		stub(pr_api, {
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
		restores[#restores + 1] = helpers.stub(repo_api, {
			assignable_users = function(_, cb)
				cb(nil, { category = "gh api", message = "HTTP 404" })
			end,
		})
		actions.edit_assignees(session)
		assert.equals(0, #choose_calls)
		assert.equals("HTTP 404", notified[#notified].message)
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
				{ "Reply…", "Resolve thread", "Collapse thread", "Open thread file" },
				{ opened.items[1].label, opened.items[2].label, opened.items[3].label, opened.items[4].label }
			)
			assert.equals("src/a.lua:12", opened.items[2].desc)
		end)

		it("offers Reply first on a conversation comment, quoting its author", function()
			restores[#restores + 1] = helpers.stub(view, {
				comment_at_cursor = function()
					return session.pr.comments[1]
				end,
			})
			actions.open(session)
			assert.equals("Reply…", opened.items[1].label)
			assert.equals("quoting @alice", opened.items[1].desc)
			assert.falsy(vim.tbl_contains(labels(), "Resolve thread"))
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
			stub(repo_api, {
				merge_methods = function(_, cb)
					cb({ "merge", "squash" }, nil)
				end,
			})
			stub(pr_api, {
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
			restores[#restores + 1] = helpers.stub(repo_api, {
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
			restores[#restores + 1] = helpers.stub(repo_api, {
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
end)

describe("actions._diff_sets", function()
	it("computes what to add and remove from a multi-select", function()
		local add, remove = actions._diff_sets({ "a", "b" }, { "b", "c" })
		assert.same({ "c" }, add)
		assert.same({ "a" }, remove)
	end)
end)

