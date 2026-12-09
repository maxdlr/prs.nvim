-- Headless test environment: this plugin + plenary + snacks, nothing from the user's
-- config or installed plugins.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local data = vim.fn.stdpath("data")

---@param env string? override from the environment
---@param name string plugin directory name
---@param url string clone source when it's installed nowhere
local function find(env, name, url)
	local candidates = {
		env or "",
		data .. "/site/pack/core/opt/" .. name,
		data .. "/lazy/" .. name,
		root .. "/.tests/" .. name,
	}
	for _, path in ipairs(candidates) do
		if path ~= "" and vim.uv.fs_stat(path) then
			return path
		end
	end
	local dest = root .. "/.tests/" .. name
	vim.fn.system({ "git", "clone", "--depth=1", url, dest })
	return dest
end

local plenary = find(vim.env.PLENARY_DIR, "plenary.nvim", "https://github.com/nvim-lua/plenary.nvim")
local snacks = find(vim.env.SNACKS_DIR, "snacks.nvim", "https://github.com/folke/snacks.nvim")
-- A sibling checkout first: prs is developed against the local honcho.
local honcho = find(vim.env.HONCHO_DIR or vim.fs.joinpath(root, "..", "honcho.nvim"), "honcho.nvim", "https://github.com/maxdlr/honcho.nvim")

-- Explicit runtimepath and no packpath: Neovim's Lua loader also searches
-- pack/*/opt/*, and installed plugins (telescope, snacks) ship their own
-- tests/helpers.lua that would shadow ours.
-- Neovim's own runtime dirs ($VIMRUNTIME, lib/nvim with the bundled parsers) stay.
local nvim_prefix = vim.fn.fnamemodify(vim.env.VIMRUNTIME, ":h:h:h")
local rtp = { root, plenary, snacks, honcho }
for _, path in ipairs(vim.opt.rtp:get()) do
	if vim.startswith(path, nvim_prefix) and not path:match("/site") then
		table.insert(rtp, path)
	end
end
vim.o.packpath = ""
vim.opt.rtp = rtp

vim.cmd("runtime plugin/plenary.vim")
vim.o.swapfile = false
vim.o.shadafile = "NONE"
