local M = {}

---@alias PrsHealthStatus "ok"|"warn"|"error"|"info"

---@class PrsHealthItem
---@field status PrsHealthStatus
---@field message string

local LIST_STATES = { "open", "closed", "merged", "all" }

M.has_module = function(name)
	return (pcall(require, name))
end
M.executable = vim.fn.executable
M.getenv = os.getenv
M.system = vim.system

---@param cmd string[]
---@return string? first line of stdout
local function first_line(cmd)
	local ok, result = pcall(function()
		return M.system(cmd, { text = true }):wait(5000)
	end)
	if not ok or not result or result.code ~= 0 then
		return nil
	end
	return vim.trim((result.stdout or ""):match("^[^\n]*"))
end

---@param items PrsHealthItem[]
---@param status PrsHealthStatus
---@param message string
local function add(items, status, message)
	table.insert(items, { status = status, message = message })
end

---@param items PrsHealthItem[]
local function check_neovim(items)
	if vim.fn.has("nvim-0.10") == 1 then
		local v = vim.version()
		add(items, "ok", string.format("Neovim %d.%d.%d (>= 0.10 required)", v.major, v.minor, v.patch))
	else
		add(items, "error", "Neovim >= 0.10 is required")
	end
end

---@param items PrsHealthItem[]
local function check_dependencies(items)
	if M.has_module("snacks") then
		add(items, "ok", "snacks.nvim found")
		if require("snacks").picker == nil then
			add(items, "error", "snacks.nvim has no `picker` module: enable it in the Snacks setup")
		end
	else
		add(items, "error", "snacks.nvim not found (required for pickers)")
	end
	local has_honcho, honcho = pcall(require, "honcho")
	if not has_honcho then
		add(items, "error", "honcho.nvim not found (required for menus): install maxdlr/honcho.nvim")
	elseif honcho.api_version ~= 1 then
		add(items, "error", "honcho.nvim API v1 is required, found v" .. tostring(honcho.api_version))
	elseif not (honcho.has and honcho.has("focus") and honcho.has("float")) then
		add(items, "error", "honcho.nvim is too old: update it (the focus and float parts are required)")
	else
		add(items, "ok", "honcho.nvim found (API v1, focus and float)")
	end
	if M.has_module("legolar") then
		add(items, "ok", "legolar.nvim found")
	else
		add(items, "error", "legolar.nvim not found (required for the dashboard): install maxdlr/legolar.nvim")
	end
end

---@param items PrsHealthItem[]
local function check_cli(items)
	if M.executable("gh") == 1 then
		add(items, "ok", first_line({ "gh", "--version" }) or "`gh` found in PATH")
	else
		add(items, "error", "`gh` not found in PATH (every command goes through the GitHub CLI)")
	end
	if M.executable("git") == 1 then
		add(items, "ok", first_line({ "git", "--version" }) or "`git` found in PATH")
	else
		add(items, "error", "`git` not found in PATH (used to find the repository and the branch)")
	end
	local token_var = (M.getenv("GH_TOKEN") or "") ~= "" and "GH_TOKEN"
		or (M.getenv("GITHUB_TOKEN") or "") ~= "" and "GITHUB_TOKEN"
	if token_var then
		add(items, "info", string.format("environment variable %s is set: gh uses it to authenticate", token_var))
	else
		add(items, "info", "no GH_TOKEN / GITHUB_TOKEN: gh uses its own login (check with `gh auth status`; not run here)")
	end
end

---@param items PrsHealthItem[]
---@param options PrsConfig
local function check_config(items, options)
	local valid = true
	local function problem(message)
		valid = false
		add(items, "error", message)
	end
	if #options.lists == 0 then
		problem("`lists` is empty: no PR list to open")
	end
	for _, list in ipairs(options.lists) do
		if list.state ~= nil and not vim.tbl_contains(LIST_STATES, list.state) then
			problem(string.format("list %q has state %q (expected one of: %s)", list.name, tostring(list.state), table.concat(LIST_STATES, ", ")))
		end
	end
	if #options.menu.actions == 0 then
		problem("`menu.actions` is empty: the launcher has no entry")
	end
	if type(options.limit) ~= "number" or options.limit < 1 then
		problem("`limit` must be a positive number")
	end
	if type(options.autosave.debounce_ms) ~= "number" or options.autosave.debounce_ms < 0 then
		problem("`autosave.debounce_ms` must be a number >= 0")
	end
	if type(options.protected_branches) ~= "table" then
		problem("`protected_branches` must be a list of branch names")
	end
	if require("prs.config").legacy_dashboard then
		add(
			items,
			"warn",
			"old dashboard config shape (`dashboard.sections`, `dashboard.disable`, widths in `dashboard.columns`): "
				.. "it still works; see `:help prs-config` (`dashboard.columns`, `dashboard.layout`)"
		)
	end
	if valid then
		add(items, "ok", "configuration is valid")
	end
end

---@return PrsHealthItem[]
function M.collect()
	local items = {}
	check_neovim(items)
	check_dependencies(items)
	check_cli(items)
	check_config(items, require("prs.config").options)
	return items
end

function M.check()
	vim.health.start("prs")
	for _, item in ipairs(M.collect()) do
		vim.health[item.status](item.message)
	end
end

return M
