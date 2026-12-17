local context = require("prs.context")
local gh = require("prs.gh")
local honcho = require("honcho")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local style = require("prs.style")

local M = {}

---@param line integer
function M.goto_line(line)
	local count = vim.api.nvim_buf_line_count(0)
	pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, math.min(line, count)), 0 })
	vim.cmd("normal! zz")
end

---@param buf integer
---@return boolean
local function shows_file(buf)
	return vim.bo[buf].buftype == "" or vim.api.nvim_buf_get_name(buf):match("^prs://[^/]+/[^/]+/blob/") ~= nil
end

---Files opened from a PR buffer go beside it, not over it: into a window of the tab
---already showing a file (the previous one first, so jumping between threads doesn't
---pile up splits), else a new split to its right. Elsewhere, the current window.
function M.focus_file_window()
	local from = vim.api.nvim_get_current_win()
	local peek = require("prs.peek")
	if peek.is(from) then
		from = peek.release(from)
		vim.api.nvim_set_current_win(from)
	elseif not require("prs.view").session(vim.api.nvim_win_get_buf(from)) then
		return
	end
	local candidates = { vim.fn.win_getid(vim.fn.winnr("#")) }
	vim.list_extend(candidates, vim.api.nvim_tabpage_list_wins(0))
	for _, win in ipairs(candidates) do
		if
			win ~= 0
			and win ~= from
			and vim.api.nvim_win_get_config(win).relative == ""
			and shows_file(vim.api.nvim_win_get_buf(win))
		then
			vim.api.nvim_set_current_win(win)
			return
		end
	end
	-- Wiped as soon as the file replaces it.
	local placeholder = vim.api.nvim_create_buf(false, true)
	vim.bo[placeholder].bufhidden = "wipe"
	vim.api.nvim_open_win(placeholder, true, { split = "right", win = from })
end

---The cwd's clone of the PR's repo: nil (and no error) when the cwd is another repo.
---@param pr PrsPullRequest
---@param callback fun(clone: PrsRepo?, err: PrsError?)
local function local_clone(pr, callback)
	context.repo(function(repo, err)
		if err then
			callback(nil, err)
			return
		end
		callback(repo.name:lower() == pr.repo:lower() and repo or nil, nil)
	end)
end

---@param pr PrsPullRequest
---@param clone PrsRepo
---@param on_done fun()
local function checkout_in(pr, clone, on_done)
	notify.notify("Checkout", "checking out " .. pr.head .. "…", vim.log.levels.INFO)
	pr_api.checkout(pr.repo, pr.number, clone.root, function(_, err)
		if err then
			notify.error(err)
			return
		end
		-- Buffers of files the checkout changed are stale now.
		vim.cmd("checktime")
		on_done()
	end)
end

---@param pr PrsPullRequest
function M.checkout(pr)
	local_clone(pr, function(clone, err)
		if err then
			notify.error(err)
			return
		end
		if not clone then
			notify.notify("Checkout", "Neovim's cwd isn't a clone of " .. pr.repo, vim.log.levels.WARN)
			return
		end
		checkout_in(pr, clone, function()
			notify.notify("Checkout", "on " .. pr.head, vim.log.levels.INFO)
		end)
	end)
end

---Read-only copy of `path` at `ref`, fetched from GitHub: needs no clone and leaves
---the working tree alone.
---@param pr PrsPullRequest
---@param ref string? defaults to the PR's head commit
function M.open_snapshot(pr, path, line, ref)
	ref = ref or pr.head_oid
	local name = string.format("prs://%s/blob/%s/%s", pr.repo, ref:sub(1, 12), path)
	local existing = vim.fn.bufnr(name)
	if existing ~= -1 and vim.api.nvim_buf_is_loaded(existing) then
		M.focus_file_window()
		vim.api.nvim_set_current_buf(existing)
		M.goto_line(line)
		return
	end
	pr_api.file_at(pr.repo, ref, path, function(content, err)
		if err then
			notify.error(err)
			return
		end
		local buf = vim.api.nvim_create_buf(true, false)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].bufhidden = "hide"
		vim.bo[buf].swapfile = false
		pcall(vim.api.nvim_buf_set_name, buf, name)
		local lines = vim.split(content or "", "\n", { plain = true })
		if lines[#lines] == "" then
			table.remove(lines)
		end
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
		local ft = vim.filetype.match({ filename = path, buf = buf })
		if ft then
			vim.bo[buf].filetype = ft
		end
		M.focus_file_window()
		vim.api.nvim_set_current_buf(buf)
		M.goto_line(line)
	end)
end

local function open_local(root, path, line)
	local full = root .. "/" .. path
	if not vim.uv.fs_stat(full) then
		notify.notify("Not Found", path .. " doesn't exist in the working tree", vim.log.levels.WARN)
		return
	end
	M.focus_file_window()
	vim.cmd.edit(vim.fn.fnameescape(full))
	M.goto_line(line)
end

---@param pr PrsPullRequest
---@param callback fun(clone: PrsRepo?, checked_out: boolean, branch: string?) clone: nil when the cwd is another repo
local function checkout_state(pr, callback)
	local_clone(pr, function(clone)
		if not clone then
			callback(nil, false)
			return
		end
		gh.git({ "rev-parse", "HEAD", "--abbrev-ref", "HEAD" }, { cwd = clone.root }, function(stdout)
			local parts = vim.split(vim.trim(stdout or ""), "\n")
			local head_sha, branch = parts[1], parts[2]
			callback(clone, head_sha == pr.head_oid or branch == pr.head, branch)
		end)
	end)
end

---@param pr PrsPullRequest
---@param branch string?
local function not_checked_out_title(pr, branch)
	return string.format("#%d isn't checked out (on %s)", pr.number, branch or "?")
end

---@param pr PrsPullRequest
---@param clone PrsRepo
---@param then_do fun()
---@return HonchoItem
local function checkout_item(pr, clone, then_do)
	return {
		icon = style.ICONS.branch,
		label = "Checkout " .. pr.head,
		color = style.MENU.create,
		action = function()
			checkout_in(pr, clone, then_do)
		end,
	}
end

---`path` at `line` as of the PR's head: the local file when the PR's branch or commit
---is checked out, else the user picks checkout, snapshot, or the local file anyway.
---@param pr PrsPullRequest
---@param opts { deleted: boolean? }?
function M.open(pr, path, line, opts)
	if opts and opts.deleted then
		M.open_snapshot(pr, path, line, pr.base)
		return
	end
	checkout_state(pr, function(clone, checked_out, branch)
		if not clone then
			M.open_snapshot(pr, path, line)
			return
		end
		if checked_out then
			open_local(clone.root, path, line)
			return
		end
		honcho.menu(not_checked_out_title(pr, branch), {
			checkout_item(pr, clone, function()
				open_local(clone.root, path, line)
			end),
			{
				icon = style.ICONS.snapshot,
				label = "Open read-only snapshot",
				color = style.MENU.navigate,
				desc = pr.head_oid:sub(1, 7),
				action = function()
					M.open_snapshot(pr, path, line)
				end,
			},
			{
				icon = style.ICONS.local_file,
				label = "Open the local file anyway",
				color = style.MENU.muted,
				desc = "may not match the diff",
				action = function()
					open_local(clone.root, path, line)
				end,
			},
		})
	end)
end

---Calls `on_ready` with the clone's root once the PR's branch or commit is checked out
---in it, offering to check it out first when it isn't. For local edits: no snapshot.
---@param pr PrsPullRequest
---@param on_ready fun(root: string)
function M.with_checkout(pr, on_ready)
	checkout_state(pr, function(clone, checked_out, branch)
		if not clone then
			notify.notify("Not a Clone", "Neovim's cwd isn't a clone of " .. pr.repo, vim.log.levels.WARN)
			return
		end
		if checked_out then
			on_ready(clone.root)
			return
		end
		honcho.menu(not_checked_out_title(pr, branch), {
			checkout_item(pr, clone, function()
				on_ready(clone.root)
			end),
			{ icon = style.ICONS.cancel, label = "Cancel", color = style.MENU.muted, action = function() end },
		})
	end)
end

---@param pr PrsPullRequest
---@param thread PrsThread
function M.open_thread(pr, thread)
	if thread.is_outdated then
		notify.notify("Outdated", "the code this thread is on has changed since, the line may have moved", vim.log.levels.INFO)
	end
	M.open(pr, thread.path, thread.line or thread.original_line or 1)
end

return M
