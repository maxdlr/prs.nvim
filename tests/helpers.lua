local M = {}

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
	local stack = require("prs.stack")
	stack._reset()
	-- No test asks GitHub for a stack unless it says how GitHub answers.
	stack.fetch = function(_, _, callback)
		vim.schedule(function()
			callback({}, nil)
		end)
	end
	stack.native = function(_, _, callback)
		vim.schedule(function()
			callback({}, nil)
		end)
	end
	stack.post = function(_, _, _, callback)
		vim.schedule(function()
			callback({}, nil)
		end)
	end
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
			{
				id = "PRR_1",
				type = "review",
				mine = false,
				author = "alice",
				body = "Looks good",
				raw_body = "Looks good",
				created_at = "2026-01-02T00:00:00Z",
				state = "APPROVED",
			},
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
				comments = {
					{
						id = "PRRC_1",
						type = "review_comment",
						mine = false,
						author = "alice",
						body = "Why b?",
						raw_body = "Why b?",
						created_at = "2026-01-02T00:00:00Z",
					},
				},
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
				comments = {
					{
						id = "PRRC_2",
						type = "review_comment",
						mine = false,
						author = "bob",
						body = "Done",
						raw_body = "Done",
						created_at = "2026-01-02T00:00:00Z",
					},
				},
			},
		},
	}, overrides or {})
end

-- Call the result to restore.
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

function M.snacks()
	if not _G.Snacks or not M._snacks_ready then
		require("snacks").setup({ picker = { enabled = true } })
		M._snacks_ready = true
	end
end

-- nil if none shows up.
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

function M.close_pickers()
	for _, picker in ipairs(Snacks and Snacks.picker.get() or {}) do
		picker:close()
	end
	vim.wait(20)
end

---@return snacks.picker.Item?
function M.pick_item(picker, field, value)
	for idx, item in ipairs(picker:items()) do
		if field(item) == value then
			picker.list:view(idx)
			return item
		end
	end
end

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

---The windows of a dashboard rendering, by section: `view` is a legolar view of the dashboard host.
---@param view LegolarView
---@param model PrsDashboardState
---@return table state `wins`, `bufs`, `labels`, `rects`, `host_win`, `host_buf`... and the fields of the model
function M.dashboard_state(model, view)
	local host = model.host
	---@param id string
	---@return boolean
	local function is_section(id)
		return id ~= "preview" and not vim.startswith(id, "column:")
	end
	local derived = {
		host_win = function()
			return view.win
		end,
		host_buf = function()
			return host.buf
		end,
		tab = function()
			return view.tab
		end,
		wins = function()
			local out = {}
			for id, slot in pairs(view.panes) do
				if is_section(id) and vim.api.nvim_win_is_valid(slot.win) then
					out[id] = slot.win
				end
			end
			return out
		end,
		bufs = function()
			local out = {}
			for id, slot in pairs(view.panes) do
				if is_section(id) then
					out[id] = slot.buf
				end
			end
			return out
		end,
		labels = function()
			local out = {}
			for id, slot in pairs(view.labels) do
				out[id] = { win = slot.win, buf = slot.buf }
			end
			for id, slot in pairs(view.panes) do
				local name = id:match("^column:(.+)$")
				if name then
					out["strip:" .. name] = { win = slot.win, buf = slot.buf }
				end
			end
			return out
		end,
		rects = function()
			local out = {}
			for _, rect in ipairs(view.result and view.result.rects or {}) do
				if rect.kind == "pane" and rect.state == "open" and is_section(rect.id) then
					table.insert(out, { id = rect.id, row = rect.row, col = rect.col, width = rect.width, height = rect.height })
				end
			end
			return out
		end,
		stacked = function()
			return view.result and view.result.stacked.columns == true
		end,
		accordion = function()
			return view.result and view.result.accordion
		end,
		preview_win = function()
			local slot = view.panes.preview
			return slot and vim.api.nvim_win_is_valid(slot.win) and slot.win or nil
		end,
		preview_buf = function()
			return model.preview_buf
		end,
		last_section = function()
			return view.last
		end,
		shown = function()
			return setmetatable({}, {
				__index = function(_, id)
					return require("prs.dashboard")._shown(id)
				end,
			})
		end,
	}
	return setmetatable({}, {
		__index = function(_, key)
			if derived[key] then
				return derived[key]()
			end
			return model[key]
		end,
	})
end

return M
