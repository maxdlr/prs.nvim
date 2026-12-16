local notify = require("prs.notify")

---What the plugin knows about GitHub's rate limits, primary and secondary. `gh` feeds it (`observe`),
---the dashboard reads it to pause its refreshes.
local M = {}

---Seconds to wait after the 1st, 2nd, 3rd... failure in a row; the last one repeats.
M.BACKOFF = { 60, 120, 300, 900 }

---@class PrsRateLimitState
---@field failures integer failures in a row since the last success
---@field retry_at integer Unix time before which nothing automatic is sent

---@type PrsRateLimitState?
local state

---@param err PrsError?
---@return boolean
function M.detect(err)
	if type(err) ~= "table" then
		return false
	end
	local text = ((err.type or "") .. " " .. (err.message or "")):lower()
	if text:find("rate_limit", 1, true) or text:find("rate limit", 1, true) or text:find("abuse detection", 1, true) then
		return true
	end
	return text:find("http 429", 1, true) ~= nil
end

---The wait GitHub asked for, when `gh` printed the headers: `Retry-After` (seconds) or
---`X-RateLimit-Reset` (Unix time).
---@param err PrsError
---@param now integer
---@return integer? retry_at
local function asked(err, now)
	local text = (err.message or ""):lower()
	local reset = tonumber(text:match("x%-ratelimit%-reset:?%s*(%d+)"))
	if reset and reset > now then
		return reset
	end
	local after = tonumber(text:match("retry%-after:?%s*(%d+)"))
	return after and now + after or nil
end

---Records a rate limit error: the first one notifies, the next ones (a burst, or a forced try that
---fails too) only push the retry time out.
---@param err PrsError
---@param now integer? Unix time, for tests
---@return boolean first false when it was already limited
function M.hit(err, now)
	now = now or os.time()
	local first = state == nil
	local failures = (state and state.failures or 0) + 1
	local wait = M.BACKOFF[math.min(failures, #M.BACKOFF)]
	state = { failures = failures, retry_at = asked(err, now) or now + wait }
	if first then
		notify.notify("Rate limit", M.text(), vim.log.levels.WARN)
	end
	return first
end

---Called with every `gh` result: records a rate limit, and clears the state on the first success.
---@param err PrsError?
function M.observe(err)
	if err == nil then
		state = nil
	elseif M.detect(err) then
		M.hit(err)
	end
end

---@return boolean limited since the last success, whether the wait is over or not
function M.active()
	return state ~= nil
end

---@param now integer? Unix time, for tests
---@return boolean paused automatic requests wait for `retry_at`
function M.paused(now)
	return state ~= nil and (now or os.time()) < state.retry_at
end

---@return integer? Unix time
function M.retry_at()
	return state and state.retry_at
end

---@return string `rate limited, retry at 14:05`, or "" when not limited
function M.text()
	if not state then
		return ""
	end
	if os.time() >= state.retry_at then
		return "rate limited, retrying"
	end
	return "rate limited, retry at " .. os.date("%H:%M", state.retry_at)
end

---@param message string?
---@return PrsError
function M.skipped(message)
	return { category = "Rate limit", message = message or M.text(), skipped = true }
end

function M._reset()
	state = nil
end

return M
