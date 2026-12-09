-- Highlight builders are pcall-guarded: a bad color degrades to plain text.

local M = {}

-- For every picker's `main`. On close, snacks focuses its "main" window, which by
-- default skips non-file buffers: from a PR buffer (acwrite) focus would land in another
-- window, and what the action opens or moves would happen there.
M.PICKER_MAIN = { current = true }

local hl_cache = {} ---@type table<string, string>

local function normalize_hex(hex)
	local normalized = tostring(hex or ""):lower():gsub("^#", "")
	if not normalized:match("^%x%x%x%x%x%x$") then
		return nil
	end
	return normalized
end

local function is_bright(normalized)
	local r = tonumber(normalized:sub(1, 2), 16)
	local g = tonumber(normalized:sub(3, 4), 16)
	local b = tonumber(normalized:sub(5, 6), 16)
	return (0.299 * r + 0.587 * g + 0.114 * b) / 255 > 0.5
end

---@param color string? hex ("#7aa2f7") or highlight group
---@param fallback string?
---@return string
function M.fg(color, fallback)
	if not color then
		return fallback or "Normal"
	end
	local normalized = normalize_hex(color)
	if not normalized then
		return color
	end
	local key = "fg" .. normalized
	if not hl_cache[key] then
		pcall(vim.api.nvim_set_hl, 0, "PrsFg" .. normalized, { fg = "#" .. normalized })
		hl_cache[key] = "PrsFg" .. normalized
	end
	return hl_cache[key]
end

-- With a black or white foreground, whichever reads on the color.
---@param color string hex
---@return string
function M.bg(color)
	local normalized = normalize_hex(color)
	if not normalized then
		return "Normal"
	end
	local key = "bg" .. normalized
	if not hl_cache[key] then
		pcall(vim.api.nvim_set_hl, 0, "PrsBg" .. normalized, {
			fg = is_bright(normalized) and "#000000" or "#ffffff",
			bg = "#" .. normalized,
		})
		hl_cache[key] = "PrsBg" .. normalized
	end
	return hl_cache[key]
end

local TINT_STRENGTH = 0.1

---@param rgb integer
---@return number r, number g, number b
local function split_rgb(rgb)
	return math.floor(rgb / 65536) % 256, math.floor(rgb / 256) % 256, rgb % 256
end

---@return integer rgb Background of the current colorscheme, or a neutral one
local function base_background()
	local ok, normal = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
	if ok and normal and normal.bg then
		return normal.bg
	end
	return vim.o.background == "light" and 0xffffff or 0x1e1e1e
end

-- `color` faintly mixed into the colorscheme's background: tints a block without hurting
-- the text's readability.
---@param color string hex
---@return string
function M.tint(color)
	local normalized = normalize_hex(color)
	if not normalized then
		return "Normal"
	end
	local key = "tint" .. normalized
	if not hl_cache[key] then
		local base_r, base_g, base_b = split_rgb(base_background())
		local r, g, b = split_rgb(tonumber(normalized, 16))
		local function mix(from, to)
			return math.floor(from + (to - from) * TINT_STRENGTH + 0.5)
		end
		local mixed = string.format("#%02x%02x%02x", mix(base_r, r), mix(base_g, g), mix(base_b, b))
		pcall(vim.api.nvim_set_hl, 0, "PrsTint" .. normalized, { bg = mixed })
		hl_cache[key] = "PrsTint" .. normalized
	end
	return hl_cache[key]
end

-- Highlight groups are wiped by `:colorscheme`; recreate ours on the next use.
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("prs_ui", { clear = true }),
	callback = function()
		hl_cache = {}
	end,
})

-- Powerline rounded caps (U+E0B6 / U+E0B4).
local LEFT_CAP = "\238\130\182"
local RIGHT_CAP = "\238\130\180"

---@param text string
---@param color string hex
---@return { [1]: string, [2]: string }[]
function M.pill(text, color)
	if not normalize_hex(color) then
		return { { " " .. text .. " ", "Normal" } }
	end
	return {
		{ LEFT_CAP, M.fg(color) },
		{ " " .. text .. " ", M.bg(color) },
		{ RIGHT_CAP, M.fg(color) },
	}
end

---@param iso string? "2026-10-15T15:46:20Z"
---@param now integer? Unix time, for tests
---@return string e.g. "3d ago"
function M.ago(iso, now)
	if not iso then
		return ""
	end
	local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return iso
	end
	-- os.time reads the table as local time; correct by the local UTC offset.
	local t = { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) }
	local as_local = os.time(t)
	local utc_offset = os.difftime(as_local, os.time(os.date("!*t", as_local) --[[@as osdateparam]]))
	local ts = as_local + utc_offset
	local diff = math.max(0, (now or os.time()) - ts)
	if diff < 60 then
		return "just now"
	elseif diff < 3600 then
		return string.format("%dm ago", math.floor(diff / 60))
	elseif diff < 86400 then
		return string.format("%dh ago", math.floor(diff / 3600))
	elseif diff < 86400 * 30 then
		return string.format("%dd ago", math.floor(diff / 86400))
	elseif diff < 86400 * 365 then
		return string.format("%dmo ago", math.floor(diff / (86400 * 30)))
	end
	return string.format("%dy ago", math.floor(diff / (86400 * 365)))
end

---Highlights from the markdown parser without the markdown filetype, so the user's
---markdown plugins (render-markdown, LSPs, formatters) leave the buffer alone.
---@param buf integer
function M.highlight_markdown(buf)
	if not pcall(vim.treesitter.start, buf, "markdown") then
		vim.bo[buf].syntax = "markdown"
	end
end

---Markdown highlighting under a filetype of ours: the user's markdown LSPs, linters and
---formatters attach by filetype, so their diagnostics and rewrites stay out.
---@param buf integer
---@param filetype string
function M.markdown_filetype(buf, filetype)
	pcall(vim.treesitter.language.register, "markdown", filetype)
	vim.bo[buf].filetype = filetype
	M.highlight_markdown(buf)
end

---@return string?
function M.url_under_cursor()
	local line = vim.api.nvim_get_current_line()
	local row, cursor_col = unpack(vim.api.nvim_win_get_cursor(0))
	-- Links whose URL isn't in the text (laid-out tables) carry it on an extmark.
	local marks = vim.api.nvim_buf_get_extmarks(0, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })
	for _, m in ipairs(marks) do
		local details = m[4]
		if details.url and cursor_col >= m[3] and cursor_col < (details.end_col or m[3] + 1) then
			return details.url
		end
	end
	for start_col, url in line:gmatch("()(https?://[^%s%)%]>\"']+)") do
		local end_col = start_col + #url - 1
		if cursor_col >= start_col - 1 and cursor_col <= end_col - 1 then
			return url
		end
	end
	return nil
end

return M
