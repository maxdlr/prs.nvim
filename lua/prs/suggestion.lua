-- GitHub's suggested changes: a ```suggestion block in a review comment replaces the
-- lines the comment is on. Shown as a diff of those lines against the suggestion, and
-- applied locally only where those exact lines, and the ones above them, are found.

local style = require("prs.style")

local M = {}

-- Lines above the commented ones checked when applying, like `git apply`'s context: a
-- bare `}` or `end` matches anywhere, the code around it doesn't.
local CONTEXT_LINES = 3

---@class PrsSuggestion
---@field row integer 1-based line of its label in the rendered body, the diff right below
---@field original string[]? the lines it replaces, as of the comment; nil when unknown
---@field context string[] the lines right above `original`, as of the comment
---@field replacement string[]

---@class PrsCommentedLines
---@field original string[]
---@field context string[]

---The head-side lines a comment is on, GitHub's diff hunk ending at its last one, and
---the lines above them.
---@param diff_hunk string
---@param count integer
---@return PrsCommentedLines
function M.commented_lines(diff_hunk, count)
	local lines = {}
	for _, line in ipairs(vim.split(diff_hunk, "\n", { plain = true })) do
		local prefix = line:sub(1, 1)
		if prefix == " " or prefix == "+" then
			table.insert(lines, line:sub(2))
		end
	end
	local first = math.max(1, #lines - count + 1)
	return {
		original = vim.list_slice(lines, first, #lines),
		context = vim.list_slice(lines, math.max(1, first - CONTEXT_LINES), first - 1),
	}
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

---Each suggestion block becomes a label line and a diff block, "-" lines from
---`commented.original`.
---@param body string
---@param commented PrsCommentedLines? nil: unknown, only the "+" lines are shown
---@return string body
---@return PrsSuggestion[]? suggestions
function M.render(body, commented)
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
			table.insert(out, style.SUGGESTION.text)
			table.insert(suggestions, {
				row = #out,
				original = commented and commented.original,
				context = commented and commented.context or {},
				replacement = replacement,
			})
			table.insert(out, fence .. "diff")
			for _, line in ipairs(commented and commented.original or {}) do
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

---@param lines string[]
---@param block string[]
---@return integer[] 1-based rows where `block` starts
local function find_all(lines, block)
	local found = {}
	for start = 1, #lines - #block + 1 do
		local ok = true
		for j = 1, #block do
			if lines[start + j - 1] ~= block[j] then
				ok = false
				break
			end
		end
		if ok then
			table.insert(found, start)
		end
	end
	return found
end

---Where the suggestion's lines are in `lines`: at `expected` when they're there, else at
---the one place in the file they are. Never a guess: nil, with the reason, when they're
---nowhere or in several places.
---@param lines string[] the file
---@param s PrsSuggestion
---@param expected integer 1-based row the original lines should start at
---@return integer? start 1-based row of the lines to replace
---@return string? reason when not found
function M.locate(lines, s, expected)
	if not s.original then
		return nil, "it's on the base side of the diff"
	end
	local function starts(block)
		local rows = find_all(lines, vim.list_extend(vim.deepcopy(s.context), block))
		return vim.tbl_map(function(row)
			return row + #s.context
		end, rows)
	end

	local found = starts(s.original)
	if vim.tbl_contains(found, expected) then
		return expected
	end
	if #found == 1 then
		return found[1]
	end
	if #found > 1 then
		return nil, string.format("its lines are in %d places, not at line %d", #found, expected)
	end
	if #s.replacement > 0 then
		local applied = starts(s.replacement)
		if vim.tbl_contains(applied, expected) or #applied == 1 then
			return nil, "it's already applied"
		end
	end
	return nil, "the lines it replaces aren't in the file anymore"
end

return M
