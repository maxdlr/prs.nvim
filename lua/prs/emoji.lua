---GitHub emoji shortcodes (`:sparkles:`) in the titles of PRs, as GitHub shows them.

local M = {}

---@type table<string, string>?
local codes

---@return table<string, string>
local function load()
	if not codes then
		codes = require("prs.emoji_data")
	end
	return codes
end

---Replaces every known `:code:` by its emoji. An unknown code stays as it is. The code list
---(about 1,900 entries) is only loaded the first time a text holds something that looks like one.
---@param text string
---@return string
function M.replace(text)
	if type(text) ~= "string" or not text:find(":", 1, true) then
		return text
	end
	local out = text:gsub(":([%w_%+%-]+):", function(name)
		return load()[name]
	end)
	return out
end

---@return boolean whether the code list is in memory
function M._loaded()
	return codes ~= nil
end

function M._reset()
	codes = nil
	package.loaded["prs.emoji_data"] = nil
end

return M
