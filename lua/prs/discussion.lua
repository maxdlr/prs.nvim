local gh = require("prs.gh")

---What was said on a PR, sorted for the dashboard's comments float. Pure but for `fetch`.
local M = {}

---@class PrsDiscussionEntry
---@field id string GraphQL node id of the comment: the one a PR buffer knows
---@field author string
---@field body string
---@field url string?
---@field created_at string
---@field kind 'thread'|'comment' a review thread (its first comment) or a plain comment of the conversation
---@field resolved boolean? threads only
---@field path string? threads only
---@field note string? why the entry is in its list: `answered by @bob`, `resolved by @bob`

---@class PrsDiscussion
---@field others_open PrsDiscussionEntry[] by others, not resolved: open threads and plain comments
---@field threads PrsDiscussionEntry[] every review thread
---@field comments PrsDiscussionEntry[] every plain comment
---@field resolved PrsDiscussionEntry[] resolved threads
---@field replies PrsDiscussionEntry[] answers of others to a comment of mine
---@field answered PrsDiscussionEntry[] my threads that others answered or resolved

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      url
      comments(first: 100) { nodes { id author { login } body url createdAt } }
      reviewThreads(first: 100) {
        nodes {
          isResolved path resolvedBy { login }
          comments(first: 100) { nodes { id author { login } body url createdAt replyTo { id } } }
        }
      }
    }
  }
}
]]

---@param a string?
---@param b string?
---@return boolean
local function same_login(a, b)
	return a ~= nil and b ~= nil and a:lower() == b:lower()
end

---@param node table
---@param kind 'thread'|'comment'
---@return PrsDiscussionEntry
local function entry_of(node, kind)
	return {
		id = node.id,
		author = node.author and node.author.login or "ghost",
		body = node.body or "",
		url = node.url,
		created_at = node.createdAt or "",
		kind = kind,
	}
end

---@param data table the `data` of the GraphQL answer
---@param me string? the viewer's login, read from the data when nil
---@return PrsDiscussion?
function M.normalize(data, me)
	local pr = data and data.repository and data.repository.pullRequest
	if type(pr) ~= "table" then
		return nil
	end
	me = me or (data.viewer and data.viewer.login) or ""
	local result = { others_open = {}, threads = {}, comments = {}, resolved = {}, replies = {}, answered = {} }
	local mine_ids = {}
	for _, node in ipairs(pr.comments and pr.comments.nodes or {}) do
		local entry = entry_of(node, "comment")
		table.insert(result.comments, entry)
		if same_login(entry.author, me) then
			mine_ids[entry.id] = true
		else
			table.insert(result.others_open, entry)
		end
	end
	local threads = pr.reviewThreads and pr.reviewThreads.nodes or {}
	for _, thread in ipairs(threads) do
		for _, comment in ipairs(thread.comments and thread.comments.nodes or {}) do
			if same_login(comment.author and comment.author.login, me) then
				mine_ids[comment.id] = true
			end
		end
	end
	for _, thread in ipairs(threads) do
		local comments = thread.comments and thread.comments.nodes or {}
		if comments[1] then
			local entry = entry_of(comments[1], "thread")
			entry.resolved, entry.path = thread.isResolved == true, thread.path
			table.insert(result.threads, entry)
			local mine = same_login(entry.author, me)
			if entry.resolved then
				table.insert(result.resolved, entry)
			elseif not mine then
				table.insert(result.others_open, entry)
			end
			local resolver = thread.resolvedBy and thread.resolvedBy.login
			local answerer
			for i, comment in ipairs(comments) do
				local author = comment.author and comment.author.login
				if i > 1 and not same_login(author, me) then
					answerer = answerer or author
					if comment.replyTo and mine_ids[comment.replyTo.id] then
						table.insert(result.replies, entry_of(comment, "thread"))
					end
				end
			end
			if mine and (answerer or (entry.resolved and not same_login(resolver, me))) then
				local copy = vim.deepcopy(entry)
				copy.note = answerer and ("answered by @" .. answerer) or ("resolved by @" .. (resolver or "someone"))
				table.insert(result.answered, copy)
			end
		end
	end
	return result
end

---What waits on `me` in a PR: the lists "by others, not resolved" and "replies to my comments" of the
---comments float, counted together.
---@param pull table the `pullRequest` node, or what a search holds of it
---@param me string
---@return integer
function M.waiting_count(pull, me)
	local result = M.normalize({ repository = { pullRequest = pull } }, me)
	return result and (#result.others_open + #result.replies) or 0
end

---@param node table
---@return string?
local function login_of(node)
	return node.author and node.author.login or nil
end

---A thread, or the conversation, whose last comment is by someone else and that I took part in (a
---reply to me), or that is in a PR where I am mentioned; resolved threads do not count.
---shortcut: only the first comments of a thread are read, so a long thread may look unanswered; upgrade by asking for `last:` comments.
---@param pull table the `pullRequest` node, or what a search holds of it
---@param me string
---@param mentioned boolean the PR is one of those that mention me
---@return boolean
function M.needs_reply(pull, me, mentioned)
	for _, thread in ipairs(pull.reviewThreads and pull.reviewThreads.nodes or {}) do
		local comments = thread.comments and thread.comments.nodes or {}
		local last = comments[#comments]
		if not thread.isResolved and last and not same_login(login_of(last), me) then
			local mine = false
			for _, comment in ipairs(comments) do
				mine = mine or same_login(login_of(comment), me)
			end
			if mine or mentioned then
				return true
			end
		end
	end
	local plain = pull.comments and pull.comments.nodes or {}
	local last = plain[#plain]
	if last and not same_login(login_of(last), me) then
		for _, comment in ipairs(plain) do
			if same_login(login_of(comment), me) then
				return true
			end
		end
	end
	return false
end

---@param repo string owner/name
---@param number integer
---@param callback fun(discussion: PrsDiscussion?, err: PrsError?)
function M.fetch(repo, number, callback)
	local owner, name = gh.split_repo(repo)
	gh.graphql(QUERY, { owner = owner, name = name, number = number }, function(data, err)
		if err then
			callback(nil, err)
			return
		end
		local discussion = M.normalize(data or {})
		if not discussion then
			callback(nil, { category = "Not Found", message = string.format("%s#%d was not found", repo, number) })
			return
		end
		callback(discussion, nil)
	end)
end

return M
