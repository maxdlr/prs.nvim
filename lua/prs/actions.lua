-- The PR buffer's <CR> menu: metadata edits, draft state, and work shortcuts.
-- Title and description aren't here: they're edited in the buffer itself.

local config = require("prs.config")
local context = require("prs.context")
local menu = require("prs.menu")
local notify = require("prs.notify")
local pr_api = require("prs.pr")

local M = {}

local function view()
	return require("prs.view")
end

-- After a write: reload the buffer so it shows what GitHub has now.
---@param session PrsSession
---@param message string
local function after_write(session, message)
	return function(_, err)
		if err then
			notify.error(err)
			return
		end
		notify.notify("Updated", message, vim.log.levels.INFO)
		view().refresh(session, { quiet = true })
	end
end

---@param current string[]
---@param chosen string[]
---@return string[] add, string[] remove
local function diff_sets(current, chosen)
	local current_set, chosen_set = {}, {}
	for _, v in ipairs(current) do
		current_set[v] = true
	end
	for _, v in ipairs(chosen) do
		chosen_set[v] = true
	end
	local add, remove = {}, {}
	for _, v in ipairs(chosen) do
		if not current_set[v] then
			table.insert(add, v)
		end
	end
	for _, v in ipairs(current) do
		if not chosen_set[v] then
			table.insert(remove, v)
		end
	end
	return add, remove
end
M._diff_sets = diff_sets

---@param session PrsSession
function M.edit_assignees(session)
	local pr = session.pr
	pr_api.assignable_users(pr.repo, function(users, err)
		if err then
			notify.error(err)
			return
		end
		local choices = vim.tbl_map(function(login)
			return { value = login, label = "@" .. login }
		end, users)
		menu.choose("Assignees", choices, { multi = true, selected = pr.assignees }, function(chosen)
			local add, remove = diff_sets(pr.assignees, chosen)
			if #add + #remove == 0 then
				return
			end
			pr_api.edit_list(pr.repo, pr.number, "assignee", add, remove, after_write(session, "assignees updated"))
		end)
	end)
end

---@param session PrsSession
function M.edit_reviewers(session)
	local pr = session.pr
	local owner = pr.repo:match("^([^/]+)/")
	pr_api.assignable_users(pr.repo, function(users, err)
		if err then
			notify.error(err)
			return
		end
		-- Current reviewers by the name `gh pr edit` expects (teams as "org/slug").
		local current, states = {}, {}
		for _, reviewer in ipairs(pr.reviewers) do
			local name = reviewer.team and (owner .. "/" .. reviewer.login) or reviewer.login
			table.insert(current, name)
			states[name] = reviewer.state
		end
		local choices, seen = {}, {}
		for _, name in ipairs(current) do
			seen[name] = true
			table.insert(choices, { value = name, label = "@" .. name, desc = states[name]:lower():gsub("_", " ") })
		end
		for _, login in ipairs(users) do
			-- GitHub refuses a review request to the PR's author.
			if not seen[login] and login ~= pr.author then
				table.insert(choices, { value = login, label = "@" .. login })
			end
		end
		menu.choose("Reviewers", choices, { multi = true, selected = current }, function(chosen)
			local add, remove = diff_sets(current, chosen)
			if #add + #remove == 0 then
				return
			end
			pr_api.edit_list(pr.repo, pr.number, "reviewer", add, remove, after_write(session, "reviewers updated"))
		end)
	end)
end

---@param session PrsSession
function M.edit_labels(session)
	local pr = session.pr
	pr_api.repo_labels(pr.repo, function(labels, err)
		if err then
			notify.error(err)
			return
		end
		local choices = vim.tbl_map(function(l)
			return { value = l.name, color = "#" .. (l.color or "8B949E") }
		end, labels)
		local current = vim.tbl_map(function(l)
			return l.name
		end, pr.labels)
		menu.choose("Labels", choices, { multi = true, selected = current }, function(chosen)
			local add, remove = diff_sets(current, chosen)
			if #add + #remove == 0 then
				return
			end
			pr_api.edit_list(pr.repo, pr.number, "label", add, remove, after_write(session, "labels updated"))
		end)
	end)
end

---@param session PrsSession
function M.edit_base(session)
	local pr = session.pr
	pr_api.branches(pr.repo, function(branches, err)
		if err then
			notify.error(err)
			return
		end
		local choices = {}
		for _, branch in ipairs(branches) do
			if branch ~= pr.head then
				table.insert(choices, { value = branch, desc = branch == pr.base and "current" or nil })
			end
		end
		menu.choose("Base branch", choices, {}, function(chosen)
			local base = chosen[1]
			if not base or base == pr.base then
				return
			end
			pr_api.set_base(pr.repo, pr.number, base, after_write(session, "base is now " .. base))
		end)
	end)
end

---@param session PrsSession
function M.toggle_draft(session)
	local pr = session.pr
	local to_draft = not pr.is_draft
	pr_api.set_draft(
		pr.repo,
		pr.number,
		to_draft,
		after_write(session, to_draft and "converted to draft" or "ready for review")
	)
end

local MERGE_METHODS = {
	merge = { label = "Merge commit", desc = "keeps every commit, adds a merge commit", phrase = "a merge commit" },
	squash = { label = "Squash and merge", desc = "one single commit on the base", phrase = "a squash commit" },
	rebase = { label = "Rebase and merge", desc = "replays the commits, no merge commit", phrase = "a rebase" },
}

---Refuses to touch a PR whose head is a protected branch.
---@param pr PrsPullRequest
---@return boolean blocked
local function blocked_by_protection(pr)
	if not config.is_protected(pr.head) then
		return false
	end
	notify.notify("Protected", pr.head .. " is a protected branch: not allowed", vim.log.levels.WARN)
	return true
end

---@param session PrsSession
---@param method PrsMergeMethod
local function confirm_merge(session, method)
	local pr = session.pr
	menu.confirm(string.format("Merge #%d", pr.number), {
		string.format("Merges \"%s\"", pr.title),
		string.format("into %s as %s, right now on GitHub.", pr.base, MERGE_METHODS[method].phrase),
		"The PR can't be reopened as merged: this can't be undone from here.",
		"Your branch (remote and local) is left as it is.",
	}, "Yes, merge", function()
		pr_api.merge(pr.repo, pr.number, method, after_write(session, "merged into " .. pr.base))
	end)
end

---Picks the merge method among those the repo allows, then asks for confirmation.
---@param session PrsSession
function M.merge(session)
	local pr = session.pr
	if blocked_by_protection(pr) then
		return
	end
	pr_api.merge_methods(pr.repo, function(methods, err)
		if err then
			notify.error(err)
			return
		end
		if #methods == 0 then
			notify.notify("Merge", pr.repo .. " allows no merge method", vim.log.levels.WARN)
			return
		end
		if #methods == 1 then
			confirm_merge(session, methods[1])
			return
		end
		local choices = vim.tbl_map(function(method)
			return { value = method, label = MERGE_METHODS[method].label, desc = MERGE_METHODS[method].desc }
		end, methods)
		menu.choose("Merge method", choices, {}, function(chosen)
			if chosen[1] then
				confirm_merge(session, chosen[1])
			end
		end)
	end)
end

---@param session PrsSession
function M.close(session)
	local pr = session.pr
	if blocked_by_protection(pr) then
		return
	end
	menu.confirm(string.format("Close #%d", pr.number), {
		string.format("Closes \"%s\" without merging it.", pr.title),
		"Nothing is deleted: the PR can be reopened on GitHub later.",
	}, "Yes, close", function()
		pr_api.close(pr.repo, pr.number, after_write(session, "closed"))
	end)
end

---@param session PrsSession
function M.checks(session)
	local pr = session.pr
	if #pr.checks == 0 then
		notify.notify("Checks", "no checks on the last commit", vim.log.levels.INFO)
		return
	end
	local order = { failure = 1, pending = 2, success = 3, skipped = 4 }
	local checks = vim.deepcopy(pr.checks)
	table.sort(checks, function(a, b)
		if order[a.state] ~= order[b.state] then
			return order[a.state] < order[b.state]
		end
		return a.name < b.name
	end)
	local icons = {
		success = { "✓", "#3FB950" },
		failure = { "✗", "#F85149" },
		pending = { "●", "#D29922" },
		skipped = { "⊘", "#8B949E" },
	}
	local items = {}
	for _, check in ipairs(checks) do
		local icon = icons[check.state]
		table.insert(items, {
			icon = icon[1],
			label = check.name,
			color = icon[2],
			desc = check.url and "" or "(no link)",
			action = function()
				M.check_menu(session, check)
			end,
		})
	end
	menu.open("Checks", items)
end

local MAX_LOG_LINES = 5000

---Shows a check's log in a read-only scratch split; `q` closes it.
---@param check PrsCheck
---@param log string
function M.show_log(check, log)
	local lines = vim.split(vim.trim(log), "\n", { plain = true })
	if #lines > MAX_LOG_LINES then
		local kept = vim.list_slice(lines, #lines - MAX_LOG_LINES + 1)
		table.insert(kept, 1, string.format("[prs] log truncated to its last %d lines", MAX_LOG_LINES))
		lines = kept
	end
	vim.cmd("botright new")
	local buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "log"
	vim.bo[buf].modifiable = false
	pcall(vim.api.nvim_buf_set_name, buf, "prs-log: " .. check.name)
	vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, desc = "Close the log" })
	vim.cmd("normal! G")
end

---@param session PrsSession
---@param check PrsCheck
local function load_log(session, check)
	notify.notify("Checks", "fetching the log of " .. check.name .. "…", vim.log.levels.INFO)
	pr_api.check_log(session.pr.repo, check, function(log, err)
		if err then
			notify.error(err)
			return
		end
		if vim.trim(log or "") == "" then
			notify.notify("Checks", "no log available for " .. check.name, vim.log.levels.WARN)
			return
		end
		M.show_log(check, log)
	end)
end

---@param session PrsSession
---@param check PrsCheck
local function confirm_rerun(session, check)
	menu.confirm("Re-run " .. check.name, {
		string.format("Re-runs the failed jobs of the workflow run behind \"%s\" (run %s).", check.name, check.run_id),
		"Jobs that already passed are kept: only the failed ones start again.",
		"Those checks go back to pending and use CI minutes.",
	}, "Yes, re-run", function()
		pr_api.rerun_failed(session.pr.repo, check.run_id, after_write(session, "re-running " .. check.name))
	end)
end

---What can be done with one check: logs and re-run for GitHub Actions ones, else just
---its page.
---@param session PrsSession
---@param check PrsCheck
function M.check_menu(session, check)
	if not check.run_id then
		if check.url then
			vim.ui.open(check.url)
		end
		return
	end
	local items = {
		{
			label = check.state == "failure" and "Show failed log" or "Show log",
			color = "#86B7FF",
			action = function()
				load_log(session, check)
			end,
		},
	}
	if check.state == "failure" then
		table.insert(items, {
			label = "Re-run failed jobs…",
			color = "#D29922",
			action = function()
				confirm_rerun(session, check)
			end,
		})
	end
	table.insert(items, {
		label = "Open in browser",
		color = "#6BFFFF",
		action = function()
			vim.ui.open(check.url)
		end,
	})
	menu.open(check.name, items)
end

---@param session PrsSession
function M.checkout(session)
	local pr = session.pr
	context.repo(function(repo, err)
		if err then
			notify.error(err)
			return
		end
		if repo.name:lower() ~= pr.repo:lower() then
			notify.notify("Checkout", "Neovim's cwd isn't a clone of " .. pr.repo, vim.log.levels.WARN)
			return
		end
		notify.notify("Checkout", "checking out " .. pr.head .. "…", vim.log.levels.INFO)
		pr_api.checkout(pr.repo, pr.number, repo.root, function(_, checkout_err)
			if checkout_err then
				notify.error(checkout_err)
				return
			end
			vim.cmd("checktime")
			notify.notify("Checkout", "on " .. pr.head, vim.log.levels.INFO)
		end)
	end)
end

-- Resolves or unresolves a review thread, then shows it in its new state: collapsed
-- once resolved, expanded once reopened (any earlier fold toggle is dropped).
---@param session PrsSession
---@param thread PrsThread
---@param resolved boolean
function M.set_resolved(session, thread, resolved)
	pr_api.set_thread_resolved(thread.id, resolved, function(is_resolved, err)
		if err then
			notify.error(err)
			return
		end
		for _, t in ipairs(session.pr.threads) do
			if t.id == thread.id then
				t.is_resolved = is_resolved
			end
		end
		session.expanded[thread.id] = nil
		view().rerender(session, thread.id)
		notify.notify(
			"Thread",
			string.format("%s %s", require("prs.render").thread_location(thread), is_resolved and "resolved" or "reopened"),
			vim.log.levels.INFO
		)
	end)
end

---@param session PrsSession
function M.open(session)
	local pr = session.pr
	local thread = view().thread_at_cursor(session)
	local is_open = pr.state == "OPEN"

	local items = {}
	if thread then
		local render = require("prs.render")
		local collapsed = render.thread_collapsed(thread, session.expanded)
		vim.list_extend(items, {
			{
				icon = thread.is_resolved and "" or "",
				label = thread.is_resolved and "Unresolve thread" or "Resolve thread",
				color = thread.is_resolved and "#D29922" or "#3FB950",
				desc = render.thread_location(thread),
				action = function()
					M.set_resolved(session, thread, not thread.is_resolved)
				end,
			},
			{
				icon = collapsed and "" or "",
				label = collapsed and "Expand thread" or "Collapse thread",
				color = "#86B7FF",
				desc = "za",
				action = function()
					-- The menu took the cursor away: put it back on the thread first.
					session.expanded[thread.id] = collapsed
					view().rerender(session, thread.id)
				end,
			},
			{
				icon = "",
				label = "Open thread file",
				color = "#86B7FF",
				desc = "gf",
				action = function()
					require("prs.diff").open_thread(pr, thread)
				end,
			},
			{ label = "─────────── pr", action = false },
		})
	end

	vim.list_extend(items, {
		{
			icon = "",
			label = "Diff",
			color = "#86B7FF",
			desc = string.format("%d files · +%d −%d", pr.changed_files, pr.additions, pr.deletions),
			action = function()
				require("prs.diff").pick(pr.repo, pr.number, pr)
			end,
		},
		{
			icon = "",
			label = "Checks",
			color = "#86B7FF",
			action = function()
				M.checks(session)
			end,
		},
		{
			icon = "",
			label = "Checkout branch",
			color = "#86B7FF",
			desc = pr.head,
			action = function()
				M.checkout(session)
			end,
		},
		{ label = "─────────── edit", action = false },
	})

	if is_open then
		table.insert(items, {
			icon = pr.is_draft and "" or "",
			label = pr.is_draft and "Mark ready for review" or "Convert to draft",
			color = pr.is_draft and "#7AE35F" or "#8B949E",
			action = function()
				M.toggle_draft(session)
			end,
		})
		vim.list_extend(items, {
			{
				icon = "",
				label = "Merge…",
				color = "#A371F7",
				action = function()
					M.merge(session)
				end,
			},
			{
				icon = "",
				label = "Close PR…",
				color = "#F85149",
				action = function()
					M.close(session)
				end,
			},
		})
	end

	vim.list_extend(items, {
		{
			icon = "",
			label = "Assignees",
			color = "#FFB443",
			desc = #pr.assignees > 0 and table.concat(pr.assignees, ", ") or nil,
			action = function()
				M.edit_assignees(session)
			end,
		},
		{
			icon = "",
			label = "Reviewers",
			color = "#FFB443",
			action = function()
				M.edit_reviewers(session)
			end,
		},
		{
			icon = "",
			label = "Labels",
			color = "#FFB443",
			action = function()
				M.edit_labels(session)
			end,
		},
		{
			icon = "",
			label = "Base branch",
			color = "#FFB443",
			desc = pr.base,
			action = function()
				M.edit_base(session)
			end,
		},
		{
			icon = "󰏫",
			label = "Edit title",
			color = "#FFB443",
			action = function()
				view().focus_field(session, "title")
			end,
		},
		{
			icon = "󰏫",
			label = "Edit description",
			color = "#FFB443",
			action = function()
				view().focus_field(session, "body")
			end,
		},
		{ label = "─────────── more", action = false },
		{
			icon = "",
			label = "Open in browser",
			color = "#6BFFFF",
			action = function()
				vim.ui.open(pr.url)
			end,
		},
		{
			icon = "",
			label = "Copy URL",
			color = "#D7FF36",
			action = function()
				vim.fn.setreg("+", pr.url)
				notify.notify("Copied", pr.url, vim.log.levels.INFO)
			end,
		},
		{
			icon = "",
			label = "Refresh",
			color = "#8B949E",
			action = function()
				view().refresh(session)
			end,
		},
	})

	menu.open(string.format("#%d", pr.number), items, { border_color = config.options.menu.border_color })
end

return M
