local config = require("prs.config")
local context = require("prs.context")
local gh = require("prs.gh")
local honcho = require("honcho")
local notify = require("prs.notify")
local style = require("prs.style")

local M = {}

local function view()
	return require("prs.view")
end

-- Explains why when the branch has no PR.
---@param fn fun(current: PrsCurrent)
local function with_current_pr(fn)
	context.current(function(current, err)
		if err then
			notify.error(err)
			return
		end
		if not current.number then
			local message = config.is_protected(current.branch) and string.format("you're on %s", current.branch)
				or string.format("no PR for branch %s", current.branch)
			notify.notify("No PR", message, vim.log.levels.INFO)
			return
		end
		fn(current)
	end)
end

function M.create()
	local win = vim.api.nvim_get_current_win()
	context.repo(function(repo, err)
		if err then
			notify.error(err)
			return
		end
		gh.git({ "log", "-1", "--pretty=%s" }, { cwd = repo.root }, function(subject, log_err)
			if log_err then
				notify.error(log_err)
				return
			end
			local opts = config.options.create
			local args = { "pr", "create", "--title", vim.trim(subject) }
			if opts.draft then
				table.insert(args, "--draft")
			end
			if opts.assignee and opts.assignee ~= "" then
				vim.list_extend(args, { "--assignee", opts.assignee })
			end
			local template = opts.template and (repo.root .. "/" .. opts.template)
			if template and vim.uv.fs_stat(template) then
				vim.list_extend(args, { "--body-file", template })
			else
				table.insert(args, "--fill")
			end

			notify.notify("Create", "creating PR…", vim.log.levels.INFO, { id = "prs_loading" })
			gh.run(args, { cwd = repo.root }, function(stdout, create_err)
				if create_err then
					-- `a pull request for branch "x" into branch "main" already exists:`
					if create_err.message:match("already exists") then
						notify.notify("Create", "PR already exists, opening it", vim.log.levels.INFO)
						M.view(win)
						return
					end
					notify.error(create_err)
					return
				end
				local number = tonumber((stdout or ""):match("/pull/(%d+)"))
				notify.notify("Created", vim.trim(stdout or ""), vim.log.levels.INFO)
				if number then
					view().open(repo.name, number, { win = win })
				else
					M.view(win)
				end
			end)
		end)
	end)
end

---@param win integer? where to open it, defaults to the current window as of this call
function M.view(win)
	win = win or vim.api.nvim_get_current_win()
	with_current_pr(function(current)
		view().open(current.repo.name, current.number, { win = win })
	end)
end

function M.find()
	local win = vim.api.nvim_get_current_win()
	context.repo(function(repo, err)
		if err then
			notify.error(err)
			return
		end
		vim.ui.input({ prompt = "PR number: " }, function(input)
			local number = tonumber(vim.trim(input or ""):match("^#?(%d+)$"))
			if number then
				view().open(repo.name, number, { win = win })
			elseif input and input ~= "" then
				notify.notify("Find", "not a PR number: " .. input, vim.log.levels.WARN)
			end
		end)
	end)
end

function M.resume()
	local last = view().last_viewed()
	if last then
		view().open(last.repo, last.number)
		return
	end
	M.view()
end

function M.diff()
	with_current_pr(function(current)
		require("prs.diff").pick(current.repo.name, current.number)
	end)
end

function M.dashboard()
	require("prs.dashboard").open()
end

function M.open()
	with_current_pr(function(current)
		vim.ui.open(current.url)
	end)
end

function M.url()
	with_current_pr(function(current)
		vim.fn.setreg("+", current.url)
		notify.notify("Copied", current.url, vim.log.levels.INFO)
	end)
end

function M.repo()
	context.repo(function(repo, err)
		if err then
			notify.error(err)
			return
		end
		vim.ui.open(repo.url)
	end)
end

---@class PrsLauncherAction : HonchoItem
---@field list integer? 1-based index into config.lists, for the List actions

---@param index integer 1-based index into config.lists
---@return PrsLauncherAction
local function list_action(index)
	return {
		icon = style.ICONS.list,
		label = "List",
		color = style.MENU.edit,
		list = index,
		action = function()
			local list = config.options.lists[index]
			if list then
				require("prs.list").open(list.name)
			else
				notify.notify("Config Error", string.format("no list #%d in `lists`", index), vim.log.levels.WARN)
			end
		end,
	}
end

-- By id: config `menu.actions` picks and orders them. Keys must match config.ACTIONS.
---@type table<string, PrsLauncherAction>
M.ACTIONS = {
	create = { icon = style.ICONS.create, label = "Create", color = style.MENU.create, desc = "draft from the last commit", action = M.create },
	view = { icon = style.ICONS.pr, label = "View", color = style.MENU.navigate, desc = "this branch's PR", action = M.view },
	find = { icon = style.ICONS.search, label = "Find PR", color = style.MENU.navigate, desc = "by number", action = M.find },
	resume = { icon = style.ICONS.resume, label = "Resume", color = style.MENU.navigate, desc = "last viewed PR", action = M.resume },
	diff = { icon = style.ICONS.diff, label = "Diff", color = style.MENU.navigate, desc = "review this branch's PR", action = M.diff },
	dashboard = { icon = style.ICONS.eye, label = "Dashboard", color = style.MENU.navigate, desc = "all your PRs, in one buffer", action = M.dashboard },
	list = list_action(1),
	list_review = list_action(2),
	list_branch = list_action(3),
	open = { icon = style.ICONS.browser, label = "Open", color = style.MENU.browser, desc = "in the browser", action = M.open },
	url = { icon = style.ICONS.copy, label = "Url", color = style.MENU.copy, desc = "copy", action = M.url },
	repo = { icon = style.ICONS.repo, label = "Open repo", color = style.MENU.browser, desc = "in the browser", action = M.repo },
}

---@return HonchoItem[]
function M.items()
	local items = {}
	for _, id in ipairs(config.options.menu.actions) do
		local item = vim.deepcopy(M.ACTIONS[id])
		item.action = M.ACTIONS[id].action
		if item.list then
			local list = config.options.lists[item.list]
			if list then
				item.label = "List · " .. list.name
				table.insert(items, item)
			end
		else
			table.insert(items, item)
		end
	end
	return items
end

function M.open_menu()
	honcho.menu("PR", M.items(), { border_color = config.options.menu.border_color })
end

---@param id string
function M.run(id)
	local action = M.ACTIONS[id]
	if not action then
		notify.notify("Unknown Action", string.format('no action "%s"', id), vim.log.levels.ERROR)
		return
	end
	action.action()
end

return M
