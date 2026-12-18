-- Everything goes through the `gh` CLI, which owns auth and hosts: no token here.
-- With a callback, calls are async and call back on the main loop. Without one they
-- block and return (result, err): only for saves that must not be lost (`:w`, exit).

local M = {}

---@class PrsError
---@field category string
---@field message string
---@field type string? GraphQL error type, e.g. `RATE_LIMIT`
---@field skipped boolean? never sent: the queue stopped on a rate limit
---@field stdout string? what the command printed before it failed (the JSON body of an HTTP error)

-- Replaced in specs to stub every gh/git call.
M.system = vim.system

---@return string
local function error_message(stderr, stdout)
	for _, text in ipairs({ stderr or "", stdout or "" }) do
		if vim.trim(text) ~= "" then
			return vim.trim(text)
		end
	end
	return "command failed"
end

---@param result vim.SystemCompleted
---@param cmd string[]
---@return string? stdout
---@return PrsError? err
local function handle(result, cmd)
	if result.code ~= 0 then
		return nil, { category = cmd[1] .. " " .. (cmd[2] or ""), message = error_message(result.stderr, result.stdout), stdout = result.stdout }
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
				local stdout, err = handle(result, cmd)
				if cmd[1] == "gh" then
					require("prs.ratelimit").observe(err)
				end
				callback(stdout, err)
			end)
		end)
		-- vim.system throws before spawning when the executable is missing.
		if not ok then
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

---@param args string[]
function M.run(args, opts, callback)
	return M.exec(vim.list_extend({ "gh" }, args), opts, callback)
end

---@param args string[]
function M.git(args, opts, callback)
	return M.exec(vim.list_extend({ "git" }, args), opts, callback)
end

---Adapts a callback taking (ok, err) to one receiving (stdout, err).
---@param callback fun(ok: boolean, err: PrsError?)
---@return fun(stdout: string?, err: PrsError?)
function M.ok(callback)
	return function(_, err)
		callback(err == nil, err)
	end
end

---@param repo string owner/name
---@return string owner, string name
function M.split_repo(repo)
	local owner, name = repo:match("^([^/]+)/(.+)$")
	return owner, name
end

---@return any? decoded
---@return PrsError? err
local function decode(stdout)
	local ok, decoded = pcall(vim.json.decode, stdout or "", { luanil = { object = true, array = true } })
	if not ok then
		return nil, { category = "Response Error", message = "failed to decode gh output" }
	end
	return decoded, nil
end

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

---@param callback fun(lines: string[]?, err: PrsError?)
---@return fun(stdout: string?, err: PrsError?)
local function lines_of(callback)
	return function(stdout, err)
		if err then
			callback(nil, err)
			return
		end
		callback(vim.split(vim.trim(stdout), "\n", { trimempty = true }), nil)
	end
end

---`gh api --paginate <path> --jq <jq>`, one result per line.
---@param callback fun(lines: string[]?, err: PrsError?)
function M.api_lines(path, jq, callback)
	M.run({ "api", "--paginate", path, "--jq", jq }, nil, lines_of(callback))
end

---`gh api <path>` with headers, decoded.
---@param path string
---@param headers string[] `Name: value`
---@param callback fun(decoded: any?, err: PrsError?)
function M.api_json(path, headers, callback)
	local args = { "api" }
	for _, header in ipairs(headers) do
		vim.list_extend(args, { "-H", header })
	end
	table.insert(args, path)
	M.json(args, nil, callback)
end

---`gh api -X POST <path>` with headers and a JSON body on stdin (never in the arguments), decoded.
---@param path string
---@param headers string[] `Name: value`
---@param body table
---@param callback fun(decoded: any?, err: PrsError?)
function M.api_post(path, headers, body, callback)
	local args = { "api", "-X", "POST" }
	for _, header in ipairs(headers) do
		vim.list_extend(args, { "-H", header })
	end
	vim.list_extend(args, { path, "--input", "-" })
	M.json(args, { stdin = vim.json.encode(body) }, callback)
end

---Strings are sent with -f, numbers and booleans with -F, which types them.
---@param errors table[]
---@return boolean
local function all_not_found(errors)
	for _, failure in ipairs(errors) do
		if failure.type ~= "NOT_FOUND" then
			return false
		end
	end
	return true
end

---`opts.partial`: a request made of many lookups still answers when some of them are NOT_FOUND
---(a number that is no PR, a repo one cannot see): their nodes are null in the data.
---@param variables table<string, string|number|boolean>
---@param callback fun(data: table?, err: PrsError?)
---@param opts { partial: boolean? }?
function M.graphql(query, variables, callback, opts)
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
		local partial = opts and opts.partial and decoded.data and decoded.errors and all_not_found(decoded.errors)
		if decoded.errors and decoded.errors[1] and not partial then
			local failure = {
				category = "GraphQL Error",
				message = decoded.errors[1].message or "unknown error",
				type = decoded.errors[1].type,
			}
			require("prs.ratelimit").observe(failure)
			callback(nil, failure)
			return
		end
		callback(decoded.data, nil)
	end)
end

return M
