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
			("a%d: repository(owner: $o%d, name: $r%d) { issueOrPullRequest(number: $n%d) { __typename ... on PullRequest { title } } }"):format(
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
			info[link.key] = { is_pr = is_pr, title = is_pr and node.title or nil }
		end
		callback(apply(list))
	end)
end

---@param link PrsLink
---@param repo string? the repo the links are seen from: `#12` rather than `owner/name#12` in it
---@return string
local function reference(link, repo)
	if repo and repo:lower() == link.repo:lower() then
		return "#" .. link.number
	end
	return string.format("%s#%d", link.repo, link.number)
end

---@class PrsLinkedChoice
---@field title string? menu title
---@field repo string? the repo the links are seen from
---@field on_pick fun(link: PrsLink)

---@param final PrsLink[]
---@param choice PrsLinkedChoice
local function present(final, choice)
	if #final == 0 then
		notify.notify("Linked PRs", "no PR is linked with this one", vim.log.levels.INFO)
	elseif #final == 1 then
		choice.on_pick(final[1])
	else
		local items = vim.tbl_map(function(link)
			return {
				icon = style.ICONS.pr,
				label = reference(link, choice.repo) .. (link.title and ("  " .. link.title) or ""),
				color = style.MENU.navigate,
				desc = #link.notes > 0 and table.concat(link.notes, ", ") or nil,
				action = function()
					choice.on_pick(link)
				end,
			}
		end, final)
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
		repo = session.repo,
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
