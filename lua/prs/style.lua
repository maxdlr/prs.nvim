local ui = require("prs.ui")

local M = {}

M.PR_STATES = {
	DRAFT = { icon = "", color = "#8B949E" },
	OPEN = { icon = "", color = "#3FB950" },
	MERGED = { icon = "", color = "#A371F7" },
	CLOSED = { icon = "", color = "#F85149" },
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
	success = { icon = "✓", hl = "DiagnosticOk", color = "#3FB950", rank = 3 },
	failure = { icon = "✗", hl = "DiagnosticError", color = "#F85149", rank = 1 },
	pending = { icon = "●", hl = "DiagnosticWarn", color = "#D29922", rank = 2 },
	skipped = { icon = "⊘", hl = "Comment", color = "#8B949E", rank = 4 },
}

---Order of the counts in a checks summary ("✓ 12  ✗ 1").
M.CHECK_SUMMARY = { "success", "failure", "pending", "skipped" }

M.THREADS = {
	open = { icon = "○", text = "Open", color = "#D29922" },
	resolved = { icon = "✓", text = "Resolved", color = "#3FB950" },
}

---@param thread PrsThread
---@return { icon: string, text: string, color: string }
function M.thread(thread)
	return thread.is_resolved and M.THREADS.resolved or M.THREADS.open
end

---@alias PrsSeverity 'low'|'medium'|'high'

---Copilot's review comment severities, colored like GitHub's.
M.SEVERITIES = {
	low = { rank = 1, text = "Low", color = "#58A6FF" },
	medium = { rank = 2, text = "Medium", color = "#DB6D28" },
	high = { rank = 3, text = "High", color = "#F85149" },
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
