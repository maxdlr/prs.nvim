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

for _, what in ipairs({ "open", "copy" }) do
	vim.keymap.set("n", "<Plug>(prs-airtable-" .. what .. ")", function()
		require("prs.airtable").at_cursor(what)
	end, { desc = "PR: Airtable " .. what })
end

vim.keymap.set("n", "<Plug>(prs-linked)", function()
	require("prs.linked").at_cursor()
end, { desc = "PR: open the linked PRs" })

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
