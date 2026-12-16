local ui = require("prs.ui")

local M = {}

---GitHub's state colors.
M.COLORS = {
	green = "#3FB950",
	red = "#F85149",
	purple = "#A371F7",
	gray = "#8B949E",
	yellow = "#D29922",
	orange = "#DB6D28",
	blue = "#58A6FF",
}

---Menu rows, by what the action does.
M.MENU = {
	navigate = "#86B7FF",
	edit = "#FFB443",
	browser = "#6BFFFF",
	copy = "#D7FF36",
	create = "#7AE35F",
	muted = M.COLORS.gray,
	danger = M.COLORS.red,
}

---Menu and state icons, as byte escapes: literal Nerd Font glyphs get lost in editing.
M.ICONS = {
	reply = "\239\132\146", -- nf-fa-reply, U+F112
	edit = "\243\176\143\171", -- nf-md-pencil, U+F03EB
	rerequest = "\239\145\170", -- nf-oct-sync, U+F46A
	approve = "\243\176\158\145", -- nf-md-check_decagram, U+F0791
	copy = "\239\131\133", -- nf-fa-copy, U+F0C5
	link = "\239\131\129", -- nf-fa-link, U+F0C1
	file = "\239\135\137", -- nf-fa-file_code_o, U+F1C9
	resolve = "\239\129\152", -- nf-fa-check_circle, U+F058
	unresolve = "\239\131\162", -- nf-fa-undo, U+F0E2
	expand = "\239\131\190", -- nf-fa-plus_square, U+F0FE
	collapse = "\239\133\134", -- nf-fa-minus_square, U+F146
	diff = "\239\145\128", -- nf-oct-diff, U+F440
	checks = "\239\145\158", -- nf-oct-checklist, U+F45E
	branch = "\239\144\152", -- nf-oct-git_branch, U+F418
	pr = "\239\144\135", -- nf-oct-git_pull_request, U+F407
	draft = "\239\147\157", -- nf-oct-git_pull_request_draft, U+F4DD
	merge = "\239\144\153", -- nf-oct-git_merge, U+F419
	closed = "\239\147\156", -- nf-oct-git_pull_request_closed, U+F4DC
	person = "\239\144\149", -- nf-oct-person, U+F415
	eye = "\239\145\129", -- nf-oct-eye, U+F441
	tag = "\239\144\146", -- nf-oct-tag, U+F412
	compare = "\239\145\191", -- nf-oct-git_compare, U+F47F
	browser = "\239\130\172", -- nf-fa-globe, U+F0AC
	refresh = "\239\128\161", -- nf-fa-refresh, U+F021
	list = "\239\128\186", -- nf-fa-list, U+F03A
	create = "\239\129\167", -- nf-fa-plus, U+F067
	search = "\239\128\130", -- nf-fa-search, U+F002
	resume = "\239\135\154", -- nf-fa-history, U+F1DA
	repo = "\239\144\129", -- nf-oct-repo, U+F401
	cancel = "\239\128\141", -- nf-fa-times, U+F00D
	confirm = "\239\128\140", -- nf-fa-check, U+F00C
	snapshot = "\239\128\176", -- nf-fa-camera, U+F030
	local_file = "\239\133\155", -- nf-fa-file, U+F15B
	copilot = "\239\146\184", -- nf-oct-copilot, U+F4B8
	suggestion = "\239\144\128", -- nf-oct-light_bulb, U+F400
	columns = "\239\131\155", -- nf-fa-columns, U+F0DB
	table = "\239\131\142", -- nf-fa-table, U+F0CE
	info = "\239\129\154", -- nf-fa-info_circle, U+F05A
	compress = "\239\129\166", -- nf-fa-compress, U+F066
}

---Review threads on a hunk, in the diff picker. An emoji, not a Nerd Font glyph.
M.THREAD_COUNT_ICON = "💬"

M.PR_STATES = {
	DRAFT = { icon = M.ICONS.draft, color = M.COLORS.gray },
	OPEN = { icon = M.ICONS.pr, color = M.COLORS.green },
	MERGED = { icon = M.ICONS.merge, color = M.COLORS.purple },
	CLOSED = { icon = M.ICONS.closed, color = M.COLORS.red },
}

---@param pr { state: string, is_draft: boolean } a PR or a list item
---@return 'DRAFT'|'OPEN'|'MERGED'|'CLOSED'
function M.pr_state(pr)
	if pr.state == "OPEN" and pr.is_draft then
		return "DRAFT"
	end
	return pr.state
end

---@param pr { state: string, is_draft: boolean }
---@return { icon: string, color: string }
function M.pr_state_style(pr)
	return M.PR_STATES[M.pr_state(pr)] or M.PR_STATES.OPEN
end

---Reviewer states, and the PR's review decision.
M.REVIEWS = {
	APPROVED = { icon = "✓", hl = "DiagnosticOk", text = "approved" },
	CHANGES_REQUESTED = { icon = "✗", hl = "DiagnosticError", text = "requested changes" },
	COMMENTED = { icon = "◆", hl = "DiagnosticInfo", text = "commented" },
	DISMISSED = { icon = "–", hl = "Comment", text = "dismissed" },
	PENDING = { icon = "…", hl = "Comment", text = "pending" },
	REQUESTED = { icon = "○", hl = "DiagnosticWarn", text = "requested" },
	REVIEW_REQUIRED = { icon = "○", hl = "DiagnosticWarn", text = "review required" },
}

---@param state string?
function M.review(state)
	return M.REVIEWS[state] or M.REVIEWS.COMMENTED
end

---`rank`: order in the Checks menu, failures first.
M.CHECKS = {
	success = { icon = "✓", hl = "DiagnosticOk", color = M.COLORS.green, rank = 3 },
	failure = { icon = "✗", hl = "DiagnosticError", color = M.COLORS.red, rank = 1 },
	pending = { icon = "●", hl = "DiagnosticWarn", color = M.COLORS.yellow, rank = 2 },
	skipped = { icon = "⊘", hl = "Comment", color = M.COLORS.gray, rank = 4 },
}

---Order of the counts in a checks summary ("✓ 12  ✗ 1").
M.CHECK_SUMMARY = { "success", "failure", "pending", "skipped" }

M.THREADS = {
	open = { icon = "○", text = "Open", color = M.COLORS.yellow },
	resolved = { icon = "✓", text = "Resolved", color = M.COLORS.green },
}

---Changed-file statuses in the diff picker.
M.FILE_STATUS = {
	added = { "A", "DiagnosticOk" },
	deleted = { "D", "DiagnosticError" },
	renamed = { "R", "DiagnosticInfo" },
	modified = { "M", "DiagnosticWarn" },
}

---@param color string? a label's color as GitHub sends it, without "#"
---@return string hex
function M.label_color(color)
	return color and ("#" .. color) or M.COLORS.gray
end

---@param thread PrsThread
---@return { icon: string, text: string, color: string }
function M.thread(thread)
	return thread.is_resolved and M.THREADS.resolved or M.THREADS.open
end

---@alias PrsSeverity 'low'|'medium'|'high'

---Labels a suggested change's diff in a review comment.
M.SUGGESTION = { text = M.ICONS.suggestion .. " Suggested change", color = M.COLORS.blue }

---Text color of diff lines, by first character. Colorschemes often give the diff
---parser's `@diff.plus`/`@diff.minus` a background only, leaving every line the code
---block's color; Neovim's `Added`/`Removed` are text colors in every colorscheme.
M.DIFF_LINES = { ["+"] = "Added", ["-"] = "Removed" }

---Copilot's review comment severities, colored like GitHub's.
M.SEVERITIES = {
	low = { rank = 1, text = "Low", color = M.COLORS.blue },
	medium = { rank = 2, text = "Medium", color = M.COLORS.orange },
	high = { rank = 3, text = "High", color = M.COLORS.red },
}

---@param value string? any case: GitHub sends "MEDIUM", badges say "Medium severity"
---@return PrsSeverity?
function M.severity(value)
	value = type(value) == "string" and value:lower() or nil
	return M.SEVERITIES[value] and value or nil
end

---@param a PrsSeverity?
---@param b PrsSeverity?
---@return PrsSeverity?
function M.max_severity(a, b)
	if not a or (b and M.SEVERITIES[b].rank > M.SEVERITIES[a].rank) then
		return b
	end
	return a
end

---@param severity PrsSeverity?
---@return string?
function M.severity_text(severity)
	local style = severity and M.SEVERITIES[severity]
	return style and (M.ICONS.copilot .. " " .. style.text) or nil
end

---@param severity PrsSeverity?
---@return { [1]: string, [2]: string }[]
function M.severity_pill(severity)
	local text = M.severity_text(severity)
	if not text then
		return {}
	end
	return ui.pill(text, M.SEVERITIES[severity].color)
end

return M
