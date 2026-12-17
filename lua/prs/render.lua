-- Pure layout: never touches a buffer (see apply_extmarks and prs.regions). Shared by
-- the PR buffer and the list preview.

local config = require("prs.config")
local markup = require("prs.markup")
local pr_api = require("prs.pr")
local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

M.UNTITLED = "(untitled)"
M.NO_DESCRIPTION = "No description."

local LABEL_WIDTH = 11
local THREAD_BORDER = "│ "
-- Wider than any window: virtual lines are cut at the window's edge, not wrapped, so
-- the box's rules always reach it.
local RULE_WIDTH = 500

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

---@alias PrsMetaField 'state'|'assignees'|'reviewers'|'comments'|'labels'|'checks'|'url'

---@class PrsReviewerSpan
---@field start_col integer
---@field end_col integer exclusive
---@field reviewer PrsReviewer

---@class PrsSection
---@field kind 'title'|'meta'|'stack'|'stack_line'|'body'|'threads'|'thread'|'conversation'|'comment'
---@field row integer
---@field field PrsMetaField? the metadata row, on a 'meta'
---@field reviewers PrsReviewerSpan[]? where each reviewer is, on the reviewers row
---@field thread PrsThread? on a 'thread' header, and on the 'comment's inside it
---@field comment PrsComment?
---@field stack_line PrsStackLine? on a 'stack_line'

---@class PrsFold
---@field start_row integer
---@field end_row integer
---@field thread PrsThread?
---@field stack boolean? the lines of the stack: folded by default, `za` opens them
---@field collapsed boolean? with `stack`: folded when the user did not say

---@class PrsLayout
---@field lines string[]
---@field extmarks { line: integer, col: integer, opts: table }[]
---@field regions PrsRegionSpec[]
---@field sections PrsSection[]
---@field folds PrsFold[] one per review thread, and one for a long stack: its rows, folded when collapsed

---@return string
local function section_border()
	return config.options.style.section_border_character
end

---@return string
local function editable_hl()
	return ui.fg(config.options.style.editable_border_color)
end

---@class PrsLayoutBuilder : PrsLayout
local Builder = {}
Builder.__index = Builder

---@return PrsLayoutBuilder
local function new_builder()
	return setmetatable({ lines = {}, extmarks = {}, regions = {}, sections = {}, folds = {} }, Builder)
end

function Builder:mark(row, col, opts)
	-- "combine": text without a background of its own (spacing, a marker) takes the
	-- line's, e.g. a thread box's tint, instead of showing the window's.
	if opts.virt_text and not opts.hl_mode then
		opts.hl_mode = "combine"
	end
	table.insert(self.extmarks, { line = row, col = col, opts = opts })
end

---@param tint string? background: inline virtual text at col 0 doesn't take the line's
function Builder:border(row, hl, text, tint)
	local groups = tint and { tint, hl } or hl
	self:mark(row, 0, { virt_text = { { text or section_border(), groups } }, virt_text_pos = "inline", right_gravity = false })
end

---@param chunks PrsChunk[]
---@param border_hl string?
---@param box { border: string, tint: string? }? draws the line as part of a thread's box
---@return integer row
function Builder:add(chunks, border_hl, box)
	local text, col = {}, 0
	local row = #self.lines
	for _, chunk in ipairs(chunks) do
		table.insert(text, chunk[1])
		if (chunk[2] or chunk.url) and #chunk[1] > 0 then
			self:mark(row, col, { end_col = col + #chunk[1], hl_group = chunk[2], url = chunk.url })
		end
		col = col + #chunk[1]
	end
	table.insert(self.lines, table.concat(text))
	if border_hl then
		self:border(row, border_hl, box and box.border, box and box.tint)
	end
	if box and box.tint then
		-- Not `line_hl_group`: its background beats every other one on the line whatever
		-- the priorities (a pill's). Under the chunks' highlights (default 4096), over the
		-- treesitter ones (inline code's background).
		self:mark(row, 0, { end_row = row + 1, end_col = 0, hl_group = box.tint, hl_eol = true, priority = 4095 })
	end
	return row
end

function Builder:blank()
	table.insert(self.lines, "")
end

---@param kind string
---@param fields { thread: PrsThread?, comment: PrsComment?, field: PrsMetaField?, reviewers: PrsReviewerSpan[]? }?
function Builder:section(kind, fields)
	table.insert(self.sections, vim.tbl_extend("force", fields or {}, { kind = kind, row = #self.lines }))
end

---@return PrsLayout
function Builder:result()
	return { lines = self.lines, extmarks = self.extmarks, regions = self.regions, sections = self.sections, folds = self.folds }
end

---@param checks PrsCheck[]
---@return { [1]: string, [2]: string }[] e.g. "✓ 12  ✗ 1"
function M.checks_chunks(checks)
	local counts = {}
	for _, check in ipairs(checks) do
		counts[check.state] = (counts[check.state] or 0) + 1
	end
	local chunks = {}
	for _, state in ipairs(style.CHECK_SUMMARY) do
		if counts[state] then
			if #chunks > 0 then
				table.insert(chunks, { "  " })
			end
			table.insert(chunks, { style.CHECKS[state].icon .. " " .. counts[state], style.CHECKS[state].hl })
		end
	end
	return chunks
end

local TOP_AUTHORS = 3

---@param pr PrsPullRequest
---@return { [1]: string, [2]: string? }[] e.g. "12 comments   ○ 3 open (1 outdated)   ✓ 5 resolved   @alice 6  @bob 4  +2   last @bob 2h ago"
function M.comments_chunks(pr)
	local stats = pr_api.comment_stats(pr)
	if stats.total == 0 and stats.open + stats.resolved == 0 then
		return { { "—", "Comment" } }
	end
	local chunks = {
		{ tostring(stats.total), "Number" },
		{ stats.total == 1 and " comment" or " comments", "Comment" },
	}
	if stats.open > 0 then
		local open = style.THREADS.open
		table.insert(chunks, { string.format("   %s %d open", open.icon, stats.open), ui.fg(open.color) })
		if stats.outdated > 0 then
			table.insert(chunks, { string.format(" (%d outdated)", stats.outdated), "DiagnosticWarn" })
		end
	end
	if stats.resolved > 0 then
		local resolved = style.THREADS.resolved
		table.insert(chunks, { string.format("   %s %d resolved", resolved.icon, stats.resolved), ui.fg(resolved.color) })
	end
	for i, author in ipairs(vim.list_slice(stats.authors, 1, TOP_AUTHORS)) do
		table.insert(chunks, { i == 1 and "   " or "  " })
		table.insert(chunks, { "@" .. author.login, "Special" })
		table.insert(chunks, { " " .. author.count, "Comment" })
	end
	if #stats.authors > TOP_AUTHORS then
		table.insert(chunks, { string.format("  +%d", #stats.authors - TOP_AUTHORS), "Comment" })
	end
	if stats.last then
		table.insert(chunks, { "   last ", "Comment" })
		table.insert(chunks, { "@" .. stats.last.author, "Special" })
		table.insert(chunks, { " " .. ui.ago(stats.last.created_at), "Comment" })
	end
	return chunks
end

---The lines right above the commented line.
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

---Not the state colors: a green tint would read as a diff addition.
---@param thread PrsThread
---@return string? hl nil when `threads.background` turns it off
function M.thread_background(thread)
	local background = config.options.threads.background
	local color = type(background) == "table" and background[thread.is_resolved and "resolved" or "open"]
	if type(color) ~= "string" or color == "" then
		return nil
	end
	return ui.tint(color)
end

---@param thread PrsThread
---@param expanded table<string, boolean>? thread id -> the user's toggle
---@return boolean
function M.thread_collapsed(thread, expanded)
	local toggled = expanded and expanded[thread.id]
	if toggled ~= nil then
		return not toggled
	end
	return thread.is_resolved and config.options.threads.collapse_resolved
end

---@param body string
---@return string its first line, shortened
function M.summary(body)
	local line = vim.trim(vim.split(body, "\n", { plain = true })[1] or "")
	if vim.fn.strchars(line) > 60 then
		line = vim.fn.strcharpart(line, 0, 59) .. "…"
	end
	return line
end

---@param thread PrsThread
---@param collapsed boolean
---@return { [1]: string, [2]: string? }[]
local function thread_tags(thread, collapsed)
	local thread_style = style.thread(thread)
	local tags = { { "  " } }
	vim.list_extend(tags, ui.pill(thread_style.icon .. " " .. thread_style.text, thread_style.color))
	if thread.severity then
		table.insert(tags, { " " })
		vim.list_extend(tags, style.severity_pill(thread.severity))
	end
	if thread.is_outdated then
		table.insert(tags, { "  outdated", "DiagnosticWarn" })
	end
	local count = #thread.comments
	table.insert(tags, { string.format("  %d comment%s", count, count == 1 and "" or "s"), "Comment" })
	local first = thread.comments[1]
	if collapsed and first then
		table.insert(tags, { "  @" .. first.author .. ": " .. M.summary(first.body), "Comment" })
	end
	table.insert(tags, { collapsed and "  za expand" or "  za collapse", "NonText" })
	return tags
end

---A closed fold hides the header's extmarks: its border, marker and tags are rebuilt.
---@param thread PrsThread
---@return { [1]: string, [2]: string }[]
function M.fold_chunks(thread)
	local hl = ui.fg(style.thread(thread).color)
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

local function label(name)
	return { name .. string.rep(" ", math.max(1, LABEL_WIDTH - #name)), "Title" }
end

---@param b PrsLayoutBuilder
---@param pr PrsPullRequest
local function add_title(b, pr, opts, values)
	b:section("title")
	local baseline = require("prs.emoji").replace(pr.title):gsub("\n", " ")
	local title = (values.title or baseline):gsub("\n", " ")
	table.insert(b.lines, "# " .. title)
	if opts.editable then
		table.insert(b.regions, {
			key = "title",
			field = "title",
			kind = "inline",
			start_row = 0,
			start_col = 2,
			end_row = 0,
			end_col = 2 + #title,
			baseline = baseline,
			single_line = true,
			placeholder = M.UNTITLED,
		})
		b:border(0, editable_hl())
	end
	b:blank()
end

---@param b PrsLayoutBuilder
---@param pr PrsPullRequest
local function add_meta(b, pr, opts)
	local hl = opts.editable and editable_hl() or "Comment"

	b:section("meta", { field = "state" })
	local state_row = b:add({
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
	}, hl)
	local state_pill = ui.pill(style.pr_state(pr), style.pr_state_style(pr).color)
	table.insert(state_pill, { "  " })
	b:mark(state_row, 0, { virt_text = state_pill, virt_text_pos = "inline" })

	local assignees = { label("Assignees") }
	if #pr.assignees == 0 then
		table.insert(assignees, { "—", "Comment" })
	end
	for i, name in ipairs(pr.assignees) do
		table.insert(assignees, { (i > 1 and "  " or "") .. "@" .. name, "Special" })
	end
	b:section("meta", { field = "assignees" })
	b:add(assignees, hl)

	local reviewers = { label("Reviewers") }
	local spans, col = {}, LABEL_WIDTH
	if #pr.reviewers == 0 then
		table.insert(reviewers, { "—", "Comment" })
	end
	for i, reviewer in ipairs(pr.reviewers) do
		local review = style.review(reviewer.state)
		if i > 1 then
			table.insert(reviewers, { "  " })
			col = col + 2
		end
		local icon, name = review.icon .. " ", (reviewer.team and "" or "@") .. reviewer.login
		table.insert(reviewers, { icon, review.hl })
		table.insert(reviewers, { name, "Special" })
		table.insert(spans, { start_col = col, end_col = col + #icon + #name, reviewer = reviewer })
		col = col + #icon + #name
	end
	b:section("meta", { field = "reviewers", reviewers = spans })
	b:add(reviewers, hl)

	local comments = { label("Comments") }
	vim.list_extend(comments, M.comments_chunks(pr))
	b:section("meta", { field = "comments" })
	b:add(comments, hl)

	b:section("meta", { field = "labels" })
	local label_row = b:add({ label("Labels"), { #pr.labels == 0 and "—" or "", "Comment" } }, hl)
	if #pr.labels > 0 then
		local pills = {}
		for i, l in ipairs(pr.labels) do
			if i > 1 then
				table.insert(pills, { " " })
			end
			vim.list_extend(pills, ui.pill(l.name, style.label_color(l.color)))
		end
		b:mark(label_row, #b.lines[label_row + 1], { virt_text = pills, virt_text_pos = "inline" })
	end

	local status = { label("Checks") }
	local checks = M.checks_chunks(pr.checks)
	if #checks == 0 then
		table.insert(status, { "—", "Comment" })
	end
	vim.list_extend(status, checks)
	if pr.state == "OPEN" then
		if pr.mergeable == "CONFLICTING" then
			table.insert(status, { "   ✗ conflicts", "DiagnosticError" })
		elseif pr.mergeable == "MERGEABLE" then
			table.insert(status, { "   ✓ no conflicts", "DiagnosticOk" })
		end
		local decision = pr.review_decision and style.REVIEWS[pr.review_decision]
		if decision then
			table.insert(status, { "   " .. decision.icon .. " " .. decision.text, decision.hl })
		end
	end
	b:section("meta", { field = "checks" })
	b:add(status, hl)
	b:section("meta", { field = "url" })
	b:add({ { pr.url or "", "Comment" } }, hl)
	b:blank()
end

---The key of the stack in `session.expanded`: a thread id never looks like it.
M.STACK_KEY = "stack"

---@param model PrsStackModel
---@param expanded table<string, boolean>? the user's toggle
---@return boolean
function M.stack_collapsed(model, expanded)
	local toggled = expanded and expanded[M.STACK_KEY]
	if toggled ~= nil then
		return not toggled
	end
	return model.folded
end

---The chunks of a closed fold of the stack.
---@param model PrsStackModel
---@return { [1]: string, [2]: string? }[]
function M.stack_fold_chunks(model)
	local here
	for _, line in ipairs(model.lines) do
		if line.current then
			here = line
		end
	end
	return {
		{ "▸ ", "Comment" },
		{ string.format("%d PRs in the stack", #model.lines), "Normal" },
		{ here and here.position and string.format("  this one is %d/%d", here.position, here.total) or "", "Comment" },
		{ "  za expand", "NonText" },
	}
end

---@param b PrsLayoutBuilder
---@param line PrsStackLine
local function add_stack_line(b, line)
	local dashboard = require("prs.dashboard")
	local linked = require("prs.linked")
	local faint = line.faint and "Comment" or nil
	local hl = linked.HIGHLIGHTS[line.state]
	local chunks = {
		{ line.prefix, "PrsDashboardRule" },
		{ dashboard.icon("state", line.state) .. " ", hl },
		{ string.format("#%d", line.number), faint or "Number" },
		{ "  " .. (line.title ~= "" and line.title or M.UNTITLED), faint or (line.current and "Title" or nil) },
	}
	if line.ci then
		table.insert(chunks, { "  " .. dashboard.icon("ci", line.ci), style.CHECKS[line.ci].hl })
	end
	if line.review then
		table.insert(chunks, { " " .. dashboard.icon("review", line.review), dashboard.REVIEW_HL[line.review] })
	end
	if line.current then
		table.insert(chunks, { line.position and string.format("  ◂ this PR %d/%d", line.position, line.total) or "  ◂ this PR", "Title" })
	end
	if line.blocked then
		table.insert(chunks, { "  blocked by parent", "Comment" })
	end
	if line.warn then
		table.insert(chunks, { "  " .. dashboard.icon("warn") .. " approved before its parent", "PrsDashboardWarn" })
	end
	b:section("stack_line", { stack_line = line })
	b:add(chunks, nil)
end

---Under the header: only when the PR is in a stack (or looks it and the answer is awaited).
---@param b PrsLayoutBuilder
---@param model PrsStackModel
---@param opts { expanded: table<string, boolean>? }
local function add_stack(b, model, opts)
	local collapsed = model.status == "ready" and M.stack_collapsed(model, opts.expanded)
	b:section("stack")
	local header = {
		{ "## Stack" },
		{ model.status == "ready" and string.format("  %d PRs", #model.lines) or "", "Comment" },
	}
	if model.status == "ready" and model.folded then
		table.insert(header, { collapsed and "  za expand" or "  za collapse", "NonText" })
	end
	b:add(header)
	if model.status == "loading" then
		b:add({ { "Loading the stack…", "Comment" } })
	elseif model.status == "error" then
		b:add({ { "The stack did not load: " .. (model.message or "failed"), "DiagnosticWarn" } })
	else
		local first = #b.lines
		for _, line in ipairs(model.lines) do
			add_stack_line(b, line)
		end
		if model.folded then
			table.insert(b.folds, { start_row = first, end_row = #b.lines - 1, stack = true, collapsed = M.stack_collapsed(model, nil), model = model })
		end
	end
	b:blank()
end

---@param b PrsLayoutBuilder
---@param pr PrsPullRequest
local function add_description(b, pr, opts, values)
	b:section("body")
	local hl = opts.editable and editable_hl() or "Comment"
	b:add({ { "## Description" } }, hl)
	b:add({}, hl)
	local text = values.body or pr.body
	local body_lines = vim.split(text, "\n", { plain = true })
	if opts.editable then
		local start = #b.lines
		vim.list_extend(b.lines, body_lines)
		table.insert(b.regions, {
			key = "body",
			field = "body",
			kind = "block",
			start_row = start,
			start_col = 0,
			end_row = #b.lines - 1,
			end_col = #b.lines[#b.lines],
			baseline = pr.body,
			single_line = false,
			placeholder = M.NO_DESCRIPTION,
			-- Drawn by regions.decorate rather than here: the body gains rows as it's edited.
			border = { section_border(), editable_hl() },
		})
	elseif vim.trim(text) == "" then
		b:add({ { M.NO_DESCRIPTION, "Comment" } }, hl)
	else
		for _, line in ipairs(body_lines) do
			b:add({ { line } }, hl)
		end
	end
	b:blank()
end

---@param b PrsLayoutBuilder
---@param severity PrsSeverity
---@param pad { before: string?, after: string? }
local function add_severity_pill(b, row, col, severity, pad)
	local pill = style.severity_pill(severity)
	if pad.before then
		table.insert(pill, 1, { pad.before })
	end
	if pad.after then
		table.insert(pill, { pad.after })
	end
	b:mark(row, col, { virt_text = pill, virt_text_pos = "inline" })
end

---@param b PrsLayoutBuilder
---@param comment PrsComment
---@param border_hl string
---@param box table?
local function add_comment_body(b, comment, border_hl, box)
	local lines = vim.split(comment.body, "\n", { plain = true })
	local tables = markup.tables(lines)
	local labels = {}
	for _, s in ipairs(comment.suggestions or {}) do
		labels[s.row] = true
	end
	local fence, is_diff
	for i, line in ipairs(lines) do
		local chunks = tables[i] or { { line } }
		if labels[i] then
			chunks = ui.pill(style.SUGGESTION.text, style.SUGGESTION.color)
		end
		local marker, lang = line:match("^%s*(```+)%s*(%S*)")
		if fence then
			if marker and #marker >= #fence and lang == "" then
				fence = nil
			elseif is_diff then
				chunks = { { line, style.DIFF_LINES[line:sub(1, 1)] } }
			end
		elseif marker then
			fence, is_diff = marker, lang == "diff"
		end
		local row = b:add(chunks, border_hl, box)
		local flag = comment.flags and comment.flags[i]
		if flag then
			-- After the list bullet, where GitHub draws its badge.
			add_severity_pill(b, row, #(line:match("^%s*[-*+] ") or ""), flag, { after = " " })
		end
	end
end

-- The whole thread is always in the buffer, so `/` finds text in collapsed ones:
-- collapsing is a closed fold (see prs.view).
---@param b PrsLayoutBuilder
---@param thread PrsThread
local function add_thread(b, thread)
	local hl = ui.fg(style.thread(thread).color)
	local box = { border = THREAD_BORDER, tint = M.thread_background(thread) }
	local rule = string.rep("─", RULE_WIDTH)

	b:section("thread", { thread = thread })
	local header_row = b:add({
		{ "### " },
		-- Inline code: in plain text, markdown reads the `[id]` of `pages/[id].js` as a
		-- link and conceals its brackets.
		{ "`" .. M.thread_location(thread) .. "`", thread.is_resolved and "Comment" or nil },
	}, hl, box)
	b:mark(header_row, 4, { virt_text = { { "▾ ", hl } }, virt_text_pos = "inline" })
	b:mark(header_row, 0, { virt_text = thread_tags(thread, false), virt_text_pos = "eol" })
	b:mark(header_row, 0, { virt_lines = { { { "╭" .. rule, hl } } }, virt_lines_above = true })

	b:add({ { "```diff" } }, hl, box)
	for _, hunk_line in ipairs(M.hunk_tail(thread.diff_hunk, config.options.threads.hunk_lines)) do
		b:add({ { hunk_line, style.DIFF_LINES[hunk_line:sub(1, 1)] } }, hl, box)
	end
	b:add({ { "```" } }, hl, box)
	for _, comment in ipairs(thread.comments) do
		b:add({}, hl, box)
		b:section("comment", { thread = thread, comment = comment })
		local author = { { "@" .. comment.author, "Special" }, { " · " .. ui.ago(comment.created_at), "Comment" } }
		local author_row = b:add(author, hl, box)
		if comment.severity then
			add_severity_pill(b, author_row, #b.lines[author_row + 1], comment.severity, { before = "  " })
		end
		add_comment_body(b, comment, hl, box)
	end
	-- A real last line for the bottom rule: a comment ending in a code fence would hide
	-- it, Neovim's markdown queries concealing fence lines whole.
	local last_row = b:add({}, hl, box)
	b:mark(last_row, 0, { virt_lines = { { { "╰" .. rule, hl } } } })
	table.insert(b.folds, { start_row = header_row, end_row = last_row, thread = thread })
	b:blank()
end

---@param b PrsLayoutBuilder
---@param pr PrsPullRequest
local function add_threads(b, pr)
	local stats = pr_api.comment_stats(pr)
	b:section("threads")
	b:add({
		{ "## Review threads" },
		{ string.format("  %d open · %d resolved", stats.open, stats.resolved), "Comment" },
	})
	b:blank()
	if #pr.threads == 0 then
		b:add({ { "No review threads.", "Comment" } })
		b:blank()
	end
	for _, thread in ipairs(pr.threads) do
		add_thread(b, thread)
	end
end

---@param b PrsLayoutBuilder
---@param pr PrsPullRequest
local function add_conversation(b, pr)
	b:section("conversation")
	b:add({ { "## Conversation" }, { string.format("  %d", #pr.comments), "Comment" } })
	b:blank()
	if #pr.comments == 0 then
		b:add({ { "No comments.", "Comment" } })
		b:blank()
	end
	for _, comment in ipairs(pr.comments) do
		b:section("comment", { comment = comment })
		local header = { { "@" .. comment.author, "Special" } }
		if comment.state then
			local review = style.review(comment.state)
			table.insert(header, { "  " .. review.icon .. " " .. review.text, review.hl })
		end
		table.insert(header, { " · " .. ui.ago(comment.created_at), "Comment" })
		b:add(header, "Comment")
		if comment.body ~= "" then
			add_comment_body(b, comment, "Comment")
		end
		b:blank()
	end
end

---@param pr PrsPullRequest
---@param opts { editable: boolean?, values: table<string, string>?, preview: boolean?, stack: PrsStackModel?, expanded: table<string, boolean>? }?
---  editable: title and body as editable regions.
---  values: field -> text overriding the PR's (unsaved edits).
---  preview: no threads nor conversation (list preview, hover).
---  stack: the stack section, under the header (see prs.stack); expanded: the user's folds.
---@return PrsLayout
function M.layout(pr, opts)
	opts = opts or {}
	local values = opts.values or {}
	local b = new_builder()
	add_title(b, pr, opts, values)
	add_meta(b, pr, opts)
	if opts.stack then
		add_stack(b, opts.stack, opts)
	end
	add_description(b, pr, opts, values)
	if not opts.preview then
		add_threads(b, pr)
		add_conversation(b, pr)
	end
	return b:result()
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
