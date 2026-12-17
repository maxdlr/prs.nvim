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

---A sibling checkout first, like honcho.
local legolar = find(vim.env.LEGOLAR_DIR or vim.fs.joinpath(root, "..", "legolar.nvim"), "legolar.nvim", "https://github.com/maxdlr/legolar.nvim")

-- Explicit runtimepath and no packpath: Neovim's Lua loader also searches
-- pack/*/opt/*, and installed plugins (telescope, snacks) ship their own
-- tests/helpers.lua that would shadow ours.
-- Neovim's own runtime dirs ($VIMRUNTIME, lib/nvim with the bundled parsers) stay.
local nvim_prefix = vim.fn.fnamemodify(vim.env.VIMRUNTIME, ":h:h:h")
local rtp = { root, plenary, snacks, honcho, legolar }
for _, path in ipairs(vim.opt.rtp:get()) do
	if vim.startswith(path, nvim_prefix) and not path:match("/site") then
		table.insert(rtp, path)
	end
end
vim.o.packpath = ""
vim.opt.rtp = rtp

---Tests never touch the system clipboard: `+` and `*` live in this table, which
---`prs_test_clipboard.reset()` empties.
local clipboard = { store = {} }
function clipboard.reset()
	clipboard.store = { ["+"] = { { "" }, "v" }, ["*"] = { { "" }, "v" } }
end
clipboard.reset()
_G.prs_test_clipboard = clipboard
local function copy(register)
	return function(lines, regtype)
		clipboard.store[register] = { vim.deepcopy(lines), regtype }
	end
end
local function paste(register)
	return function()
		return clipboard.store[register]
	end
end
vim.g.clipboard = {
	name = "prs-test",
	copy = { ["+"] = copy("+"), ["*"] = copy("*") },
	paste = { ["+"] = paste("+"), ["*"] = paste("*") },
	cache_enabled = 0,
}

vim.cmd("runtime plugin/plenary.vim")
vim.o.swapfile = false
vim.o.shadafile = "NONE"
