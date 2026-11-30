local M = {}

---Toast with the category in the title (e.g. "PRs · Saved") and the detail as body.
---@param category string
---@param message string
---@param level integer vim.log.levels.*
---@param opts table? Extra vim.notify options, e.g. `id` to replace a previous toast
function M.notify(category, message, level, opts)
	vim.notify(message, level, vim.tbl_extend("force", opts or {}, { title = "PRs · " .. category }))
end

---@param err PrsError
function M.error(err)
	M.notify(err.category, err.message, vim.log.levels.ERROR)
end

return M
