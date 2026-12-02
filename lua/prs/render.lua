-- Pure layout: PR -> buffer lines + decoration extmarks + editable region specs +
-- section anchors. Shared by the list preview (read-only) and the PR buffer. Never
-- touches a buffer itself; see `apply_extmarks` and `prs.regions` for that.

local config = require("prs.config")
local ui = require("prs.ui")

local M = {}

M.UNTITLED = "(untitled)"
M.NO_DESCRIPTION = "No description."

local STATE_COLORS = {
	DRAFT = "#8B949E",
	OPEN = "#3FB950",
	MERGED = "#A371F7",
	CLOSED = "#F85149",
}

local REVIEW_STATES = {
	APPROVED = { "✓", "DiagnosticOk", "approved" },
	CHANGES_REQUESTED = { "✗", "DiagnosticError", "requested changes" },
	COMMENTED = { "◆", "DiagnosticInfo", "commented" },
	DISMISSED = { "–", "Comment", "dismissed" },
	PENDING = { "…", "Comment", "pending" },
	REQUESTED = { "○", "DiagnosticWarn", "requested" },
}

local CHECK_STATES = {
	{ "success", "✓", "DiagnosticOk" },
	{ "failure", "✗", "DiagnosticError" },
	{ "pending", "●", "DiagnosticWarn" },
	{ "skipped", "⊘", "Comment" },
}

local LABEL_WIDTH = 11

---@class PrsRegionSpec
---@field key string
---@field field 'title'|'body'
---@field kind 'inline'|'block'
---@field start_row integer
---@field start_col integer
---@field end_row integer
---@field end_col integer
---@field baseline string
---@field single_line boolean
---@field placeholder string
---@field hl string?
---@field border { [1]: string, [2]: string }?

---@class PrsSection
---@field kind 'title'|'meta'|'body'|'threads'|'thread'|'conversation'
---@field row integer
---@field thread PrsThread?

---@class PrsFold
---@field start_row integer
---@field end_row integer
---@field thread PrsThread

---@class PrsLayout
---@field lines string[]
---@field extmarks { line: integer, col: integer, opts: table }[]
---@field regions PrsRegionSpec[]
---@field sections PrsSection[]
---@field folds PrsFold[] One per review thread: the rows to fold when it's collapsed

---@return string
function M.border()
	return config.options.style.section_border_character
end

---@return string
function M.editable_border_hl()
	return ui.fg(config.options.style.editable_border_color)
end

---@param pr PrsPullRequest
---@return string
function M.state_name(pr)
	if pr.state == "OPEN" and pr.is_draft then
		return "DRAFT"
	end
	return pr.state
end

---@param pr PrsPullRequest
---@return string hex
function M.state_color(pr)
	return STATE_COLORS[M.state_name(pr)] or STATE_COLORS.OPEN
end

---@param state string
function M.review_state(state)
	return REVIEW_STATES[state] or REVIEW_STATES.COMMENTED
end

---@param checks PrsCheck[]
---@return { [1]: string, [2]: string }[] chunks e.g. "✓ 12  ✗ 1"
function M.checks_chunks(checks)
	local counts = {}
	for _, check in ipairs(checks) do
		counts[check.state] = (counts[check.state] or 0) + 1
	end
	local chunks = {}
	for _, spec in ipairs(CHECK_STATES) do
		local count = counts[spec[1]]
		if count then
			if #chunks > 0 then
				table.insert(chunks, { "  " })
			end
			table.insert(chunks, { spec[2] .. " " .. count, spec[3] })
		end
	end
	return chunks
end

-- Last `n` lines of a hunk: the lines right above the commented line.
---@param hunk string
---@param n integer
---@return string[]
function M.hunk_tail(hunk, n)
	local lines = vim.split(hunk, "\n", { plain = true })
	if lines[#lines] == "" then
		table.remove(lines)
	end
	if #lines > 0 and lines[1]:match("^@@") then
		table.remove(lines, 1)
	end
	if #lines <= n then
		return lines
	end
	return vim.list_slice(lines, #lines - n + 1, #lines)
end

---@param thread PrsThread
---@return string
function M.thread_location(thread)
	local line = thread.line or thread.original_line
	if not line then
		return thread.path
	end
	if thread.start_line and thread.start_line ~= line then
		return string.format("%s:%d-%d", thread.path, thread.start_line, line)
	end
	return string.format("%s:%d", thread.path, line)
end

local THREAD_STYLES = {
	open = { icon = "○", text = "Open", color = "#D29922" },
	resolved = { icon = "✓", text = "Resolved", color = "#3FB950" },
}

-- Copilot's flag on its review comments, colored like GitHub's.
local SEVERITY_STYLES = {
	high = { text = "High", color = "#F85149" },
	medium = { text = "Medium", color = "#DB6D28" },
	low = { text = "Low", color = "#58A6FF" },
}

M.COPILOT_ICON = "\239\146\184" -- nf-oct-copilot (U+F4B8)

---@param severity string? 'low' | 'medium' | 'high'
---@return string? text e.g. " Medium", nil without a known severity
function M.severity_text(severity)
	local style = severity and SEVERITY_STYLES[severity]
	return style and (M.COPILOT_ICON .. " " .. style.text) or nil
end

---@param severity string?
---@return { [1]: string, [2]: string }[] chunks, empty without a known severity
function M.severity_pill(severity)
	local text = M.severity_text(severity)
	if not text then
		return {}
	end
	return ui.pill(text, SEVERITY_STYLES[severity].color)
end

---@param thread PrsThread
---@return { icon: string, text: string, color: string }
function M.thread_style(thread)
	return thread.is_resolved and THREAD_STYLES.resolved or THREAD_STYLES.open
end

-- Background tint of a thread's box (`threads.background`), nil when turned off.
-- Kept apart from the state colors: green would read as a diff addition.
---@param thread PrsThread
---@return string? hl
function M.thread_background(thread)
	local background = config.options.threads.background
	local color = type(background) == "table" and background[thread.is_resolved and "resolved" or "open"]
	if type(color) ~= "string" or color == "" then
		return nil
	end
	return ui.tint(color)
end

-- Collapsed unless toggled: resolved threads start collapsed (threads.collapse_resolved),
-- open ones expanded. `expanded[id]` is the user's toggle, true or false.
---@param thread PrsThread
---@param expanded table<string, boolean>?
---@return boolean
function M.thread_collapsed(thread, expanded)
	local toggled = expanded and expanded[thread.id]
	if toggled ~= nil then
		return not toggled
	end
	return thread.is_resolved and config.options.threads.collapse_resolved
end

-- First line of a comment, shortened, for a collapsed thread's header.
---@param body string
---@return string
function M.summary(body)
	local line = vim.trim(vim.split(body, "\n", { plain = true })[1] or "")
	if vim.fn.strchars(line) > 60 then
		line = vim.fn.strcharpart(line, 0, 59) .. "…"
	end
	return line
end

local THREAD_BORDER = "│ "
local BOX_WIDTH = 72

---@param thread PrsThread
---@param collapsed boolean
---@return { [1]: string, [2]: string? }[]
local function thread_tags(thread, collapsed)
	local style = M.thread_style(thread)
	local tags = { { "  " } }
	vim.list_extend(tags, ui.pill(style.icon .. " " .. style.text, style.color))
	if thread.severity then
		table.insert(tags, { " " })
		vim.list_extend(tags, M.severity_pill(thread.severity))
	end
	if thread.is_outdated then
		table.insert(tags, { "  outdated", "DiagnosticWarn" })
	end
	local count = #thread.comments
	table.insert(tags, { string.format("  %d comment%s", count, count == 1 and "" or "s"), "Comment" })
	if collapsed then
		local first = thread.comments[1]
		if first then
			table.insert(tags, { "  @" .. first.author .. ": " .. M.summary(first.body), "Comment" })
		end
	end
	table.insert(tags, { collapsed and "  za expand" or "  za collapse", "NonText" })
	return tags
end

-- What a closed fold shows in place of a thread (the fold line hides the header's
-- extmarks, so the border, marker and tags are rebuilt here).
---@param thread PrsThread
---@return { [1]: string, [2]: string }[]
function M.fold_chunks(thread)
	local hl = ui.fg(M.thread_style(thread).color)
	local chunks = {
		{ THREAD_BORDER, hl },
		{ "### ", "Normal" },
		{ "▸ ", hl },
		{ M.thread_location(thread), thread.is_resolved and "Comment" or "Normal" },
	}
	for _, chunk in ipairs(thread_tags(thread, true)) do
		table.insert(chunks, { chunk[1], chunk[2] or "Normal" })
	end
	return chunks
end

---@param pr PrsPullRequest
---@param opts { editable: boolean?, values: table<string, string>?, preview: boolean? }?
---  editable: produce editable regions for the title and body.
---  values: field -> buffer text overriding the PR's (unsaved edits).
---  preview: skip the threads and conversation (list preview).
---@return PrsLayout
function M.layout(pr, opts)
	opts = opts or {}
	local values = opts.values or {}
	local lines, extmarks, regions, sections, folds = {}, {}, {}, {}, {}
	local border = M.border()
	local editable_hl = M.editable_border_hl()

	local function mark(row, col, mark_opts)
		table.insert(extmarks, { line = row, col = col, opts = mark_opts })
	end

	local function border_mark(row, hl, text)
		mark(row, 0, { virt_text = { { text or border, hl } }, virt_text_pos = "inline", right_gravity = false })
	end

	-- Appends a line built from { text, hl? } chunks; returns its row.
	-- `box`: { border: string, tint: string } to draw the line as part of a thread's box.
	local function add(chunks, border_hl, box)
		local text, col = {}, 0
		local row = #lines
		for _, chunk in ipairs(chunks) do
			table.insert(text, chunk[1])
			if chunk[2] and #chunk[1] > 0 then
				mark(row, col, { end_col = col + #chunk[1], hl_group = chunk[2] })
			end
			col = col + #chunk[1]
		end
		table.insert(lines, table.concat(text))
		if border_hl then
			border_mark(row, border_hl, box and box.border)
		end
		if box and box.tint then
			mark(row, 0, { line_hl_group = box.tint })
		end
		return row
	end

	local function blank()
		table.insert(lines, "")
	end

	local function label(name)
		return { name .. string.rep(" ", math.max(1, LABEL_WIDTH - #name)), "Title" }
	end

	-- Title ------------------------------------------------------------------------
	table.insert(sections, { kind = "title", row = 0 })
	local title_baseline = pr.title:gsub("\n", " ")
	local title = (values.title or title_baseline):gsub("\n", " ")
	lines[1] = "# " .. title
	if opts.editable then
		table.insert(regions, {
			key = "title",
			field = "title",
			kind = "inline",
			start_row = 0,
			start_col = 2,
			end_row = 0,
			end_col = 2 + #title,
			baseline = title_baseline,
			single_line = true,
			placeholder = M.UNTITLED,
		})
		border_mark(0, editable_hl)
	end
	blank()

	-- Header -----------------------------------------------------------------------
	table.insert(sections, { kind = "meta", row = #lines })
	local meta_hl = opts.editable and editable_hl or "Comment"
	local state_row = add({
		{ string.format("#%d", pr.number), "Number" },
		{ "  " },
		{ pr.base or "?", "Identifier" },
		{ " ← ", "Comment" },
		{ pr.head or "?", "Identifier" },
		{ "  @" .. pr.author, "Special" },
		{ "  " },
		{ "+" .. pr.additions, "DiagnosticOk" },
		{ " " },
		{ "−" .. pr.deletions, "DiagnosticError" },
		{ string.format("  %d file%s", pr.changed_files, pr.changed_files == 1 and "" or "s"), "Comment" },
	}, meta_hl)
	local state_chunks = ui.pill(M.state_name(pr), M.state_color(pr))
	table.insert(state_chunks, { "  " })
	mark(state_row, 0, { virt_text = state_chunks, virt_text_pos = "inline" })

	-- Assignees
	local assignee_chunks = { label("Assignees") }
	if #pr.assignees == 0 then
		table.insert(assignee_chunks, { "—", "Comment" })
	end
	for i, name in ipairs(pr.assignees) do
		table.insert(assignee_chunks, { (i > 1 and "  " or "") .. "@" .. name, "Special" })
	end
	add(assignee_chunks, meta_hl)

	-- Reviewers
	local reviewer_chunks = { label("Reviewers") }
	if #pr.reviewers == 0 then
		table.insert(reviewer_chunks, { "—", "Comment" })
	end
	for i, reviewer in ipairs(pr.reviewers) do
		local state = M.review_state(reviewer.state)
		if i > 1 then
			table.insert(reviewer_chunks, { "  " })
		end
		table.insert(reviewer_chunks, { state[1] .. " ", state[2] })
		table.insert(reviewer_chunks, { (reviewer.team and "" or "@") .. reviewer.login, "Special" })
	end
	add(reviewer_chunks, meta_hl)

	-- Labels: pills are virtual text after the label column.
	local label_row = add({ label("Labels"), { #pr.labels == 0 and "—" or "", "Comment" } }, meta_hl)
	if #pr.labels > 0 then
		local pills = {}
		for i, l in ipairs(pr.labels) do
			if i > 1 then
				table.insert(pills, { " " })
			end
			vim.list_extend(pills, ui.pill(l.name, "#" .. (l.color or "8B949E")))
		end
		mark(label_row, #lines[label_row + 1], { virt_text = pills, virt_text_pos = "inline" })
	end

	-- Checks + merge state
	local status_chunks = { label("Checks") }
	local check_chunks = M.checks_chunks(pr.checks)
	if #check_chunks == 0 then
		table.insert(status_chunks, { "—", "Comment" })
	end
	vim.list_extend(status_chunks, check_chunks)
	if pr.state == "OPEN" then
		if pr.mergeable == "CONFLICTING" then
			table.insert(status_chunks, { "   ✗ conflicts", "DiagnosticError" })
		elseif pr.mergeable == "MERGEABLE" then
			table.insert(status_chunks, { "   ✓ no conflicts", "DiagnosticOk" })
		end
		local decision = pr.review_decision and REVIEW_STATES[pr.review_decision]
		if pr.review_decision == "REVIEW_REQUIRED" then
			table.insert(status_chunks, { "   ○ review required", "DiagnosticWarn" })
		elseif decision then
			table.insert(status_chunks, { "   " .. decision[1] .. " " .. decision[3], decision[2] })
		end
	end
	add(status_chunks, meta_hl)
	add({ { pr.url or "", "Comment" } }, meta_hl)
	blank()

	-- Description --------------------------------------------------------------------
	table.insert(sections, { kind = "body", row = #lines })
	local body_hl = opts.editable and editable_hl or "Comment"
	add({ { "## Description" } }, body_hl)
	add({}, body_hl)
	local body_text = values.body or pr.body
	local body_lines = vim.split(body_text, "\n", { plain = true })
	local body_start = #lines
	if opts.editable then
		vim.list_extend(lines, body_lines)
		table.insert(regions, {
			key = "body",
			field = "body",
			kind = "block",
			start_row = body_start,
			start_col = 0,
			end_row = #lines - 1,
			end_col = #lines[#lines],
			baseline = pr.body,
			single_line = false,
			placeholder = M.NO_DESCRIPTION,
			-- Drawn per row by regions.decorate, since the body can gain lines.
			border = { border, editable_hl },
		})
	elseif vim.trim(body_text) == "" then
		add({ { M.NO_DESCRIPTION, "Comment" } }, body_hl)
	else
		for _, line in ipairs(body_lines) do
			add({ { line } }, body_hl)
		end
	end
	blank()

	if opts.preview then
		return { lines = lines, extmarks = extmarks, regions = regions, sections = sections, folds = folds }
	end

	-- Review threads -----------------------------------------------------------------
	local open, resolved = 0, 0
	for _, thread in ipairs(pr.threads) do
		if thread.is_resolved then
			resolved = resolved + 1
		else
			open = open + 1
		end
	end

	table.insert(sections, { kind = "threads", row = #lines })
	add({
		{ "## Review threads" },
		{ string.format("  %d open · %d resolved", open, resolved), "Comment" },
	})
	blank()
	if #pr.threads == 0 then
		add({ { "No review threads.", "Comment" } })
		blank()
	end

	for _, thread in ipairs(pr.threads) do
		local style = M.thread_style(thread)
		local thread_hl = ui.fg(style.color)
		local box = { border = THREAD_BORDER, tint = M.thread_background(thread) }
		local rule = string.rep("─", BOX_WIDTH)

		-- The whole thread is always in the buffer, so `/` finds text in collapsed ones;
		-- collapsing is a closed fold (see prs.view). A resolved thread's location is
		-- dimmed, so the open ones stand out when scanning the section.
		local header_row = add({
			{ "### " },
			-- As inline code: markdown would read `[id]` in a path as a link and conceal
			-- its brackets.
			{ "`" .. M.thread_location(thread) .. "`", thread.is_resolved and "Comment" or nil },
		}, thread_hl, box)
		table.insert(sections, { kind = "thread", row = header_row, thread = thread })
		mark(header_row, 4, { virt_text = { { "▾ ", thread_hl } }, virt_text_pos = "inline" })
		mark(header_row, 0, { virt_text = thread_tags(thread, false), virt_text_pos = "eol" })
		mark(header_row, 0, { virt_lines = { { { "╭" .. rule, thread_hl } } }, virt_lines_above = true })

		add({ { "```diff" } }, thread_hl, box)
		for _, hunk_line in ipairs(M.hunk_tail(thread.diff_hunk, config.options.threads.hunk_lines)) do
			add({ { hunk_line } }, thread_hl, box)
		end
		add({ { "```" } }, thread_hl, box)
		for _, comment in ipairs(thread.comments) do
			add({}, thread_hl, box)
			local author_row = add(
				{ { "@" .. comment.author, "Special" }, { " · " .. ui.ago(comment.created_at), "Comment" } },
				thread_hl,
				box
			)
			if comment.severity then
				local pill = M.severity_pill(comment.severity)
				table.insert(pill, 1, { "  " })
				mark(author_row, #lines[author_row + 1], { virt_text = pill, virt_text_pos = "inline" })
			end
			for _, body_line in ipairs(vim.split(comment.body, "\n", { plain = true })) do
				add({ { body_line } }, thread_hl, box)
			end
		end
		local last_row = #lines - 1
		mark(last_row, 0, { virt_lines = { { { "╰" .. rule, thread_hl } } } })
		table.insert(folds, { start_row = header_row, end_row = last_row, thread = thread })
		blank()
	end

	-- Conversation -------------------------------------------------------------------
	table.insert(sections, { kind = "conversation", row = #lines })
	add({ { "## Conversation" }, { string.format("  %d", #pr.comments), "Comment" } })
	blank()
	if #pr.comments == 0 then
		add({ { "No comments.", "Comment" } })
		blank()
	end
	for _, comment in ipairs(pr.comments) do
		local header = { { "@" .. comment.author, "Special" } }
		if comment.state then
			local state = M.review_state(comment.state)
			table.insert(header, { "  " .. state[1] .. " " .. state[3], state[2] })
		end
		table.insert(header, { " · " .. ui.ago(comment.created_at), "Comment" })
		add(header, "Comment")
		if comment.body ~= "" then
			for i, body_line in ipairs(vim.split(comment.body, "\n", { plain = true })) do
				local row = add({ { body_line } }, "Comment")
				local flag = comment.flags and comment.flags[i]
				if flag then
					-- After the list bullet, where GitHub shows its badge.
					local pill = M.severity_pill(flag)
					table.insert(pill, { " " })
					mark(row, #(body_line:match("^%s*[-*+] ") or ""), { virt_text = pill, virt_text_pos = "inline" })
				end
			end
		end
		blank()
	end

	return { lines = lines, extmarks = extmarks, regions = regions, sections = sections, folds = folds }
end

---@param buf integer
---@param ns integer
---@param extmarks { line: integer, col: integer, opts: table }[]
function M.apply_extmarks(buf, ns, extmarks)
	for _, m in ipairs(extmarks) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, m.line, m.col, m.opts)
	end
end

return M
