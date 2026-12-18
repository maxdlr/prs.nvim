local comments = require("prs.comments")
local config = require("prs.config")
local files = require("prs.files")
local gh = require("prs.gh")
local honcho = require("honcho")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local render = require("prs.render")
local repo_api = require("prs.repo")
local style = require("prs.style")

local M = {}

-- prs.view requires this module: required lazily to break the cycle.
local function view()
	return require("prs.view")
end

---@param current string[]
---@param chosen string[]
---@return string[] add, string[] remove
function M._diff_sets(current, chosen)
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

---Multi-select over `choices` with `current` preselected; sends only the difference.
---@param session PrsSession
---@param kind 'assignee'|'reviewer'|'label'
local function edit_list(session, title, kind, choices, current)
	local pr = session.pr
	honcho.choose(title, choices, { multi = true, selected = current }, function(chosen)
		local add, remove = M._diff_sets(current, chosen)
		if #add + #remove == 0 then
			return
		end
		pr_api.edit_list(pr.repo, pr.number, kind, add, remove, view().after_write(session, title:lower() .. " updated"))
	end)
end

---@param session PrsSession
function M.edit_assignees(session)
	local pr = session.pr
	repo_api.assignable_users(pr.repo, function(users, err)
		if err then
			notify.error(err)
			return
		end
		local choices = vim.tbl_map(function(login)
			return { value = login, label = "@" .. login }
		end, users)
		edit_list(session, "Assignees", "assignee", choices, pr.assignees)
	end)
end

---@param session PrsSession
function M.edit_reviewers(session)
	local pr = session.pr
	local owner = gh.split_repo(pr.repo)
	repo_api.assignable_users(pr.repo, function(users, err)
		if err then
			notify.error(err)
			return
		end
		-- By the name `gh pr edit` expects: teams as "org/slug".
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
		edit_list(session, "Reviewers", "reviewer", choices, current)
	end)
end

---@param session PrsSession
function M.edit_labels(session)
	local pr = session.pr
	repo_api.labels(pr.repo, function(labels, err)
		if err then
			notify.error(err)
			return
		end
		local choices = vim.tbl_map(function(l)
			return { value = l.name, color = style.label_color(l.color) }
		end, labels)
		local current = vim.tbl_map(function(l)
			return l.name
		end, pr.labels)
		edit_list(session, "Labels", "label", choices, current)
	end)
end

---@param session PrsSession
function M.edit_base(session)
	local pr = session.pr
	repo_api.branches(pr.repo, function(branches, err)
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
		honcho.choose("Base branch", choices, {}, function(chosen)
			local base = chosen[1]
			if not base or base == pr.base then
				return
			end
			pr_api.set_base(pr.repo, pr.number, base, view().after_write(session, "base is now " .. base))
		end)
	end)
end

---@param session PrsSession
function M.toggle_draft(session)
	local pr = session.pr
	local to_draft = not pr.is_draft
	local message = to_draft and "converted to draft" or "ready for review"
	pr_api.set_draft(pr.repo, pr.number, to_draft, view().after_write(session, message))
end

local MERGE_METHODS = {
	merge = { label = "Merge commit", desc = "keeps every commit, adds a merge commit", phrase = "a merge commit" },
	squash = { label = "Squash and merge", desc = "one single commit on the base", phrase = "a squash commit" },
	rebase = { label = "Rebase and merge", desc = "replays the commits, no merge commit", phrase = "a rebase" },
}

---@param pr PrsPullRequest
---@return boolean blocked
local function blocked_by_protection(pr)
	if not config.is_protected(pr.head) then
		return false
	end
	notify.notify("Protected", pr.head .. " is a protected branch: not allowed", vim.log.levels.WARN)
	return true
end

---@param numbers integer[]
---@return string "#1, #2"
local function hashes(numbers)
	return table.concat(vim.tbl_map(function(n)
		return "#" .. n
	end, numbers), ", ")
end

---GitHub's asynchronous merge: the only one that merges a PR in a stack.
---@param session PrsSession
---@param method PrsMergeMethod
---@param below integer[] the open PRs below, merged along
local function merge_async(session, method, below)
	local pr = session.pr
	local text = string.format("Merging #%d...", pr.number)
	if #below > 0 then
		text = string.format("%s (stack: also merges %s below)", text, hashes(below))
	end
	notify.notify("Merge", text, vim.log.levels.INFO)
	pr_api.merge_async(pr.repo, pr.number, method, pr.head_oid, function(result, err)
		if err then
			notify.error(err)
		elseif result.status == "failed" then
			notify.error({ category = "Merge failed", message = result.message or "GitHub refused the merge" })
		else
			local done = result.status == "enqueued" and "added to the merge queue" or "merged into " .. pr.base
			view().after_write(session, done)(true, nil)
		end
	end)
end

---@param session PrsSession
---@param method PrsMergeMethod
---@param below integer[]
local function run_merge(session, method, below)
	local pr = session.pr
	if #below > 0 then
		merge_async(session, method, below)
		return
	end
	local after = view().after_write(session, "merged into " .. pr.base)
	pr_api.merge(pr.repo, pr.number, method, function(ok, err)
		if err and err.message:find("part of a stack", 1, true) then
			merge_async(session, method, {})
		else
			after(ok, err)
		end
	end)
end

---@param session PrsSession
---@param method PrsMergeMethod
---@param below integer[] the open PRs below in its GitHub stack, merged along
local function confirm_merge(session, method, below)
	local pr = session.pr
	local lines = {
		string.format("Merges \"%s\"", require("prs.emoji").replace(pr.title)),
		string.format("into %s as %s, right now on GitHub.", pr.base, MERGE_METHODS[method].phrase),
	}
	if #below > 0 then
		table.insert(lines, string.format("Also merges the open PRs below it in the stack: %s.", hashes(below)))
	end
	vim.list_extend(lines, {
		"The PR can't be reopened as merged: this can't be undone from here.",
		"Your branch (remote and local) is left as it is.",
	})
	honcho.confirm({
		title = string.format("Merge #%d", pr.number),
		lines = lines,
		label = "Yes, merge",
		on_confirm = function()
			run_merge(session, method, below)
		end,
	})
end

---Asks GitHub which open PRs a merge also takes along; no answer means none.
---@param session PrsSession
---@param method PrsMergeMethod
local function prepare_merge(session, method)
	local stack = require("prs.stack")
	local pr = session.pr
	stack.native(pr.repo, pr.number, function(stacks, err)
		confirm_merge(session, method, err and {} or stack.downstack(stacks, pr.number))
	end)
end

---@param session PrsSession
function M.merge(session)
	local pr = session.pr
	if blocked_by_protection(pr) then
		return
	end
	repo_api.merge_methods(pr.repo, function(methods, err)
		if err then
			notify.error(err)
			return
		end
		if #methods == 0 then
			notify.notify("Merge", pr.repo .. " allows no merge method", vim.log.levels.WARN)
			return
		end
		if #methods == 1 then
			prepare_merge(session, methods[1])
			return
		end
		local choices = vim.tbl_map(function(method)
			return { value = method, label = MERGE_METHODS[method].label, desc = MERGE_METHODS[method].desc }
		end, methods)
		honcho.choose("Merge method", choices, {}, function(chosen)
			if chosen[1] then
				prepare_merge(session, chosen[1])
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
	honcho.confirm({
		title = string.format("Close #%d", pr.number),
		lines = {
			string.format("Closes \"%s\" without merging it.", require("prs.emoji").replace(pr.title)),
			"Nothing is deleted: the PR can be reopened on GitHub later.",
		},
		label = "Yes, close",
		on_confirm = function()
			pr_api.close(pr.repo, pr.number, view().after_write(session, "closed"))
		end,
	})
end

---Shows the thread in its new state: collapsed once resolved, expanded once reopened,
---whatever the user had toggled before.
---@param session PrsSession
---@param thread PrsThread
---@param resolved boolean
function M.set_resolved(session, thread, resolved)
	pr_api.set_thread_resolved(thread.id, resolved, function(is_resolved, err)
		if err then
			notify.error(err)
			return
		end
		view().capture_folds(session)
		for _, t in ipairs(session.pr.threads) do
			if t.id == thread.id then
				t.is_resolved = is_resolved
			end
		end
		session.expanded[thread.id] = nil
		view().rerender(session, { capture = false })
		local location = render.thread_location(thread)
		notify.notify("Thread", location .. (is_resolved and " resolved" or " reopened"), vim.log.levels.INFO)
	end)
end

---@param text string
local function copy(text)
	vim.fn.setreg("+", text)
	notify.notify("Copied", text, vim.log.levels.INFO)
end

---@param session PrsSession
---@param comment PrsComment? the comment under the cursor
---@param thread PrsThread?
---@return HonchoItem[] "Edit comment…" when it's the viewer's, "Copy comment URL"
local function comment_actions(session, comment, thread)
	local items = {}
	if comment and comment.mine then
		table.insert(items, {
			icon = style.ICONS.edit,
			label = "Edit comment…",
			color = style.MENU.edit,
			desc = "yours",
			action = function()
				comments.edit(session, comment, thread)
			end,
		})
	end
	if comment and comment.url then
		table.insert(items, {
			icon = style.ICONS.copy,
			label = "Copy comment URL",
			color = style.MENU.copy,
			desc = "@" .. comment.author,
			action = function()
				copy(comment.url)
			end,
		})
	end
	return items
end

---The suggestions of the comment under the cursor, else of the whole thread (on its
---header).
---@param session PrsSession
---@param thread PrsThread
---@param comment PrsComment?
---@return HonchoItem[]
local function suggestion_items(session, thread, comment)
	local found = {}
	for _, c in ipairs(comment and { comment } or thread.comments) do
		for _, s in ipairs(c.suggestions or {}) do
			table.insert(found, { comment = c, suggestion = s })
		end
	end
	local items = {}
	for i, entry in ipairs(found) do
		table.insert(items, {
			icon = style.ICONS.suggestion,
			label = "Apply suggestion" .. (#found > 1 and (" " .. i) or ""),
			color = style.SUGGESTION.color,
			desc = "@" .. entry.comment.author .. " · to the local file, unsaved",
			action = function()
				require("prs.apply").apply(session.pr, thread, entry.suggestion)
			end,
		})
	end
	return items
end

---@param session PrsSession
---@param thread PrsThread
---@param comment PrsComment? the thread's comment under the cursor
---@return HonchoItem[]
local function thread_items(session, thread, comment)
	view().capture_folds(session)
	local collapsed = render.thread_collapsed(thread, session.expanded)
	local items = suggestion_items(session, thread, comment)
	vim.list_extend(items, {
		{
			icon = style.ICONS.reply,
			label = "Reply…",
			color = style.MENU.create,
			desc = "in this thread",
			action = function()
				comments.reply_to_thread(session, thread)
			end,
		},
	})
	vim.list_extend(items, comment_actions(session, comment, thread))
	vim.list_extend(items, {
		{
			icon = thread.is_resolved and style.ICONS.unresolve or style.ICONS.resolve,
			label = thread.is_resolved and "Unresolve thread" or "Resolve thread",
			color = thread.is_resolved and style.THREADS.open.color or style.THREADS.resolved.color,
			desc = render.thread_location(thread),
			action = function()
				M.set_resolved(session, thread, not thread.is_resolved)
			end,
		},
		{
			icon = collapsed and style.ICONS.expand or style.ICONS.collapse,
			label = collapsed and "Expand thread" or "Collapse thread",
			color = style.MENU.navigate,
			desc = "za",
			action = function()
				view().set_thread_open(session, thread.id, collapsed)
			end,
		},
		{
			icon = style.ICONS.file,
			label = "Open thread file",
			color = style.MENU.navigate,
			desc = "gf",
			action = function()
				files.open_thread(session.pr, thread)
			end,
		},
	})
	return items
end

---@param session PrsSession
---@param comment PrsComment
---@return HonchoItem[]
local function comment_items(session, comment)
	local items = {
		{
			icon = style.ICONS.reply,
			label = "Reply…",
			color = style.MENU.create,
			desc = "quoting @" .. comment.author,
			action = function()
				comments.reply_to_comment(session, comment)
			end,
		},
	}
	vim.list_extend(items, comment_actions(session, comment))
	return items
end

local APPROVE_TITLE_MAX = 40

---Asks, then approves on GitHub without a body: nothing is sent before the confirmation.
---@param target { repo: string, number: integer, id: string?, title: string }
---@param on_done fun() after GitHub took the approval
function M.approve(target, on_done)
	local title = require("prs.emoji").replace(target.title)
	if vim.fn.strchars(title) > APPROVE_TITLE_MAX then
		title = vim.fn.strcharpart(title, 0, APPROVE_TITLE_MAX - 1) .. "…"
	end
	honcho.confirm({
		title = string.format("Approve %s?", title),
		label = "Approve",
		icon = style.ICONS.approve,
		color = "success",
		on_confirm = function()
			local toast = { id = "prs_approve" }
			notify.notify("Approve", string.format("approving #%d…", target.number), vim.log.levels.INFO, toast)
			pr_api.approve(target.repo, target.number, target.id, function(ok, err)
				if not ok then
					err = err or { category = "Approve", message = "failed" }
					notify.notify(err.category, err.message, vim.log.levels.ERROR, toast)
					return
				end
				notify.notify("Approve", "Approved", vim.log.levels.INFO, toast)
				on_done()
			end)
		end,
	})
end

---After an approval: the PR buffer reloads, and the dashboard too when it is open.
---@param session PrsSession
local function approved(session)
	view().refresh(session, { quiet = true })
	local dashboard = package.loaded["prs.dashboard"]
	if dashboard then
		dashboard.refresh({ silent = true })
	end
end

---@param session PrsSession
---@return 'hidden'|'disabled'|'ok'
local function approve_state(session)
	local pr = session.pr
	return pr_api.approve_state({
		viewer = pr.viewer,
		author = pr.author,
		state = pr.state,
		is_draft = pr.is_draft,
		head_oid = pr.head_oid,
		review = pr.my_review,
	})
end

---For `<Plug>(prs-approve)`: the PR of the current PR buffer.
function M.approve_current()
	local session = view().session()
	if not session then
		notify.notify("No PR", "not in a PR buffer", vim.log.levels.INFO)
		return
	end
	local state = approve_state(session)
	if state ~= "ok" then
		local why = state == "disabled" and pr_api.APPROVED_REASON or "not a PR you can approve"
		notify.notify("Approve", why, vim.log.levels.INFO)
		return
	end
	M.approve(session.pr, function()
		approved(session)
	end)
end

---Merges the base into the head with a merge commit, with no question: the pick is the click.
---@param target { repo: string, number: integer, id: string?, head_oid: string }
---@param on_done fun() after GitHub took the update
function M.update_branch(target, on_done)
	local toast = { id = "prs_update_branch" }
	notify.notify("Update branch", string.format("updating #%d…", target.number), vim.log.levels.INFO, toast)
	pr_api.update_branch(target.repo, target.number, target.id, target.head_oid, function(ok, err)
		if not ok then
			err = err or { category = "Update branch", message = "failed" }
			notify.notify(err.category, err.message, vim.log.levels.ERROR, toast)
			return
		end
		notify.notify("Update branch", "Branch updated", vim.log.levels.INFO, toast)
		on_done()
	end)
end

---@param session PrsSession
---@return boolean
local function can_update_branch(session)
	local pr = session.pr
	return pr_api.can_update_branch({ state = pr.state, mergeable = pr.mergeable, can_update_branch = pr.can_update_branch })
end

---After an update: the PR buffer reloads, and the dashboard too when it is open.
---@param session PrsSession
local function branch_updated(session)
	view().refresh(session, { quiet = true })
	local dashboard = package.loaded["prs.dashboard"]
	if dashboard then
		dashboard.refresh({ silent = true })
	end
end

---For `<Plug>(prs-update-branch)`: the PR of the current PR buffer.
function M.update_branch_current()
	local session = view().session()
	if not session then
		notify.notify("No PR", "not in a PR buffer", vim.log.levels.INFO)
		return
	end
	if not can_update_branch(session) then
		notify.notify("Update branch", "nothing to update, or conflicts with the base", vim.log.levels.INFO)
		return
	end
	M.update_branch(session.pr, function()
		branch_updated(session)
	end)
end

---@param session PrsSession
---@return HonchoItem? nil unless GitHub offers the update without conflicts
local function update_branch_item(session)
	if not can_update_branch(session) then
		return nil
	end
	return {
		icon = style.ICONS.refresh,
		label = "Update branch",
		color = style.MENU.edit,
		desc = "merge " .. session.pr.base .. " into the branch",
		action = function()
			M.update_branch(session.pr, function()
				branch_updated(session)
			end)
		end,
	}
end

---@param session PrsSession
---@param reviewer PrsReviewer
function M.rerequest_review(session, reviewer)
	local pr = session.pr
	pr_api.request_review(pr.repo, pr.number, reviewer.login, view().after_write(session, "review re-requested from @" .. reviewer.login))
end

---@param session PrsSession
---@param reviewer PrsReviewer? the reviewer under the cursor
---@return HonchoItem[] "Re-request review" once they've reviewed
local function reviewer_items(session, reviewer)
	if not reviewer or reviewer.team or reviewer.state == "REQUESTED" or reviewer.state == "PENDING" then
		return {}
	end
	return {
		{
			icon = style.ICONS.rerequest,
			label = "Re-request review",
			color = style.MENU.create,
			desc = "@" .. reviewer.login .. " · " .. style.review(reviewer.state).text,
			action = function()
				M.rerequest_review(session, reviewer)
			end,
		},
	}
end

---@param session PrsSession
---@return HonchoItem? nil when the viewer can't approve this PR
local function approve_item(session)
	local state = approve_state(session)
	if state == "hidden" then
		return nil
	end
	return {
		icon = style.ICONS.approve,
		label = "Approve",
		color = "success",
		disabled = state == "disabled" and pr_api.APPROVED_REASON or nil,
		action = function()
			M.approve(session.pr, function()
				approved(session)
			end)
		end,
	}
end

---The PR's own actions, by id; the draft, merge and close ones only on an open PR.
---@param session PrsSession
---@return table<string, HonchoItem>
local function pr_actions(session)
	local pr = session.pr
	local open = pr.state == "OPEN"
	return {
		diff = {
			icon = style.ICONS.diff,
			label = "Diff",
			color = style.MENU.navigate,
			desc = string.format("%d files · +%d −%d", pr.changed_files, pr.additions, pr.deletions),
			action = function()
				require("prs.diff").pick(pr.repo, pr.number, pr)
			end,
		},
		checks = {
			icon = style.ICONS.checks,
			label = "Checks",
			color = style.MENU.navigate,
			action = function()
				require("prs.checks").open(session)
			end,
		},
		approve = approve_item(session),
		update_branch = update_branch_item(session),
		checkout = {
			icon = style.ICONS.branch,
			label = "Checkout branch",
			color = style.MENU.navigate,
			desc = pr.head,
			action = function()
				files.checkout(pr)
			end,
		},
		draft = open and {
			icon = pr.is_draft and style.ICONS.pr or style.ICONS.draft,
			label = pr.is_draft and "Mark ready for review" or "Convert to draft",
			color = pr.is_draft and style.MENU.create or style.MENU.muted,
			action = function()
				M.toggle_draft(session)
			end,
		} or nil,
		merge = open and {
			icon = style.ICONS.merge,
			label = "Merge…",
			color = style.PR_STATES.MERGED.color,
			action = function()
				M.merge(session)
			end,
		} or nil,
		close = open and {
			icon = style.ICONS.closed,
			label = "Close PR…",
			color = style.MENU.danger,
			action = function()
				M.close(session)
			end,
		} or nil,
		assignees = {
			icon = style.ICONS.person,
			label = "Assignees",
			color = style.MENU.edit,
			desc = #pr.assignees > 0 and table.concat(pr.assignees, ", ") or nil,
			action = function()
				M.edit_assignees(session)
			end,
		},
		reviewers = {
			icon = style.ICONS.eye,
			label = "Reviewers",
			color = style.MENU.edit,
			action = function()
				M.edit_reviewers(session)
			end,
		},
		labels = {
			icon = style.ICONS.tag,
			label = "Labels",
			color = style.MENU.edit,
			action = function()
				M.edit_labels(session)
			end,
		},
		base = {
			icon = style.ICONS.compare,
			label = "Base branch",
			color = style.MENU.edit,
			desc = pr.base,
			action = function()
				M.edit_base(session)
			end,
		},
		title = {
			icon = style.ICONS.edit,
			label = "Edit title",
			color = style.MENU.edit,
			action = function()
				view().focus_field(session, "title")
			end,
		},
		description = {
			icon = style.ICONS.edit,
			label = "Edit description",
			color = style.MENU.edit,
			action = function()
				view().focus_field(session, "body")
			end,
		},
		browser = {
			icon = style.ICONS.browser,
			label = "Open in browser",
			color = style.MENU.browser,
			action = function()
				vim.ui.open(pr.url)
			end,
		},
		copy_url = {
			icon = style.ICONS.copy,
			label = "Copy URL",
			color = style.MENU.copy,
			action = function()
				copy(pr.url)
			end,
		},
		refresh = {
			icon = style.ICONS.refresh,
			label = "Refresh",
			color = style.MENU.muted,
			action = function()
				view().refresh(session)
			end,
		},
		linked = M.linked_item(session),
		stack = M.stack_item(session),
		update_stack = M.update_stack_item(session),
		search_stack = M.search_stack_item(session),
		airtable = M.airtable_open_item(pr.body),
		airtable_copy = M.airtable_copy_item(pr.url),
	}
end

---"Open linked PRs", when the description names PRs, the stack has some, or the dashboard holds
---PRs that name this one.
---@param session PrsSession
---@return HonchoItem?
function M.linked_item(session)
	local list = require("prs.linked").of_session(session)
	if #list == 0 then
		return nil
	end
	return {
		icon = style.ICONS.link,
		label = "Open linked PRs",
		color = style.MENU.navigate,
		desc = #list == 1 and "1 link" or string.format("%d links", #list),
		action = function()
			require("prs.linked").open_session(session)
		end,
	}
end

---"Open in stack...", when the PR is in a stack.
---@param session PrsSession
---@return HonchoItem?
function M.stack_item(session)
	local model = require("prs.stack").model(session.pr)
	if not model or model.status ~= "ready" then
		return nil
	end
	return {
		icon = style.ICONS.link,
		label = "Open in stack...",
		color = style.MENU.navigate,
		desc = string.format("%d PRs", #model.lines),
		action = function()
			require("prs.stack").open_menu(session)
		end,
	}
end

---@param session PrsSession
---@return boolean known the PR is known to be in a stack
local function in_stack(session)
	local model = require("prs.stack").model(session.pr)
	return model ~= nil and model.status == "ready"
end

---"Update stack", when the PR is known to be in a stack.
---@param session PrsSession
---@return HonchoItem?
function M.update_stack_item(session)
	if not in_stack(session) or session.pr.state ~= "OPEN" then
		return nil
	end
	return {
		icon = style.ICONS.refresh,
		label = "Update stack",
		color = style.MENU.edit,
		desc = "from the order of the branches",
		action = function()
			require("prs.stack").update(session.pr, session)
		end,
	}
end

---"Search for stack", when the PR is not known to be in a stack.
---@param session PrsSession
---@return HonchoItem?
function M.search_stack_item(session)
	if in_stack(session) or session.pr.state ~= "OPEN" then
		return nil
	end
	return {
		icon = style.ICONS.link,
		label = "Search for stack",
		color = style.MENU.muted,
		action = function()
			require("prs.stack").update(session.pr, session)
		end,
	}
end

---"Open Airtable record", when the description links one and airtable.nvim is there.
---@param body string?
---@return HonchoItem?
function M.airtable_open_item(body)
	local airtable = require("prs.airtable")
	local links = airtable.links(body)
	if #links == 0 then
		return nil
	end
	return {
		icon = style.ICONS.file,
		label = "Open Airtable record",
		color = style.MENU.navigate,
		desc = #links == 1 and links[1].text or string.format("%d records", #links),
		action = function()
			airtable.open_links(links)
		end,
	}
end

---"Copy for Airtable", when airtable.nvim is there.
---@param pr_url string
---@return HonchoItem?
function M.airtable_copy_item(pr_url)
	local airtable = require("prs.airtable")
	if not airtable.api() then
		return nil
	end
	return {
		icon = style.ICONS.copy,
		label = "Copy for Airtable",
		color = style.MENU.copy,
		desc = 'record URL in +, PR URL in "p',
		action = function()
			airtable.copy_for_airtable(pr_url)
		end,
	}
end

---Where each PR action sits by default.
local GROUPS = {
	{ name = "pr", ids = { "diff", "checks", "approve", "update_branch", "checkout", "linked", "stack", "update_stack" } },
	{ name = "edit", ids = { "draft", "merge", "close", "assignees", "reviewers", "labels", "base", "title", "description" } },
	{ name = "more", ids = { "browser", "copy_url", "airtable", "airtable_copy", "refresh", "search_stack" } },
}

---The PR actions about the part of the buffer under the cursor, by section kind or
---metadata row: they move to the top.
local PINNED = {
	title = { "title" },
	body = { "description", "linked", "airtable" },
	stack = { "update_stack", "stack" },
	stack_line = { "update_stack", "stack" },
	state = { "base", "update_branch", "checkout", "diff" },
	assignees = { "assignees" },
	reviewers = { "approve", "reviewers" },
	labels = { "labels" },
	checks = { "checks", "merge" },
	url = { "browser", "copy_url" },
}

---The actions on what's under the cursor first (a thread, a comment, a reviewer, a
---metadata row), then the rest of the PR's in their usual groups.
---@param session PrsSession
---@return HonchoItem[]
function M.items(session)
	local section = view().section_at_cursor(session)
	local thread = view().thread_at_cursor(session)
	local comment = view().comment_at_cursor(session)
	local items = thread and thread_items(session, thread, comment)
		or comment and comment_items(session, comment)
		or reviewer_items(session, view().reviewer_at_cursor(session))

	local actions = pr_actions(session)
	local pinned = section and PINNED[section.field or section.kind] or {}
	for _, id in ipairs(pinned) do
		if actions[id] then
			table.insert(items, actions[id])
			actions[id] = nil
		end
	end
	for _, group in ipairs(GROUPS) do
		local rest = {}
		for _, id in ipairs(group.ids) do
			if actions[id] then
				table.insert(rest, actions[id])
			end
		end
		if #rest > 0 then
			if #items > 0 then
				table.insert(items, honcho.separator(group.name))
			end
			vim.list_extend(items, rest)
		end
	end
	return items
end

---@param session PrsSession
function M.open(session)
	honcho.menu(string.format("#%d", session.pr.number), M.items(session), { border_color = config.options.menu.border_color })
end

return M
