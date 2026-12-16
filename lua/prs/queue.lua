---A small async queue: tasks start in order, at most `limit` at a time, each one saying when it is done.
local M = {}

---@class PrsQueue
---@field limit integer
---@field running integer
---@field tasks (fun(done: fun()))[]
---@field epoch integer
local Queue = {}
Queue.__index = Queue

---@param limit integer tasks in flight at once
---@return PrsQueue
function M.new(limit)
	return setmetatable({ limit = limit, running = 0, tasks = {}, epoch = 0 }, Queue)
end

---@param task fun(done: fun()) must call `done` once, whenever it is over
function Queue:push(task)
	table.insert(self.tasks, task)
	self:pump()
end

function Queue:pump()
	while self.running < self.limit and self.tasks[1] do
		local task = table.remove(self.tasks, 1)
		local epoch, finished = self.epoch, false
		self.running = self.running + 1
		local function done()
			if finished then
				return
			end
			finished = true
			if epoch == self.epoch then
				self.running = self.running - 1
				self:pump()
			end
		end
		local ok, err = pcall(task, done)
		if not ok then
			done()
			vim.schedule(function()
				error(err, 0)
			end)
		end
	end
end

---Drops what has not started. What is in flight finishes, and does not count any more.
function Queue:clear()
	self.tasks = {}
	self.running = 0
	self.epoch = self.epoch + 1
end

---@return integer
function Queue:size()
	return #self.tasks + self.running
end

---Shared by the fetches one PR at a time (preview, comments, approval): never more than two at once.
M.EXTRAS_LIMIT = 2

---@type PrsQueue
M.extras = M.new(M.EXTRAS_LIMIT)

---Runs a callback style fetch through the shared queue; while rate limited, it fails at once with
---the retry time instead of adding to the load.
---@param fetch fun(callback: fun(...))
---@param callback fun(...)
---@param wanted (fun(): boolean)? asked again when the task starts: false drops it unsent
function M.extra(fetch, callback, wanted)
	local ratelimit = require("prs.ratelimit")
	if ratelimit.paused() then
		vim.schedule(function()
			callback(nil, ratelimit.skipped())
		end)
		return
	end
	M.extras:push(function(done)
		if wanted and not wanted() then
			return done()
		end
		fetch(function(...)
			done()
			callback(...)
		end)
	end)
end

return M
