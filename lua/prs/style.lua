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

M.PR_STATES = {
	DRAFT = { icon = "", color = M.COLORS.gray },
	OPEN = { icon = "", color = M.COLORS.green },
	MERGED = { icon = "", color = M.COLORS.purple },
	CLOSED = { icon = "", color = M.COLORS.red },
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

---Copilot's review comment severities, colored like GitHub's.
M.SEVERITIES = {
	low = { rank = 1, text = "Low", color = M.COLORS.blue },
	medium = { rank = 2, text = "Medium", color = M.COLORS.orange },
	high = { rank = 3, text = "High", color = M.COLORS.red },
}

M.COPILOT_ICON = "\239\146\184" -- nf-oct-copilot, U+F4B8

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
	return style and (M.COPILOT_ICON .. " " .. style.text) or nil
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
