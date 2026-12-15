---Per-PR memory of what the dashboard showed last: the `updatedAt` of each PR when it was
---previewed or opened, kept in `stdpath("state")/prs/dashboard_seen.json`.
local M = {}

---Where the memory lives. A function, so a test can point it elsewhere.
---@type fun(): string
M.file = function()
	return vim.fn.stdpath("state") .. "/prs/dashboard_seen.json"
end

---@type table<string, string>?
local records
local existed = false

---@param pr { repo: string, number: integer }
---@return string
local function key(pr)
	return string.format("%s#%d", pr.repo, pr.number)
end

---@return table<string, string>
local function load()
	if records then
		return records
	end
	records = {}
	local path = M.file()
	existed = vim.uv.fs_stat(path) ~= nil
	if existed then
		local ok, decoded = pcall(function()
			return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
		end)
		if ok and type(decoded) == "table" then
			records = decoded
		end
	end
	return records
end

---Wait before a write, so marks in a row cost one write.
M.SAVE_DELAY_MS = 200

---@type uv.uv_timer_t?
local save_timer
---@type integer bumped by every write started, so an old one does not report as the last
local writes = 0
---@type integer
local written = 0
---A write is waiting for its delay, or for the main loop.
local queued = false

---Creates a directory and its parents, without blocking.
---@param dir string
---@param callback fun()
local function mkdirp(dir, callback)
	vim.uv.fs_mkdir(dir, 448, function(err)
		if err and err:match("^ENOENT") then
			local parent = dir:match("^(.*)/[^/]+$")
			if parent and parent ~= "" and parent ~= dir then
				return mkdirp(parent, function()
					vim.uv.fs_mkdir(dir, 448, callback)
				end)
			end
		end
		callback()
	end)
end

---Writes the file without blocking: the directory, then the file, by libuv callbacks.
local function write_now()
	queued = false
	local path = M.file()
	local text = vim.json.encode(records or {})
	writes = writes + 1
	local id = writes
	local function done()
		written = math.max(written, id)
	end
	mkdirp(vim.fn.fnamemodify(path, ":h"), function()
		vim.uv.fs_open(path, "w", 420, function(open_err, fd)
			if open_err or not fd then
				return done()
			end
			vim.uv.fs_write(fd, text, 0, function()
				vim.uv.fs_close(fd, done)
			end)
		end)
	end)
end

local function save()
	if not save_timer then
		save_timer = assert(vim.uv.new_timer())
	end
	queued = true
	save_timer:stop()
	save_timer:start(M.SAVE_DELAY_MS, 0, vim.schedule_wrap(write_now))
end

---@return boolean no write is waiting or running
function M.is_idle()
	return not queued and written == writes
end

---@return boolean true when no file was there at the first read: nothing was ever seen
function M.is_fresh()
	load()
	return not existed
end

---@param pr PrsInboxPr
---@return boolean updated since it was last seen, or never seen
function M.is_unseen(pr)
	local seen = load()[key(pr)]
	return seen == nil or pr.updated_at > seen
end

---@param pr PrsInboxPr
---@return boolean changed
function M.mark(pr)
	local seen = load()
	if seen[key(pr)] == pr.updated_at then
		return false
	end
	seen[key(pr)] = pr.updated_at
	existed = true
	save()
	return true
end

---Marks every PR as seen, and forgets the PRs that are not in the list any more.
---@param prs PrsInboxPr[]
---@param everything boolean? mark the PRs too (the first load, when nothing was seen yet)
function M.sync(prs, everything)
	local seen = load()
	local keep, changed = {}, false
	for _, pr in ipairs(prs) do
		keep[key(pr)] = true
		if everything and seen[key(pr)] == nil then
			seen[key(pr)], changed = pr.updated_at, true
		end
	end
	for name in pairs(seen) do
		if not keep[name] then
			seen[name], changed = nil, true
		end
	end
	if changed or not existed then
		existed = true
		save()
	end
end

function M._reset()
	if save_timer then
		save_timer:stop()
		save_timer:close()
		save_timer = nil
	end
	records, existed, writes, written, queued = nil, false, 0, 0, false
end

return M
