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
				if check.url then
					vim.ui.open(check.url)
				end
			end,
		})
	end
	menu.open("Checks · <CR> open in browser", items)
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
