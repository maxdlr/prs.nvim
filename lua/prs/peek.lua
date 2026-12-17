local M = {}

---@class PrsPeek
---@field win snacks.win
---@field origin HonchoFocus where the focus was before the float opened

---The PR buffers are not shown in a float anywhere else: one peek at a time.
---@type PrsPeek?
local current

---Zindex of the float: over the dashboard (20), under the floats the PR buffer opens (K, menus).
local ZINDEX = 40
local SIZE = 0.85

---@param win integer?
---@return boolean true when `win` is the window of the peek
function M.is(win)
	return current ~= nil and win ~= nil and current.win.win == win and vim.api.nvim_win_is_valid(win)
end

---Closes the float and gives back the window, the cursor and the mode it took over.
function M.close()
	local peek = current
	if not peek then
		return
	end
	current = nil
	peek.win:close()
	require("honcho").focus.restore(peek.origin)
end

---For the actions of a PR buffer that open a split or another PR: they act on the main window, not on
---the float. Closes the peek when `win` is it.
---@param win integer
---@return integer win `win`, or the main window of the dashboard once the peek is closed
function M.release(win)
	if not M.is(win) then
		return win
	end
	M.close()
	return require("legolar").main()
end

---Opens the PR buffer in a big centered float, over a dimmed backdrop. Async: the buffer is shown when
---the fetch is back.
---@param repo string owner/name
---@param number integer
---@param title string?
function M.open(repo, number, title)
	M.close()
	local origin = require("honcho").focus.capture()
	local float = Snacks.win({
		position = "float",
		enter = true,
		width = SIZE,
		height = SIZE,
		backdrop = 60,
		border = "rounded",
		zindex = ZINDEX,
		fixbuf = false,
		wo = { winfixbuf = false },
		title = string.format(" %s#%d  %s ", repo, number, title or ""),
		title_pos = "center",
		keys = {
			q = M.close,
			["<Esc>"] = M.close,
		},
		on_close = function(self)
			if current and current.win == self then
				current = nil
			end
		end,
	})
	current = { win = float, origin = origin }
	require("prs.view").open(repo, number, { win = float.win, peek = true })
end

return M
