-- A floating markdown buffer to write a comment in. <C-CR> sends (after a
-- confirmation), `q` closes. Closing unsent keeps the text as a draft, reopened by the
-- next compose with the same key, until it's sent.

local config = require("prs.config")
local menu = require("prs.menu")
local notify = require("prs.notify")
local render = require("prs.render")
local ui = require("prs.ui")

local M = {}

M.SEND_KEY = "<C-CR>"

---@type table<string, string[]> key -> unsent text
local drafts = {}
---@type table<string, integer> key -> window of a compose already open
local open_windows = {}

---@class PrsComposeOpts
---@field key string identifies the draft
---@field title string
---@field lines string[]? initial text, when there's no draft
---@field confirm { title: string, lines: string[], label: string }
---@field send fun(body: string, done: fun(ok: boolean)) posts `body`; `done(true)` closes the compose

---@param lines string[]
---@return string
local function body_of(lines)
	return (table.concat(lines, "\n"):gsub("^%s*\n", ""):gsub("%s+$", ""))
end

---@param body string
---@return string the first line the user wrote, past any quote
local function preview(body)
	local first
	for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
		if vim.trim(line) ~= "" then
			first = first or line
			if not line:match("^%s*>") then
				return render.summary(line)
			end
		end
	end
	return render.summary(first or "")
end

---@param opts PrsComposeOpts
function M.open(opts)
	local existing = open_windows[opts.key]
	if existing and vim.api.nvim_win_is_valid(existing) then
		vim.api.nvim_set_current_win(existing)
		return
	end

	local lines = drafts[opts.key] or opts.lines or { "" }
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "markdown"

	local width = math.min(80, vim.o.columns - 8)
	local height = math.min(math.max(8, #lines + 4), math.floor(vim.o.lines * 0.5))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2) - 1,
		col = math.floor((vim.o.columns - width) / 2),
		border = "rounded",
		title = " " .. opts.title .. " ",
		footer = " " .. M.SEND_KEY .. " send · q cancel ",
		footer_pos = "right",
	})
	open_windows[opts.key] = win
	local hl = ui.fg(config.options.menu.border_color)
	vim.wo[win].winhighlight = string.format("FloatBorder:%s,FloatTitle:%s,FloatFooter:%s", hl, hl, hl)
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	local sending = false
	local function send()
		if sending or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local body = body_of(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
		if body == "" then
			notify.notify("Reply", "nothing to send", vim.log.levels.WARN)
			return
		end
		local confirm_lines = { "“" .. preview(body) .. "”" }
		vim.list_extend(confirm_lines, opts.confirm.lines)
		menu.confirm(opts.confirm.title, confirm_lines, opts.confirm.label, function()
			sending = true
			notify.notify("Reply", "sending…", vim.log.levels.INFO, { id = "prs_loading" })
			opts.send(body, function(ok)
				sending = false
				if ok then
					drafts[opts.key] = nil
					close()
				end
			end)
		end)
	end

	local function map(mode, lhs, rhs, desc)
		vim.keymap.set(mode, lhs, rhs, { buffer = buf, desc = desc, nowait = true })
	end
	map({ "n", "i" }, M.SEND_KEY, function()
		vim.cmd("stopinsert")
		send()
	end, "Send")
	map("n", "q", close, "Close, keeping the draft")

	local group = vim.api.nvim_create_augroup("prs_compose_" .. buf, { clear = true })
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = group,
		buffer = buf,
		callback = function()
			local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
			drafts[opts.key] = body_of(current) ~= "" and current or nil
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = buf,
		callback = function()
			if open_windows[opts.key] == win then
				open_windows[opts.key] = nil
			end
			pcall(vim.api.nvim_del_augroup_by_id, group)
		end,
	})

	local last = vim.api.nvim_buf_line_count(buf)
	vim.api.nvim_win_set_cursor(win, { last, #vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] })
	vim.cmd("startinsert!")
end

function M._reset()
	drafts = {}
	open_windows = {}
end

return M
