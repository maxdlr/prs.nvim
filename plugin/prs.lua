if vim.g.loaded_prs then
	return
end
vim.g.loaded_prs = true

vim.api.nvim_create_user_command("Prs", function(opts)
	require("prs").menu(opts.args ~= "" and opts.args or nil)
end, {
	nargs = "?",
	desc = "PR launcher menu, or run one of its actions",
	complete = function()
		return require("prs.config").ACTIONS
	end,
})

vim.api.nvim_create_user_command("PrsView", function(opts)
	local number = opts.args ~= "" and tonumber((opts.args:gsub("^#", ""))) or nil
	require("prs").view(number)
end, {
	nargs = "?",
	desc = "Open a PR (default: the current branch's) in the PR buffer",
})

vim.api.nvim_create_user_command("PrsList", function(opts)
	require("prs").list(opts.args ~= "" and opts.args or nil)
end, {
	nargs = "?",
	desc = "Open a PR list",
	complete = function()
		return require("prs").list_names()
	end,
})

vim.api.nvim_create_user_command("PrsDiff", function()
	require("prs").diff()
end, { desc = "Review diff picker" })

for _, action in ipairs(require("prs.config").DASHBOARD_ACTIONS) do
	vim.keymap.set("n", "<Plug>(prs-dashboard-" .. action .. ")", function()
		require("prs.dashboard").run(action)
	end, { desc = "PR dashboard: " .. action })
end

vim.keymap.set("n", "<Plug>(prs-approve)", function()
	require("prs.actions").approve_current()
end, { desc = "PR: approve the PR of this buffer" })

vim.keymap.set("n", "<Plug>(prs-update-branch)", function()
	require("prs.actions").update_branch_current()
end, { desc = "PR: merge the base into the branch of this buffer" })

for _, what in ipairs({ "open", "copy" }) do
	vim.keymap.set("n", "<Plug>(prs-airtable-" .. what .. ")", function()
		require("prs.airtable").at_cursor(what)
	end, { desc = "PR: Airtable " .. what })
end

vim.keymap.set("n", "<Plug>(prs-linked)", function()
	require("prs.linked").at_cursor()
end, { desc = "PR: open the linked PRs" })

vim.keymap.set("n", "<Plug>(prs-stack)", function()
	local session = require("prs.view").session()
	if session then
		require("prs.stack").open_menu(session)
	end
end, { desc = "PR: open a PR of the stack of this buffer" })

vim.keymap.set("n", "<Plug>(prs-stack-open)", function()
	local session = require("prs.view").session()
	if session and not require("prs.stack").open_at_cursor(session) then
		require("prs.notify").notify("Stack", "no line of the stack under the cursor", vim.log.levels.INFO)
	end
end, { desc = "PR: open the PR of the stack line under the cursor in a split" })

for _, what in ipairs({ "update", "search" }) do
	vim.keymap.set("n", "<Plug>(prs-stack-" .. what .. ")", function()
		local session = require("prs.view").session()
		if session then
			require("prs.stack").update(session.pr, session)
		end
	end, { desc = "PR: " .. what .. " the stack of this buffer from the order of its branches" })
end

-- Also what makes session restore reopen PR buffers.
vim.api.nvim_create_autocmd("BufReadCmd", {
	group = vim.api.nvim_create_augroup("prs_scheme", { clear = true }),
	pattern = "prs://*",
	callback = function(args)
		local view = require("prs.view")
		local repo, number = view.parse_name(args.match)
		if not repo then
			return
		end
		view.open(repo, number, { buf = args.buf })
	end,
})
