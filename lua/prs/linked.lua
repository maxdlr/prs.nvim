local gh = require("prs.gh")
local honcho = require("honcho")
local links = require("prs.links")
local notify = require("prs.notify")
local queue = require("prs.queue")
local style = require("prs.style")

---The linked PRs of a PR, as an action: what a `#12` is is asked to GitHub once, for all of them in
---one request, through the shared queue; nothing waits on it but the menu that needs the answer.
local M = {}

---Per request: past this the other `#n` stay candidates, titled when the next call finds them.
---shortcut: 25 lookups an answer; upgrade by splitting into several requests.
M.BATCH = 25

---@class PrsLinkInfo
---@field is_pr boolean
---@field title string?
---@field state 'open'|'draft'|'merged'|'closed'?
---@field ci PrsInboxCi? the CI state of the last commit
---@field review_decision string?

---@type table<string, PrsLinkInfo> by `owner/name#12`, lower case: what GitHub said, kept for the session
local info = {}

---@param list PrsLink[]
---@return PrsLink[] the links GitHub has to be asked about
local function unknown(list)
	local asked = {}
	for _, link in ipairs(list) do
		local sure_and_alone = link.certain and #list == 1
		if not link.title and not info[link.key] and not sure_and_alone then
			table.insert(asked, link)
			if #asked == M.BATCH then
				break
			end
		end
	end
	return asked
end

---The lookups are variables, never part of the text: nothing a description says reaches the query.
---@param asked PrsLink[]
---@return string query
---@return table<string, string|integer> variables
function M.query(asked)
	local declared, parts, variables = {}, {}, {}
	for i, link in ipairs(asked) do
		local owner, name = gh.split_repo(link.repo)
		vim.list_extend(declared, { ("$o%d: String!"):format(i), ("$r%d: String!"):format(i), ("$n%d: Int!"):format(i) })
		table.insert(
			parts,
			("a%d: repository(owner: $o%d, name: $r%d) { issueOrPullRequest(number: $n%d) { __typename ... on PullRequest { title state isDraft merged reviewDecision commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } } } }"):format(
				i,
				i,
				i,
				i
			)
		)
		variables["o" .. i], variables["r" .. i], variables["n" .. i] = owner, name, link.number
	end
	return string.format("query(%s) { %s }", table.concat(declared, ", "), table.concat(parts, " ")), variables
end

---@param node table a PullRequest node of the batched query
---@return PrsLinkInfo
local function fetched(node)
	local state
	if node.merged == true or node.state == "MERGED" then
		state = "merged"
	elseif node.state == "CLOSED" then
		state = "closed"
	elseif node.state == "OPEN" then
		state = node.isDraft == true and "draft" or "open"
	end
	local commit = node.commits and node.commits.nodes and node.commits.nodes[1]
	local rollup = commit and commit.commit and commit.commit.statusCheckRollup
	return {
		is_pr = true,
		title = node.title,
		state = state,
		ci = rollup and require("prs.inbox").CI_STATES[rollup.state] or nil,
		review_decision = node.reviewDecision ~= vim.NIL and node.reviewDecision or nil,
	}
end

---What is known of each link, without a request: the titles GitHub gave, and the ones that are
---no PR left out.
---@param list PrsLink[]
---@return PrsLink[]
local function apply(list)
	local out = {}
	for _, link in ipairs(list) do
		local known = info[link.key]
		if not known or known.is_pr or link.pr then
			if known and known.is_pr then
				link = vim.tbl_extend("force", link, { title = link.title or known.title, certain = true })
			end
			table.insert(out, link)
		end
	end
	return out
end

---Titles the links of what GitHub tells and leaves out the `#n` that are issues (and the
---numbers that name nothing), asking once for all of them. Calls back at once when there is
---nothing to ask; on an error, with the links as they were.
---@param list PrsLink[]
---@param callback fun(list: PrsLink[], err: PrsError?)
function M.resolve(list, callback)
	local asked = unknown(list)
	if #asked == 0 then
		return callback(apply(list))
	end
	local query, variables = M.query(asked)
	queue.extra(function(done)
		gh.graphql(query, variables, done, { partial = true })
	end, function(data, err)
		if err or not data then
			return callback(list, err)
		end
		for i, link in ipairs(asked) do
			local node = data["a" .. i] and data["a" .. i].issueOrPullRequest
			local is_pr = node ~= nil and node.__typename == "PullRequest"
			info[link.key] = is_pr and fetched(node) or { is_pr = false }
		end
		callback(apply(list))
	end)
end

---@class PrsLinkStatus
---@field state 'open'|'draft'|'merged'|'closed'
---@field ci PrsInboxCi? only on an open or a draft PR
---@field review 'approved'|'changes'|'required'|nil only on an open or a draft PR

---Where a link stands: from the dashboard's PR when it holds it, else from what GitHub said.
---@param link PrsLink
---@return PrsLinkStatus?
local function status_of(link)
	local dashboard = require("prs.dashboard")
	local pr, known = link.pr, info[link.key]
	if pr then
		return { state = pr.is_draft and "draft" or "open", ci = pr.ci, review = dashboard.review_key(pr) }
	end
	if not known or not known.state then
		return nil
	end
	if known.state == "merged" or known.state == "closed" then
		return { state = known.state }
	end
	local review = dashboard.review_key({ review_decision = known.review_decision, reviews = {} })
	return { state = known.state, ci = known.ci, review = review }
end

M.HIGHLIGHTS = {
	open = "PrsLinkedOpen",
	draft = "PrsLinkedDraft",
	merged = "PrsLinkedMerged",
	closed = "PrsLinkedClosed",
}

local function define_highlights()
	vim.api.nvim_set_hl(0, "PrsLinkedOpen", { link = "DiagnosticOk", default = true })
	vim.api.nvim_set_hl(0, "PrsLinkedDraft", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "PrsLinkedMerged", { link = "Statement", default = true })
	vim.api.nvim_set_hl(0, "PrsLinkedClosed", { link = "DiagnosticError", default = true })
end
define_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("PrsLinked", { clear = true }),
	callback = define_highlights,
})

local RANK = { open = 1, draft = 2, merged = 3, closed = 3 }

---Open first, then draft, then merged and closed; the order found inside each group. A link GitHub
---could not describe counts as open: it is not buried.
---@param rows { link: PrsLink, status: PrsLinkStatus? }[]
---@return { link: PrsLink, status: PrsLinkStatus? }[]
local function sorted(rows)
	local ranked = {}
	for i, row in ipairs(rows) do
		ranked[i] = { row = row, rank = row.status and RANK[row.status.state] or 1, at = i }
	end
	table.sort(ranked, function(a, b)
		if a.rank ~= b.rank then
			return a.rank < b.rank
		end
		return a.at < b.at
	end)
	return vim.tbl_map(function(entry)
		return entry.row
	end, ranked)
end

---The sections of the menu, in order: the first one a link belongs to is where it shows.
---@type { title: string, has: fun(link: PrsLink): boolean }[]
local SECTIONS = {
	{
		title = "Stack",
		has = function(link)
			return vim.tbl_contains(link.notes, "stack parent") or vim.tbl_contains(link.notes, "stack child")
		end,
	},
	{
		title = "Mentioned here",
		has = function(link)
			return link.mentioned == true or not vim.tbl_contains(link.notes, "links here")
		end,
	},
	{
		title = "Links here",
		has = function()
			return true
		end,
	},
}

---The short note of a row: only what the section does not say already.
---@param link PrsLink
---@return string
local function note_of(link)
	local notes = {}
	if vim.tbl_contains(link.notes, "stack parent") then
		table.insert(notes, "parent")
	end
	if vim.tbl_contains(link.notes, "stack child") then
		table.insert(notes, "child")
	end
	return table.concat(notes, ", ")
end

---@param text string
---@param width integer display cells
---@return string
local function pad(text, width)
	return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

---@class PrsLinkedChoice
---@field title string? menu title
---@field on_pick fun(link: PrsLink)

---@param final PrsLink[]
---@param choice PrsLinkedChoice
local function present(final, choice)
	if #final == 0 then
		notify.notify("Linked PRs", "no PR is linked with this one", vim.log.levels.INFO)
	elseif #final == 1 then
		choice.on_pick(final[1])
	else
		local dashboard = require("prs.dashboard")
		local rows, has_ci, has_review = {}, false, false
		for _, link in ipairs(final) do
			local status = status_of(link)
			has_ci = has_ci or (status ~= nil and status.ci ~= nil)
			has_review = has_review or (status ~= nil and status.review ~= nil)
			table.insert(rows, { link = link, status = status })
		end
		local by_section = {}
		for _, row in ipairs(rows) do
			for i, section in ipairs(SECTIONS) do
				if section.has(row.link) then
					by_section[i] = by_section[i] or {}
					table.insert(by_section[i], row)
					break
				end
			end
		end
		local sort = require("prs.config").options.linked.sort == "status"
		local chunked = honcho.has and honcho.has("desc_chunks")
		local function to_item(row)
			local link, status = row.link, row.status
			local cues = {}
			if has_ci then
				local ci = status and status.ci
				table.insert(cues, { pad(ci and dashboard.icon("ci", ci) or "", dashboard.icon_width("ci")), ci and style.CHECKS[ci].hl })
			end
			if has_review then
				local review = status and status.review
				table.insert(cues, {
					pad(review and dashboard.icon("review", review) or "", dashboard.icon_width("review")),
					review and dashboard.REVIEW_HL[review],
				})
			end
			local notes = note_of(link)
			local item = {
				icon = status and dashboard.icon("state", status.state) or style.ICONS.pr,
				label = string.format("%s#%d", link.repo, link.number) .. (link.title and ("  " .. link.title) or ""),
				action = function()
					choice.on_pick(link)
				end,
			}
			local color = status and M.HIGHLIGHTS[status.state] or style.MENU.navigate
			if chunked then
				item.icon_color = color
				local desc = {}
				for i, cue in ipairs(cues) do
					table.insert(desc, cue)
					if i < #cues then
						table.insert(desc, { " " })
					end
				end
				if notes ~= "" then
					table.insert(desc, { (#cues > 0 and "  " or "") .. notes, "Comment" })
				end
				while #desc > 0 and desc[#desc][1]:match("^%s*$") do
					table.remove(desc)
				end
				item.desc = #desc > 0 and desc or nil
			else
				item.color = color
				local parts = vim.tbl_map(function(cue)
					return cue[1]
				end, cues)
				local desc = table.concat(parts, " ") .. (#parts > 0 and notes ~= "" and "  " or "") .. notes
				desc = desc:gsub("%s+$", "")
				item.desc = desc ~= "" and desc or nil
			end
			return item
		end
		local items = {}
		for i, section in ipairs(SECTIONS) do
			local group = by_section[i]
			if group then
				table.insert(items, honcho.separator(section.title))
				for _, row in ipairs(sort and sorted(group) or group) do
					table.insert(items, to_item(row))
				end
			end
		end
		honcho.menu(choice.title or "Linked PRs", items, { border_color = require("prs.config").options.menu.border_color })
	end
end

---One link goes straight to `on_pick`; several are listed in a menu, which gives the window, the
---cursor and the mode back when dismissed. When GitHub has to be asked first and the cursor left
---the window meanwhile, nothing shows: it would steal the focus.
---@param list PrsLink[]
---@param choice PrsLinkedChoice
function M.choose(list, choice)
	local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	M.resolve(list, function(resolved, err)
		if err then
			notify.error(err)
		end
		if vim.api.nvim_get_current_win() ~= win or vim.api.nvim_get_current_buf() ~= buf then
			return
		end
		present(resolved, choice)
	end)
end

---@param session PrsSession
---@return PrsLink[]
function M.of_session(session)
	local known = require("prs.dashboard").known()
	return links.of(links.index(known), session.pr)
end

---Opens the PR of a link in a split to the right of a window.
---@param link PrsLink
---@param win integer
function M.open(link, win)
	require("prs.view").open(link.repo, link.number, {
		win = vim.api.nvim_win_is_valid(win) and win or nil,
		split = true,
	})
end

---The links of the PR of this buffer.
---@param session PrsSession
function M.open_session(session)
	local win = vim.api.nvim_get_current_win()
	M.choose(M.of_session(session), {
		on_pick = function(link)
			M.open(link, win)
		end,
	})
end

---For the `<Plug>(prs-linked)` mapping: the dashboard row under the cursor, else the PR buffer.
function M.at_cursor()
	local dashboard = require("prs.dashboard")
	local _, section = dashboard.pr_at_cursor()
	if section then
		return dashboard.run("linked")
	end
	local session = require("prs.view").session()
	if not session then
		notify.notify("No PR", "no PR under the cursor", vim.log.levels.INFO)
		return
	end
	M.open_session(session)
end

function M._reset()
	info = {}
end

return M
