-- GitHub's suggested changes: a ```suggestion block in a review comment replaces the
-- lines the comment is on. Shown as a diff of those lines against the suggestion.

local M = {}

---@class PrsSuggestion
---@field row integer 1-based line of the diff's opening fence in the rendered body
---@field original string[]? the lines it replaces, as of the comment; nil when unknown
---@field replacement string[]

---The head-side lines a comment is on: GitHub's diff hunk ends at its last one.
---@param diff_hunk string
---@param count integer
---@return string[]
function M.commented_lines(diff_hunk, count)
	local lines = {}
	for _, line in ipairs(vim.split(diff_hunk, "\n", { plain = true })) do
		local prefix = line:sub(1, 1)
		if prefix == " " or prefix == "+" then
			table.insert(lines, line:sub(2))
		end
	end
	return vim.list_slice(lines, math.max(1, #lines - count + 1), #lines)
end

---@param lines string[]
---@param from integer
---@param fence string the opening backticks
---@return integer? row of the closing fence
local function closing(lines, from, fence)
	for i = from, #lines do
		local marker = lines[i]:match("^%s*(`+)%s*$")
		if marker and #marker >= #fence then
			return i
		end
	end
end

---Each suggestion block becomes a diff block, "-" lines from `original`.
---@param body string
---@param original string[]? the commented lines; nil: only the "+" lines
---@return string body
---@return PrsSuggestion[]? suggestions
function M.render(body, original)
	if not body:find("```", 1, true) then
		return body, nil
	end
	local lines = vim.split(body, "\n", { plain = true })
	local out, suggestions = {}, {}
	local i = 1
	while i <= #lines do
		local fence = lines[i]:match("^%s*(```+)%s*suggestion%s*$")
		local close = fence and closing(lines, i + 1, fence)
		if close then
			local replacement = vim.list_slice(lines, i + 1, close - 1)
			table.insert(suggestions, { row = #out + 1, original = original, replacement = replacement })
			table.insert(out, fence .. "diff")
			for _, line in ipairs(original or {}) do
				table.insert(out, "-" .. line)
			end
			for _, line in ipairs(replacement) do
				table.insert(out, "+" .. line)
			end
			table.insert(out, fence)
			i = close + 1
		else
			table.insert(out, lines[i])
			i = i + 1
		end
	end
	return table.concat(out, "\n"), #suggestions > 0 and suggestions or nil
end

return M
