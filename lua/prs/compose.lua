-- A floating markdown buffer to write a comment in. <C-CR> closes it and sends in the
-- background, `q` closes. The text stays a draft, reopened by the next compose with the
-- same key, until GitHub has it: a failed send loses nothing.

local config = require("prs.config")
local notify = require("prs.notify")
local ui = require("prs.ui")

local M = {}

M.SEND_KEY = "<C-CR>"
M.FILETYPE = "prs_compose"

---@type table<string, string[]> key -> unsent text
local drafts = {}
---@type table<string, integer> key -> window of a compose already open
local open_windows = {}
---@type table<string, true> keys whose send GitHub hasn't answered yet
local sending = {}

---@class PrsComposeOpts
---@field key string identifies the draft
---@field title string
---@field lines string[]? initial text, when there's no draft
---@field verb string? what <C-CR> does, in the footer: "send" by default
---@field send fun(body: string, done: fun(ok: boolean)) posts `body`; `done(true)` drops the draft

---@param lines string[]
---@return string
local function body_of(lines)
	return (table.concat(lines, "\n"):gsub("^%s*\n", ""):gsub("%s+$", ""))
end

---No engine offers a per-buffer switch that beats the user's own config: these are the
---ones each honors (blink.cmp's only with its default `enabled`).
---@param buf integer the current buffer: nvim-cmp's setting applies to that one
local function disable_completion(buf)
	vim.b[buf].completion = false
	vim.b[buf].minicompletion_disable = true
	local cmp = package.loaded.cmp
	if cmp and cmp.setup and cmp.setup.buffer then
		pcall(cmp.setup.buffer, { enabled = false })
	end
end

---@param opts PrsComposeOpts
function M.open(opts)
	local existing = open_windows[opts.key]
	if existing and vim.api.nvim_win_is_valid(existing) then
		vim.api.nvim_set_current_win(existing)
		return
	end
	if sending[opts.key] then
		notify.notify("Comment", "still sending the last one, try again in a moment", vim.log.levels.INFO)
		return
	end

	local lines = drafts[opts.key] or opts.lines or { "" }
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].bufhidden = "wipe"
	ui.markdown_filetype(buf, M.FILETYPE)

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
		footer = string.format(" %s %s · q cancel ", M.SEND_KEY, opts.verb or "send"),
		footer_pos = "right",
	})
	open_windows[opts.key] = win
	disable_completion(buf)
	local hl = ui.fg(config.options.menu.border_color)
	vim.wo[win].winhighlight = string.format("FloatBorder:%s,FloatTitle:%s,FloatFooter:%s", hl, hl, hl)
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end

	local function send()
		if sending[opts.key] or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local body = body_of(current)
		if body == "" then
			notify.notify("Comment", "nothing to send", vim.log.levels.WARN)
			return
		end
		drafts[opts.key] = current
		sending[opts.key] = true
		close()
		notify.notify("Comment", "sending to GitHub…", vim.log.levels.INFO, { id = "prs_loading" })
		opts.send(body, function(ok)
			sending[opts.key] = nil
			if ok then
				drafts[opts.key] = nil
			else
				notify.notify("Comment", "not sent, your text is kept: open it again to retry", vim.log.levels.WARN)
			end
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
	sending = {}
end

return M
