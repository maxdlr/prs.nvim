local M = {}

-- Silences toasts and records them instead.
function M.capture_notifications()
	local notified = {}
	local original = vim.notify
	vim.notify = function(message, level, opts)
		table.insert(notified, { message = message, level = level, title = opts and opts.title })
	end
	return notified, function()
		vim.notify = original
	end
end

---@param overrides table?
function M.setup(overrides)
	require("prs.config").setup(vim.tbl_deep_extend("force", {
		autosave = { enabled = true, debounce_ms = 20 },
	}, overrides or {}))
end

-- A normalized PR, as prs.pr.fetch returns it.
---@param overrides table?
---@return PrsPullRequest
function M.pr(overrides)
	return vim.tbl_extend("force", {
		repo = "owner/repo",
		id = "PR_1",
		number = 7,
		title = "Fix login",
		body = "Line 1\nLine 2",
		url = "https://github.com/owner/repo/pull/7",
		state = "OPEN",
		is_draft = false,
		author = "max",
		base = "main",
		head = "fix-login",
		head_oid = "abc123def456",
		created_at = "2026-01-01T00:00:00Z",
		updated_at = "2026-01-02T00:00:00Z",
		additions = 10,
		deletions = 2,
		changed_files = 3,
		mergeable = "MERGEABLE",
		review_decision = "REVIEW_REQUIRED",
		assignees = { "max" },
		labels = { { name = "bug", color = "d73a4a" } },
		reviewers = { { login = "alice", state = "APPROVED" }, { login = "bob", state = "REQUESTED" } },
		checks = { { name = "ci", state = "success" }, { name = "lint", state = "failure" } },
		comments = {
			{ author = "alice", body = "Looks good", created_at = "2026-01-02T00:00:00Z", state = "APPROVED" },
		},
		threads = {
			{
				id = "T1",
				path = "src/a.lua",
				line = 12,
				original_line = 12,
				is_resolved = false,
				is_outdated = false,
				diff_side = "RIGHT",
				diff_hunk = "@@ -10,3 +10,4 @@\n local a = 1\n+local b = 2",
				comments = { { author = "alice", body = "Why b?", created_at = "2026-01-02T00:00:00Z" } },
			},
			{
				id = "T2",
				path = "src/b.lua",
				line = 3,
				original_line = 3,
				is_resolved = true,
				is_outdated = false,
				diff_side = "RIGHT",
				diff_hunk = "@@ -1,2 +1,3 @@\n+x",
				comments = { { author = "bob", body = "Done", created_at = "2026-01-02T00:00:00Z" } },
			},
		},
	}, overrides or {})
end

-- Replaces module functions for the duration of a test; call the result to restore.
---@param mod table
---@param replacements table<string, function>
function M.stub(mod, replacements)
	local originals = {}
	for name, fn in pairs(replacements) do
		originals[name] = mod[name]
		mod[name] = fn
	end
	return function()
		for name, fn in pairs(originals) do
			mod[name] = fn
		end
	end
end

---@param condition fun(): boolean
function M.wait_for(condition, timeout)
	return vim.wait(timeout or 1000, condition, 5)
end

-- Real Snacks pickers, headless. Sets Snacks up once.
function M.snacks()
	if not _G.Snacks or not M._snacks_ready then
		require("snacks").setup({ picker = { enabled = true } })
		M._snacks_ready = true
	end
end

-- The open picker once it has `min_items` items (nil if none shows up).
---@param min_items integer?
---@return snacks.Picker?
function M.picker(min_items)
	local picker
	M.wait_for(function()
		picker = Snacks.picker.get()[1]
		return picker ~= nil and not picker.closed and picker:count() >= (min_items or 1)
	end, 2000)
	if picker and not picker.closed then
		return picker
	end
end

-- Closes every open picker (between tests).
function M.close_pickers()
	for _, picker in ipairs(Snacks and Snacks.picker.get() or {}) do
		picker:close()
	end
	vim.wait(20)
end

-- Moves the picker's cursor to the item whose `field(item)` equals `value`.
---@return snacks.picker.Item?
function M.pick_item(picker, field, value)
	for idx, item in ipairs(picker:items()) do
		if field(item) == value then
			picker.list:view(idx)
			return item
		end
	end
end

-- Runs a picker action (e.g. "confirm") on the current item.
function M.picker_action(picker, action)
	picker:action(action)
	vim.wait(20)
end

-- Stubs `gh.system` with a router: `respond(cmd, opts)` returns { code, stdout, stderr }
-- (code defaults to 0). Every call is recorded in the returned list.
---@param respond fun(cmd: string[], opts: table): table?
---@return table[] calls, fun() restore
function M.stub_system(respond)
	local gh = require("prs.gh")
	local calls = {}
	local restore = M.stub(gh, {
		system = function(cmd, opts, on_exit)
			table.insert(calls, { cmd = cmd, opts = opts or {} })
			local result = vim.tbl_extend("force", { code = 0, stdout = "", stderr = "" }, respond(cmd, opts or {}) or {})
			if on_exit then
				on_exit(result)
				return
			end
			return {
				wait = function()
					return result
				end,
			}
		end,
	})
	return calls, restore
end

-- The joined command lines of recorded calls, for readable assertions.
---@param calls table[]
---@return string[]
function M.commands(calls)
	return vim.tbl_map(function(call)
		return table.concat(call.cmd, " ")
	end, calls)
end

---@param lines string[]
---@param pattern string
---@return integer? row 0-based
function M.find_row(lines, pattern)
	for i, line in ipairs(lines) do
		if line:find(pattern, 1, true) then
			return i - 1
		end
	end
end

return M
