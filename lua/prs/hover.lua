local links = require("prs.links")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local render = require("prs.render")
local ui = require("prs.ui")

local M = {}

local FOCUS_ID = "prs_hover"
local CACHE_MS = 60000
-- The metadata and the description's first lines; the rest scrolls.
local MAX_HEIGHT = 22
local MAX_WIDTH = 100
local NS = vim.api.nvim_create_namespace("prs_hover")

---@type table<string, { pr: PrsPullRequest, at: integer }> "owner/repo#12" -> fetched PR
local cache = {}
---@type table<string, boolean>
local loading = {}

---@param url string
---@return string? repo owner/name
---@return integer? number
function M.parse_url(url)
	local repo, number = url:match("^https?://[^/]+/([^/]+/[^/]+)/pull/(%d+)")
	return repo, tonumber(number)
end

---@param lines string[]
---@param extmarks { line: integer, col: integer, opts: table }[]
---@return integer
local function display_width(lines, extmarks)
	local widths = vim.tbl_map(vim.fn.strdisplaywidth, lines)
	for _, m in ipairs(extmarks) do
		if m.opts.virt_text_pos == "inline" then
			for _, chunk in ipairs(m.opts.virt_text) do
				widths[m.line + 1] = widths[m.line + 1] + vim.fn.strdisplaywidth(chunk[1])
			end
		end
	end
	return math.max(unpack(widths))
end

---@param lines string[]
---@param extmarks table[]?
---@param focus boolean
local function open_float(lines, extmarks, focus)
	local opts = { focus_id = FOCUS_ID, focus = focus, border = "rounded" }
	if extmarks then
		-- The inline pills count too: open_floating_preview measures the text only.
		opts.width = math.min(display_width(lines, extmarks), MAX_WIDTH, vim.o.columns - 4)
		opts.max_height = MAX_HEIGHT
	end
	local buf, win = vim.lsp.util.open_floating_preview(lines, "", opts)
	-- A second `K` focuses the float already shown (same buffer): its marks are there.
	if extmarks and #vim.api.nvim_buf_get_extmarks(buf, NS, 0, -1, { limit = 1 }) == 0 then
		ui.highlight_markdown(buf)
		vim.wo[win].conceallevel = 2
		render.apply_extmarks(buf, NS, extmarks)
		if vim.api.nvim_win_text_height(win, {}).all > vim.api.nvim_win_get_height(win) then
			vim.api.nvim_win_set_config(win, { footer = " K again to scroll ", footer_pos = "right" })
		end
	end
	return buf, win
end

---The preview of a PR as lines and extmarks, without the blank lines at the end.
---@param pr PrsPullRequest
---@return string[] lines
---@return { line: integer, col: integer, opts: table }[] extmarks
function M.preview_layout(pr)
	local layout = render.layout(pr, { preview = true })
	while layout.lines[#layout.lines] == "" do
		table.remove(layout.lines)
	end
	-- A body ending in blank lines leaves its border marks on the rows trimmed above.
	local extmarks = vim.tbl_filter(function(m)
		return m.line < #layout.lines
	end, layout.extmarks)
	return layout.lines, extmarks
end

---@param pr PrsPullRequest
---@param focus boolean
function M.show_pr(pr, focus)
	local lines, extmarks = M.preview_layout(pr)
	return open_float(lines, extmarks, focus)
end

---@return string? repo
---@return integer? number
function M.pr_under_cursor()
	local url = ui.url_under_cursor()
	if url then
		return M.parse_url(url)
	end
end

---The short reference under the cursor: `#12` (in a PR buffer, of its repo) or `owner/repo#12`.
---It may name an issue: the fetch tells.
---@return string? repo
---@return integer? number
function M.ref_under_cursor()
	local session = require("prs.view").session()
	local _, col = unpack(vim.api.nvim_win_get_cursor(0))
	local repo, number = links.ref_at(vim.api.nvim_get_current_line(), col, session and session.repo)
	return repo, number
end

---Fetches the PR, unless seen in the last minute, and shows it under the cursor. A second
---call while it's shown focuses it, like `K`.
---@param repo string
---@param number integer
function M.show(repo, number)
	local key = string.format("%s#%d", repo, number)
	local cached = cache[key]
	if cached and vim.uv.now() - cached.at < CACHE_MS then
		M.show_pr(cached.pr, true)
		return
	end
	if loading[key] then
		return
	end
	loading[key] = true
	local origin = { buf = vim.api.nvim_get_current_buf(), cursor = vim.api.nvim_win_get_cursor(0) }
	open_float({ "Loading " .. key .. "…" }, nil, false)
	pr_api.fetch(repo, number, function(pr, err)
		loading[key] = nil
		local still_there = vim.api.nvim_get_current_buf() == origin.buf
			and vim.deep_equal(vim.api.nvim_win_get_cursor(0), origin.cursor)
		if err then
			if still_there then
				open_float({ key .. ": " .. err.message }, nil, false)
			else
				notify.error(err)
			end
			return
		end
		cache[key] = { pr = pr, at = vim.uv.now() }
		if still_there then
			M.show_pr(pr, false)
		end
	end)
end

---For `K` mappings, other plugins' included: safe in an `expr` mapping.
---@return boolean false when the cursor isn't on a PR link
function M.at_cursor()
	if require("prs.airtable").hover_at_cursor() then
		return true
	end
	local repo, number = M.pr_under_cursor()
	if not repo then
		return false
	end
	vim.schedule(function()
		M.show(repo, number)
	end)
	return true
end

function M._reset()
	cache, loading = {}, {}
end

return M
