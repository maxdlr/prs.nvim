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
---drawn as pills. Text without HTML comes back unchanged.
---@param body string
---@return string body
---@return table<integer, PrsSeverity>? flags line index (1-based, in the returned body) -> severity
function M.clean(body)
	if not body:find("[<%[\226]") then
		return body, nil
	end
	body = body:gsub("<!%-%-.-%-%->", "")
	local lines, flags = {}, {}
	for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
		-- Link definitions GitHub never displays (`[vc]: #data`). Ones pointing at a URL
		-- stay: a `[text][ref]` may use them.
		local hidden = line:match("^%s*%[[^%]]+%]:%s*%S") and not line:match("^%s*%[[^%]]+%]:%s*<?https?://")
		if not hidden then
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

return M
