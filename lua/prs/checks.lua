local menu = require("prs.menu")
local notify = require("prs.notify")
local repo_api = require("prs.repo")
local style = require("prs.style")

local M = {}

local MAX_LOG_LINES = 5000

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
	repo_api.check_log(session.pr.repo, check, function(log, err)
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
		repo_api.rerun_failed(
			session.pr.repo,
			check.run_id,
			require("prs.view").after_write(session, "re-running " .. check.name)
		)
	end)
end

---Logs and re-run exist for GitHub Actions checks only; others just open their page.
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
			color = style.MENU.navigate,
			action = function()
				load_log(session, check)
			end,
		},
	}
	if check.state == "failure" then
		table.insert(items, {
			label = "Re-run failed jobs…",
			color = style.CHECKS.pending.color,
			action = function()
				confirm_rerun(session, check)
			end,
		})
	end
	table.insert(items, {
		label = "Open in browser",
		color = style.MENU.browser,
		action = function()
			vim.ui.open(check.url)
		end,
	})
	menu.open(check.name, items)
end

---@param session PrsSession
function M.open(session)
	local pr = session.pr
	if #pr.checks == 0 then
		notify.notify("Checks", "no checks on the last commit", vim.log.levels.INFO)
		return
	end
	local checks = vim.deepcopy(pr.checks)
	table.sort(checks, function(a, b)
		local rank_a, rank_b = style.CHECKS[a.state].rank, style.CHECKS[b.state].rank
		if rank_a ~= rank_b then
			return rank_a < rank_b
		end
		return a.name < b.name
	end)
	local items = vim.tbl_map(function(check)
		local check_style = style.CHECKS[check.state]
		return {
			icon = check_style.icon,
			label = check.name,
			color = check_style.color,
			desc = check.url and "" or "(no link)",
			action = function()
				M.check_menu(session, check)
			end,
		}
	end, checks)
	menu.open("Checks", items)
end

return M
