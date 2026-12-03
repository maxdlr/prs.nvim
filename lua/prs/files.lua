local context = require("prs.context")
local gh = require("prs.gh")
local menu = require("prs.menu")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local style = require("prs.style")

local M = {}

---@param line integer
local function goto_line(line)
	local count = vim.api.nvim_buf_line_count(0)
	pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, math.min(line, count)), 0 })
	vim.cmd("normal! zz")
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
		vim.api.nvim_set_current_buf(existing)
		goto_line(line)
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
		vim.api.nvim_set_current_buf(buf)
		goto_line(line)
	end)
end

local function open_local(root, path, line)
	local full = root .. "/" .. path
	if not vim.uv.fs_stat(full) then
		notify.notify("Not Found", path .. " doesn't exist in the working tree", vim.log.levels.WARN)
		return
	end
	vim.cmd.edit(vim.fn.fnameescape(full))
	goto_line(line)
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
	local_clone(pr, function(clone)
		if not clone then
			M.open_snapshot(pr, path, line)
			return
		end
		gh.git({ "rev-parse", "HEAD", "--abbrev-ref", "HEAD" }, { cwd = clone.root }, function(stdout)
			local parts = vim.split(vim.trim(stdout or ""), "\n")
			local head_sha, branch = parts[1], parts[2]
			if head_sha == pr.head_oid or branch == pr.head then
				open_local(clone.root, path, line)
				return
			end
			menu.open(string.format("#%d isn't checked out (on %s)", pr.number, branch or "?"), {
				{
					icon = style.ICONS.branch,
					label = "Checkout " .. pr.head,
					color = style.MENU.create,
					action = function()
						checkout_in(pr, clone, function()
							open_local(clone.root, path, line)
						end)
					end,
				},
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
