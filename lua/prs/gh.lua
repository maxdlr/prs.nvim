-- Every call to GitHub goes through the `gh` CLI: it owns auth, hosts and the current
-- repo, so this plugin never handles a token.
--
-- With a callback, calls are async and the callback runs on the main loop. Without
-- one they block and return (result, err): only used where data must not be lost,
-- e.g. saving pending edits on :w or when Neovim exits.

local M = {}

---@class PrsError
---@field category string
---@field message string

-- Test hook: replaced in specs to stub every gh/git call.
M.system = vim.system

---@param stderr string?
---@param stdout string?
---@return string
local function error_message(stderr, stdout)
	local message = vim.trim(stderr or "")
	if message == "" then
		message = vim.trim(stdout or "")
	end
	if message == "" then
		message = "command failed"
	end
	return message
end

---@param result vim.SystemCompleted
---@param cmd string[]
---@return string? stdout
---@return PrsError? err
local function handle(result, cmd)
	if result.code ~= 0 then
		return nil, { category = cmd[1] .. " " .. (cmd[2] or ""), message = error_message(result.stderr, result.stdout) }
	end
	return result.stdout or "", nil
end

---@param cmd string[]
---@param opts { cwd: string?, stdin: string? }?
---@param callback fun(stdout: string?, err: PrsError?)?
---@return string? stdout
---@return PrsError? err
function M.exec(cmd, opts, callback)
	opts = opts or {}
	local system_opts = { text = true, cwd = opts.cwd, stdin = opts.stdin }

	if callback then
		local ok, err = pcall(M.system, cmd, system_opts, function(result)
			vim.schedule(function()
				callback(handle(result, cmd))
			end)
		end)
		if not ok then
			-- e.g. `gh` not installed: vim.system throws before spawning.
			vim.schedule(function()
				callback(nil, { category = "Command Error", message = tostring(err) })
			end)
		end
		return
	end

	local ok, process = pcall(M.system, cmd, system_opts)
	if not ok then
		return nil, { category = "Command Error", message = tostring(process) }
	end
	return handle(process:wait(), cmd)
end

---@param args string[] arguments after `gh`
function M.run(args, opts, callback)
	return M.exec(vim.list_extend({ "gh" }, args), opts, callback)
end

---@param args string[] arguments after `git`
function M.git(args, opts, callback)
	return M.exec(vim.list_extend({ "git" }, args), opts, callback)
end

---@param stdout string?
---@return any? decoded
---@return PrsError? err
local function decode(stdout)
	local ok, decoded = pcall(vim.json.decode, stdout or "", { luanil = { object = true, array = true } })
	if not ok then
		return nil, { category = "Response Error", message = "failed to decode gh output" }
	end
	return decoded, nil
end

-- `gh <args>` whose stdout is JSON.
---@param callback fun(decoded: any?, err: PrsError?)
function M.json(args, opts, callback)
	M.run(args, opts, function(stdout, err)
		if err then
			callback(nil, err)
			return
		end
		callback(decode(stdout))
	end)
end

-- `variables`: strings are sent with -f, numbers and booleans with -F (typed).
---@param query string
---@param variables table<string, string|number|boolean>
---@param callback fun(data: table?, err: PrsError?)
function M.graphql(query, variables, callback)
	local args = { "api", "graphql", "-f", "query=" .. query }
	for name, value in pairs(variables) do
		local flag = type(value) == "string" and "-f" or "-F"
		vim.list_extend(args, { flag, string.format("%s=%s", name, tostring(value)) })
	end
	M.json(args, nil, function(decoded, err)
		if err then
			callback(nil, err)
			return
		end
		if type(decoded) ~= "table" then
			callback(nil, { category = "Response Error", message = "unexpected GraphQL response" })
			return
		end
		if decoded.errors and decoded.errors[1] then
			callback(nil, { category = "GraphQL Error", message = decoded.errors[1].message or "unknown error" })
			return
		end
		callback(decoded.data, nil)
	end)
end

return M
