local style = require("prs.style")

local M = {}

local ZERO_WIDTH_SPACE = "\226\128\139"

-- Only these are stripped, so `<` in prose (`Vec<String>`) survives.
local STRIP_TAGS = {
	a = true, details = true, div = true, p = true, span = true, sup = true, sub = true,
	source = true, picture = true, img = true, ins = true, kbd = true, ["relative-time"] = true,
	["g-emoji"] = true, center = true, small = true, big = true, u = true, hr = true,
}

---GitHub stores bodies typed in its web UI with CRLF line endings.
---@param text string?
---@return string
function M.normalize_text(text)
	return ((text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))
end

---@param tag string
---@param name string
---@return string?
local function attribute(tag, name)
	return tag:match("%s" .. name .. '%s*=%s*"([^"]*)"') or tag:match("%s" .. name .. "%s*=%s*'([^']*)'")
end

---@param line string
---@return string
local function clean_line(line)
	line = line:gsub("<picture>.-</picture>", function(picture)
		local img = picture:match("<img[^>]*>")
		return img and (attribute(img, "alt") or "") or ""
	end)
	line = line:gsub("<img[^>]*>", function(img)
		return attribute(img, "alt") or ""
	end)
	-- As markdown links, `go` and link concealing work on them. A link around nothing
	-- but an image (an avatar) disappears with it.
	line = line:gsub("(<a%s[^>]*>)(.-)</a>", function(open, inner)
		local href = attribute(open, "href")
		inner = vim.trim((inner:gsub("<[^>]->", "")))
		if inner == "" then
			return ""
		end
		return href and string.format("[%s](%s)", inner, href) or inner
	end)
	-- `![Ready](icon) [Ready](url)`: GitHub shows an icon and a word, we'd show the word twice.
	line = line:gsub("!%[([^%]]*)%]%([^%)]*%)%s*(%[%1%]%()", "%2")
	line = line
		:gsub("<summary>%s*<strong>(.-)</strong>%s*</summary>", "**%1**")
		:gsub("<summary>(.-)</summary>", "**%1**")
		:gsub("</?strong>", "**")
		:gsub("</?b>", "**")
		:gsub("</?em>", "_")
		:gsub("</?code>", "`")
		:gsub("<br%s*/?>", " ")
	line = line:gsub("<(/?)([%a][%w%-]*)[^>]*>", function(_, name)
		return STRIP_TAGS[name:lower()] and "" or nil
	end)
	-- GitHub puts these inside paths in Copilot's tables; they break `/` searches.
	return (line:gsub(ZERO_WIDTH_SPACE, ""))
end

---@param before string
---@param after string
---@return string
local function squeeze(before, after)
	if after == before then
		return after
	end
	return (after:gsub("(%S)  +", "%1 "):gsub("%s+$", ""))
end

---Comment HTML meant for GitHub's page (bots, Copilot) -> readable markdown. Copilot's
---severity badges (`alt="Low severity"`) are cut out and returned as flags, to be
---drawn as pills. Runs of blank lines become one, as GitHub shows them. Text without
---HTML or such runs comes back unchanged.
---@param body string
---@return string body
---@return table<integer, PrsSeverity>? flags line index (1-based, in the returned body) -> severity
function M.clean(body)
	if not body:find("[<%[\226]") and not body:find("\n[ \t]*\n[ \t]*\n") then
		return body, nil
	end
	body = body:gsub("<!%-%-.-%-%->", "")
	local lines, flags = {}, {}
	-- Code is kept as written: `<div>` in a suggestion is code, not markup.
	local fence
	for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
		local marker = line:match("^%s*(```+)")
		-- Link definitions GitHub never displays (`[vc]: #data`). Ones pointing at a URL
		-- stay: a `[text][ref]` may use them.
		local hidden = line:match("^%s*%[[^%]]+%]:%s*%S") and not line:match("^%s*%[[^%]]+%]:%s*<?https?://")
		if fence then
			table.insert(lines, line)
			if marker and #marker >= #fence and line:match("^%s*`+%s*$") then
				fence = nil
			end
		elseif marker then
			fence = marker
			table.insert(lines, line)
		elseif not hidden then
			local flag = style.severity(line:match('alt="(%a+) severity"'))
			if flag then
				line = line:gsub("<picture>.-</picture>%s*", "", 1)
			end
			local was_blank = vim.trim(line) == ""
			line = squeeze(line, clean_line(line))
			local blank = vim.trim(line) == ""
			local only_tags = blank and not was_blank
			local repeated_blank = blank and (#lines == 0 or lines[#lines] == "")
			if not only_tags and not repeated_blank then
				table.insert(lines, blank and "" or line)
				flags[#lines] = flag
			end
		end
	end
	while lines[#lines] == "" do
		table.remove(lines)
	end
	return table.concat(lines, "\n"), next(flags) and flags or nil
end

---@alias PrsChunk { [1]: string, [2]: string?, url: string? } text, highlight, link target

local TABLE_ROW = "^%s*|.*|%s*$"

---@param line string?
---@return boolean
local function is_table_separator(line)
	return line ~= nil and line:match("^%s*[|:%-%s]+$") ~= nil and line:find("|", 1, true) ~= nil and line:find("-", 1, true) ~= nil
end

---@param row string
---@return string[]
local function split_cells(row)
	local inner = vim.trim(row):gsub("^|", ""):gsub("|$", "")
	return vim.tbl_map(vim.trim, vim.split(inner, "|", { plain = true }))
end

---Links become their text (the URL kept on the chunk), code spans lose their backticks.
---@param cell string
---@return PrsChunk[]
local function cell_chunks(cell)
	local chunks, pos = {}, 1
	while pos <= #cell do
		local s, e, text, url = cell:find("%[([^%]]*)%]%(([^%)]*)%)", pos)
		local cs, ce, code = cell:find("`([^`]*)`", pos)
		if cs and (not s or cs < s) then
			s, e, text, url = cs, ce, code, nil
		end
		if not s then
			table.insert(chunks, { cell:sub(pos) })
			break
		end
		if s > pos then
			table.insert(chunks, { cell:sub(pos, s - 1) })
		end
		table.insert(chunks, { text, url and "Underlined" or "@markup.raw", url = url })
		pos = e + 1
	end
	return chunks
end

---@param chunks PrsChunk[]
---@return integer
local function chunks_width(chunks)
	local width = 0
	for _, chunk in ipairs(chunks) do
		width = width + vim.fn.strdisplaywidth(chunk[1])
	end
	return width
end

---@param rows PrsChunk[][][] rows of cells
---@param separator_at integer the separator row; rows above it are headers
---@param widths integer[]
---@return table<integer, PrsChunk[]>
local function draw_table(rows, separator_at, widths)
	local drawn = {}
	for i, cells in ipairs(rows) do
		if i == separator_at then
			local parts = vim.tbl_map(function(w)
				return string.rep("─", w + 2)
			end, widths)
			drawn[i] = { { "├" .. table.concat(parts, "┼") .. "┤", "Comment" } }
		else
			local line = { { "│ ", "Comment" } }
			for c, width in ipairs(widths) do
				local cell = cells[c] or {}
				for _, chunk in ipairs(cell) do
					table.insert(line, {
						chunk[1],
						i < separator_at and "Title" or chunk[2],
						url = chunk.url,
					})
				end
				table.insert(line, { string.rep(" ", width - chunks_width(cell)) })
				table.insert(line, { c < #widths and " │ " or " │", "Comment" })
			end
			drawn[i] = line
		end
	end
	return drawn
end

---Markdown pipe tables, laid out: concealed links make their raw cells line up on
---nothing. One line out per line in, so line-indexed flags still apply.
---@param lines string[]
---@return table<integer, PrsChunk[]> line index -> the chunks replacing that line
function M.tables(lines)
	local out = {}
	local i = 1
	while i <= #lines do
		if lines[i]:match(TABLE_ROW) and is_table_separator(lines[i + 1]) then
			local first = i
			local rows, widths = {}, {}
			while lines[i] and lines[i]:match(TABLE_ROW) do
				local cells = {}
				if i ~= first + 1 then
					for c, cell in ipairs(split_cells(lines[i])) do
						cells[c] = cell_chunks(cell)
						widths[c] = math.max(widths[c] or 0, chunks_width(cells[c]))
					end
				end
				table.insert(rows, cells)
				i = i + 1
			end
			for offset, chunks in pairs(draw_table(rows, 2, widths)) do
				out[first + offset - 1] = chunks
			end
		else
			i = i + 1
		end
	end
	return out
end

---Plain text of a comment body with its tables laid out, for places without highlights.
---@param body string
---@return string[]
function M.plain_lines(body)
	local lines = vim.split(body, "\n", { plain = true })
	for index, chunks in pairs(M.tables(lines)) do
		lines[index] = table.concat(vim.tbl_map(function(chunk)
			return chunk[1]
		end, chunks))
	end
	return lines
end

return M
