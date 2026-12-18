local gh = require("prs.gh")
local markup = require("prs.markup")
local style = require("prs.style")
local suggestion = require("prs.suggestion")

local M = {}

---@alias PrsCommentType 'issue'|'review'|'review_comment' a conversation comment, a review summary, a comment in a review thread

---@class PrsComment
---@field id string GraphQL node id
---@field type PrsCommentType
---@field mine boolean written by the viewer
---@field author string
---@field body string cleaned for display (markup.clean), suggestions as diffs
---@field raw_body string as written, what an edit starts from
---@field created_at string
---@field url string?
---@field state string? review summaries only: "APPROVED", ...
---@field diff_hunk string?
---@field severity PrsSeverity? Copilot review comments only
---@field flags table<integer, PrsSeverity>? body line index -> severity, from Copilot's review overview
---@field suggestions PrsSuggestion[]? review comments only

---@class PrsThread
---@field id string
---@field path string
---@field line integer? head-side line, nil when outdated
---@field original_line integer?
---@field start_line integer?
---@field is_resolved boolean
---@field is_outdated boolean
---@field diff_side string
---@field diff_hunk string
---@field severity PrsSeverity? highest among its Copilot comments
---@field comments PrsComment[]

---@class PrsReviewer
---@field login string
---@field state string a key of style.REVIEWS
---@field team boolean?

---@class PrsMyReview
---@field state string APPROVED, CHANGES_REQUESTED or DISMISSED
---@field oid string? commit the review was made on

---@class PrsCheck
---@field name string
---@field state 'success'|'failure'|'pending'|'skipped'
---@field url string?
---@field run_id string? set when the check is a GitHub Actions job
---@field job_id string?

---@class PrsPullRequest
---@field repo string owner/name
---@field id string
---@field number integer
---@field title string
---@field body string
---@field url string
---@field state 'OPEN'|'CLOSED'|'MERGED'
---@field is_draft boolean
---@field author string
---@field base string
---@field head string
---@field head_oid string
---@field viewer string? login of the viewer
---@field my_review PrsMyReview? the viewer's latest verdict
---@field created_at string
---@field updated_at string
---@field additions integer
---@field deletions integer
---@field changed_files integer
---@field mergeable string
---@field can_update_branch boolean GitHub says the viewer may merge the base into the head: true only when the head is behind
---@field review_decision string?
---@field assignees string[]
---@field labels { name: string, color: string }[]
---@field reviewers PrsReviewer[]
---@field checks PrsCheck[]
---@field comments PrsComment[] issue comments and review summaries, by date
---@field threads PrsThread[]

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id number title body url state isDraft createdAt updatedAt
      baseRefName headRefName headRefOid
      additions deletions changedFiles
      mergeable reviewDecision viewerCanUpdateBranch
      author { login }
      assignees(first: 50) { nodes { login } }
      labels(first: 50) { nodes { name color } }
      reviewRequests(first: 50) {
        nodes { requestedReviewer { __typename ... on User { login } ... on Team { slug } ... on Bot { login } } }
      }
      latestReviews(first: 50) { nodes { author { login } state } }
      reviews(first: 100) { nodes { id viewerDidAuthor author { login } state body submittedAt url commit { oid } } }
      comments(first: 100) { nodes { id viewerDidAuthor author { login } body createdAt url } }
      commits(last: 1) {
        nodes { commit { statusCheckRollup { state contexts(first: 100) { nodes {
          __typename
          ... on CheckRun { name status conclusion detailsUrl }
          ... on StatusContext { context state targetUrl }
        } } } } }
      }
      reviewThreads(first: 100) {
        nodes {
          id isResolved isOutdated path line originalLine startLine originalStartLine diffSide
          comments(first: 100) { nodes { id viewerDidAuthor author { login } body createdAt url diffHunk%s } }
        }
      }
    }
  }
}
]]

-- Servers predating Copilot reviews (GitHub Enterprise) reject the whole query when
-- these are asked for: fetch retries once without them and remembers.
local COPILOT_FIELDS = " isCopilotCodeReview copilotCodeReviewSeverity"
local with_copilot = true

local function nodes(connection)
	return (connection and connection.nodes) or {}
end

local function login(actor)
	return (actor and actor.login) or "ghost"
end

local CHECK_RUN_STATES = {
	SUCCESS = "success",
	NEUTRAL = "success",
	SKIPPED = "skipped",
	FAILURE = "failure",
	TIMED_OUT = "failure",
	CANCELLED = "failure",
	ACTION_REQUIRED = "failure",
	STARTUP_FAILURE = "failure",
	STALE = "skipped",
}

local STATUS_STATES = {
	SUCCESS = "success",
	FAILURE = "failure",
	ERROR = "failure",
	PENDING = "pending",
	EXPECTED = "pending",
}

---@return PrsCheck
local function normalize_check(node)
	if node.__typename == "StatusContext" then
		return { name = node.context, state = STATUS_STATES[node.state] or "pending", url = node.targetUrl }
	end
	local state = "pending"
	if node.status == "COMPLETED" then
		state = CHECK_RUN_STATES[node.conclusion] or "failure"
	end
	local url = node.detailsUrl
	return {
		name = node.name,
		state = state,
		url = url,
		run_id = url and url:match("/actions/runs/(%d+)") or nil,
		job_id = url and url:match("/actions/runs/%d+/job/(%d+)") or nil,
	}
end

---@return PrsReviewer[]
local function normalize_reviewers(raw)
	local reviewers, by_name = {}, {}
	for _, review in ipairs(nodes(raw.latestReviews)) do
		local name = login(review.author)
		if not by_name[name] then
			by_name[name] = { login = name, state = review.state }
			table.insert(reviewers, by_name[name])
		end
	end
	for _, request in ipairs(nodes(raw.reviewRequests)) do
		local reviewer = request.requestedReviewer or {}
		local name = reviewer.login or reviewer.slug
		if name and by_name[name] then
			-- Re-requested after reviewing: the review is no longer the current state.
			by_name[name].state = "REQUESTED"
		elseif name then
			table.insert(reviewers, { login = name, state = "REQUESTED", team = reviewer.slug ~= nil })
		end
	end
	return reviewers
end

---@param comment_type PrsCommentType
---@return PrsComment
local function normalize_comment(c, comment_type, extra)
	local raw_body = markup.normalize_text(c.body)
	local body, flags = markup.clean(raw_body)
	return vim.tbl_extend("force", {
		id = c.id,
		type = comment_type,
		mine = c.viewerDidAuthor == true,
		author = login(c.author),
		body = body,
		raw_body = raw_body,
		flags = flags,
		created_at = c.createdAt,
		url = c.url,
	}, extra or {})
end

---@return PrsComment[]
local function normalize_conversation(raw)
	local comments = {}
	for _, c in ipairs(nodes(raw.comments)) do
		table.insert(comments, normalize_comment(c, "issue"))
	end
	for _, r in ipairs(nodes(raw.reviews)) do
		local review = normalize_comment(r, "review", { created_at = r.submittedAt or "", state = r.state })
		-- A review without text is noise in the conversation, unless it's a verdict.
		if review.body ~= "" or r.state == "APPROVED" or r.state == "CHANGES_REQUESTED" then
			table.insert(comments, review)
		end
	end
	table.sort(comments, function(a, b)
		return (a.created_at or "") < (b.created_at or "")
	end)
	return comments
end

---What a thread's suggestions replace. Suggestions only exist on the head side; the hunk
---is GitHub's as of the comment, so it's the original range that ends it.
---@param t table GraphQL review thread
---@return PrsCommentedLines?
local function commented_lines(t, diff_hunk)
	if (t.diffSide or "RIGHT") ~= "RIGHT" or diff_hunk == "" then
		return nil
	end
	local last, first = t.originalLine, t.originalStartLine
	local count = (last and first) and (last - first + 1) or 1
	return suggestion.commented_lines(diff_hunk, count)
end

---@return PrsThread[]
local function normalize_threads(raw)
	local threads = {}
	for _, t in ipairs(nodes(raw.reviewThreads)) do
		local comments, severity = {}, nil
		for _, c in ipairs(nodes(t.comments)) do
			local comment_severity = c.isCopilotCodeReview == true and style.severity(c.copilotCodeReviewSeverity) or nil
			severity = style.max_severity(severity, comment_severity)
			local comment = normalize_comment(c, "review_comment", { diff_hunk = c.diffHunk, severity = comment_severity })
			comment.flags = nil
			table.insert(comments, comment)
		end
		local diff_hunk = markup.normalize_text(comments[1] and comments[1].diff_hunk or "")
		local commented = commented_lines(t, diff_hunk)
		for _, comment in ipairs(comments) do
			comment.body, comment.suggestions = suggestion.render(comment.body, commented)
		end
		table.insert(threads, {
			id = t.id,
			path = t.path,
			line = t.line,
			original_line = t.originalLine,
			start_line = t.startLine or t.originalStartLine,
			is_resolved = t.isResolved == true,
			is_outdated = t.isOutdated == true,
			diff_side = t.diffSide or "RIGHT",
			diff_hunk = diff_hunk,
			severity = severity,
			comments = comments,
		})
	end
	-- Open work first, top to bottom through the files.
	table.sort(threads, function(a, b)
		if a.is_resolved ~= b.is_resolved then
			return not a.is_resolved
		end
		if a.path ~= b.path then
			return a.path < b.path
		end
		return (a.line or a.original_line or 0) < (b.line or b.original_line or 0)
	end)
	return threads
end

---The viewer's latest verdict: a plain comment doesn't change an approval.
---@return PrsMyReview?
local function normalize_my_review(raw)
	local latest
	for _, r in ipairs(nodes(raw.reviews)) do
		local verdict = r.state == "APPROVED" or r.state == "CHANGES_REQUESTED" or r.state == "DISMISSED"
		if r.viewerDidAuthor == true and verdict and (not latest or (r.submittedAt or "") >= (latest.submittedAt or "")) then
			latest = r
		end
	end
	return latest and { state = latest.state, oid = latest.commit and latest.commit.oid } or nil
end

---@param raw table GraphQL pullRequest node
---@param repo string
---@param viewer string? login of the viewer
---@return PrsPullRequest
function M.normalize(raw, repo, viewer)
	local commit = nodes(raw.commits)[1]
	local rollup = commit and commit.commit and commit.commit.statusCheckRollup
	return {
		repo = repo,
		id = raw.id,
		number = raw.number,
		title = raw.title or "",
		body = markup.normalize_text(raw.body),
		url = raw.url,
		state = raw.state,
		is_draft = raw.isDraft == true,
		author = login(raw.author),
		base = raw.baseRefName,
		head = raw.headRefName,
		head_oid = raw.headRefOid,
		viewer = viewer,
		my_review = normalize_my_review(raw),
		created_at = raw.createdAt,
		updated_at = raw.updatedAt,
		additions = raw.additions or 0,
		deletions = raw.deletions or 0,
		changed_files = raw.changedFiles or 0,
		mergeable = raw.mergeable,
		can_update_branch = raw.viewerCanUpdateBranch == true,
		review_decision = raw.reviewDecision,
		assignees = vim.tbl_map(function(a)
			return a.login
		end, nodes(raw.assignees)),
		labels = vim.tbl_map(function(l)
			return { name = l.name, color = l.color }
		end, nodes(raw.labels)),
		reviewers = normalize_reviewers(raw),
		checks = vim.tbl_map(normalize_check, nodes(rollup and rollup.contexts)),
		comments = normalize_conversation(raw),
		threads = normalize_threads(raw),
	}
end

---@class PrsCommentStats
---@field total integer comments with text, in threads and the conversation (a bare verdict isn't one)
---@field open integer unresolved threads
---@field outdated integer unresolved threads whose code changed since
---@field resolved integer
---@field authors { login: string, count: integer }[] most comments first
---@field last PrsComment? the most recent

---@param pr PrsPullRequest
---@return PrsCommentStats
function M.comment_stats(pr)
	local stats = { total = 0, open = 0, outdated = 0, resolved = 0, authors = {} }
	local counts = {}
	local function count(comment)
		if comment.body == "" then
			return
		end
		stats.total = stats.total + 1
		counts[comment.author] = (counts[comment.author] or 0) + 1
		if not stats.last or (comment.created_at or "") > (stats.last.created_at or "") then
			stats.last = comment
		end
	end
	for _, thread in ipairs(pr.threads) do
		if thread.is_resolved then
			stats.resolved = stats.resolved + 1
		else
			stats.open = stats.open + 1
			stats.outdated = stats.outdated + (thread.is_outdated and 1 or 0)
		end
		for _, comment in ipairs(thread.comments) do
			count(comment)
		end
	end
	for _, comment in ipairs(pr.comments) do
		count(comment)
	end
	for author, n in pairs(counts) do
		table.insert(stats.authors, { login = author, count = n })
	end
	table.sort(stats.authors, function(a, b)
		if a.count ~= b.count then
			return a.count > b.count
		end
		return a.login < b.login
	end)
	return stats
end

---@param callback fun(pr: PrsPullRequest?, err: PrsError?)
function M.fetch(repo, number, callback)
	local owner, name = gh.split_repo(repo)
	local query = QUERY:format(with_copilot and COPILOT_FIELDS or "")
	gh.graphql(query, { owner = owner, name = name, number = tonumber(number) }, function(data, err)
		if err and with_copilot and err.message:find("copilotCodeReview", 1, true) then
			with_copilot = false
			M.fetch(repo, number, callback)
			return
		end
		if err then
			callback(nil, err)
			return
		end
		local raw = data and data.repository and data.repository.pullRequest
		if not raw then
			callback(nil, { category = "Not Found", message = string.format("no PR #%s in %s", number, repo) })
			return
		end
		callback(M.normalize(raw, repo, data.viewer and data.viewer.login), nil)
	end)
end

local function pr_args(repo, number, args)
	return vim.list_extend({ "pr", args[1], tostring(number), "-R", repo }, vim.list_slice(args, 2))
end

---The body goes through stdin, so its size never hits ARG_MAX. Without a callback,
---blocks and returns (ok, err).
---@param fields { title: string?, body: string? }
---@param callback fun(ok: boolean, err: PrsError?)?
---@return boolean? ok
---@return PrsError? err
function M.update(repo, number, fields, callback)
	local args = { "edit" }
	local opts = {}
	if fields.title then
		vim.list_extend(args, { "--title", fields.title })
	end
	if fields.body then
		vim.list_extend(args, { "--body-file", "-" })
		opts.stdin = fields.body
	end
	if callback then
		gh.run(pr_args(repo, number, args), opts, gh.ok(callback))
		return
	end
	local _, err = gh.run(pr_args(repo, number, args), opts)
	return err == nil, err
end

---@param kind 'assignee'|'reviewer'|'label'
---@param add string[]
---@param remove string[]
---@param callback fun(ok: boolean, err: PrsError?)
function M.edit_list(repo, number, kind, add, remove, callback)
	local args = { "edit" }
	if #add > 0 then
		vim.list_extend(args, { "--add-" .. kind, table.concat(add, ",") })
	end
	if #remove > 0 then
		vim.list_extend(args, { "--remove-" .. kind, table.concat(remove, ",") })
	end
	if #args == 1 then
		callback(true, nil)
		return
	end
	gh.run(pr_args(repo, number, args), nil, gh.ok(callback))
end

---On someone who already reviewed, this is GitHub's "re-request review".
---@param login string a user, not a team
---@param callback fun(ok: boolean, err: PrsError?)
function M.request_review(repo, number, login, callback)
	local path = string.format("repos/%s/pulls/%d/requested_reviewers", repo, number)
	gh.run({ "api", "--method", "POST", path, "-f", "reviewers[]=" .. login }, nil, gh.ok(callback))
end

function M.set_base(repo, number, base, callback)
	gh.run(pr_args(repo, number, { "edit", "--base", base }), nil, gh.ok(callback))
end

---@param draft boolean true: convert to draft, false: mark ready for review
function M.set_draft(repo, number, draft, callback)
	gh.run(pr_args(repo, number, draft and { "ready", "--undo" } or { "ready" }), nil, gh.ok(callback))
end

---On GitHub only: never deletes the branch, never touches the local clone.
---@param method PrsMergeMethod
function M.merge(repo, number, method, callback)
	gh.run(pr_args(repo, number, { "merge", "--" .. method }), nil, gh.ok(callback))
end

---Waits between two reads of an async merge (ms): the last one repeats.
M.POLL_MS = { 2000, 4000, 8000, 16000, 30000 }
---An async merge still pending after this long (ms) is given up on: GitHub goes on without us.
M.POLL_TIMEOUT_MS = 180000

---@class PrsAsyncMerge
---@field status 'merged'|'enqueued'|'failed'
---@field message string?

---@param repo string
---@param number integer
---@param uuid string?
---@return string[] args of `gh api`, a read when `uuid` is given
local function merge_async_args(repo, number, uuid)
	local path = string.format("repos/%s/pulls/%d/merge-async", repo, number)
	local args = { "api", "-H", "X-GitHub-Api-Version: " .. require("prs.stack").API_VERSION }
	if uuid then
		table.insert(args, path .. "/" .. uuid)
	else
		vim.list_extend(args, { "-X", "PUT", path, "--input", "-" })
	end
	return args
end

---Reads the result of an async merge until it is final, waiting longer each time.
---@param callback fun(result: PrsAsyncMerge?, err: PrsError?)
local function poll_async_merge(repo, number, uuid, callback)
	local waited, step = 0, 0
	local read
	local function wait_then_read()
		step = step + 1
		local delay = M.POLL_MS[math.min(step, #M.POLL_MS)]
		if waited + delay > M.POLL_TIMEOUT_MS then
			callback(nil, {
				category = "Merge",
				message = string.format("still pending after %ds: check the PR on GitHub", waited / 1000),
			})
			return
		end
		waited = waited + delay
		local timer = assert(vim.uv.new_timer())
		timer:start(
			delay,
			0,
			vim.schedule_wrap(function()
				timer:stop()
				timer:close()
				read()
			end)
		)
	end
	function read()
		gh.json(merge_async_args(repo, number, uuid), nil, function(data, err)
			if err then
				callback(nil, err)
			elseif data and data.status == "pending" then
				wait_then_read()
			elseif data and (data.status == "merged" or data.status == "enqueued" or data.status == "failed") then
				callback({ status = data.status, message = data.details and data.details.message }, nil)
			else
				callback(nil, { category = "Response Error", message = "unexpected answer to the merge request" })
			end
		end)
	end
	wait_then_read()
end

---Merges with GitHub's asynchronous API, the only one for a PR in a stack (it also merges the
---open PRs below). Calls back once, when the merge is final.
---@param method PrsMergeMethod
---@param sha string? the head the caller saw: GitHub cancels the merge when the head moved
---@param callback fun(result: PrsAsyncMerge?, err: PrsError?)
function M.merge_async(repo, number, method, sha, callback)
	local body = { merge_method = method, sha = sha }
	gh.json(merge_async_args(repo, number), { stdin = vim.json.encode(body) }, function(data, err)
		if err then
			-- 409: a merge of this PR is already pending, its UUID is in the body.
			local ok, held = pcall(vim.json.decode, err.stdout or "", { luanil = { object = true, array = true } })
			local uuid = ok and type(held) == "table" and held.details and held.details.uuid
			if err.message:find("HTTP 409", 1, true) and uuid then
				poll_async_merge(repo, number, uuid, callback)
			else
				callback(nil, err)
			end
			return
		end
		local uuid = data and data.details and data.details.uuid
		if data and data.status == "pending" and uuid then
			poll_async_merge(repo, number, uuid, callback)
		elseif data and (data.status == "merged" or data.status == "enqueued" or data.status == "failed") then
			callback({ status = data.status, message = data.details and data.details.message }, nil)
		else
			callback(nil, { category = "Response Error", message = "unexpected answer to the merge request" })
		end
	end)
end

function M.close(repo, number, callback)
	gh.run(pr_args(repo, number, { "close" }), nil, gh.ok(callback))
end

---@param cwd string the local clone
function M.checkout(repo, number, cwd, callback)
	gh.run(pr_args(repo, number, { "checkout" }), { cwd = cwd }, gh.ok(callback))
end

---@param callback fun(diff: string?, err: PrsError?)
function M.diff(repo, number, callback)
	gh.run(pr_args(repo, number, { "diff" }), nil, callback)
end

---@param callback fun(content: string?, err: PrsError?)
function M.file_at(repo, sha, path, callback)
	local encoded = path:gsub("[^%w%-%._~/]", function(c)
		return string.format("%%%02X", c:byte())
	end)
	gh.run({
		"api",
		"-H",
		"Accept: application/vnd.github.raw",
		string.format("repos/%s/contents/%s?ref=%s", repo, encoded, sha),
	}, nil, callback)
end

local RESOLVE = [[
mutation($id: ID!) { resolveReviewThread(input: { threadId: $id }) { thread { id isResolved } } }
]]
local UNRESOLVE = [[
mutation($id: ID!) { unresolveReviewThread(input: { threadId: $id }) { thread { id isResolved } } }
]]

---@param thread_id string GraphQL node id ("PRRT_...")
---@param callback fun(is_resolved: boolean?, err: PrsError?) the thread's state on GitHub afterwards
function M.set_thread_resolved(thread_id, resolved, callback)
	gh.graphql(resolved and RESOLVE or UNRESOLVE, { id = thread_id }, function(data, err)
		if err then
			callback(nil, err)
			return
		end
		local payload = data and (data.resolveReviewThread or data.unresolveReviewThread)
		local thread = payload and payload.thread
		if not thread then
			callback(nil, { category = "Response Error", message = "unexpected response to the thread update" })
			return
		end
		callback(thread.isResolved == true, nil)
	end)
end

local REPLY = [[
mutation($thread: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: { pullRequestReviewThreadId: $thread, body: $body }) { comment { id } }
}
]]

---@param thread_id string GraphQL node id ("PRRT_...")
---@param callback fun(ok: boolean, err: PrsError?)
function M.reply_to_thread(thread_id, body, callback)
	gh.graphql(REPLY, { thread = thread_id, body = body }, function(data, err)
		if err then
			callback(false, err)
			return
		end
		local payload = data and data.addPullRequestReviewThreadReply
		if not (payload and payload.comment) then
			callback(false, { category = "Response Error", message = "unexpected response to the reply" })
			return
		end
		callback(true, nil)
	end)
end

---A new conversation comment; the body goes through stdin like `update`'s.
---@param callback fun(ok: boolean, err: PrsError?)
function M.comment(repo, number, body, callback)
	gh.run(pr_args(repo, number, { "comment", "--body-file", "-" }), { stdin = body }, gh.ok(callback))
end

---Each comment type has its own mutation, input field and payload.
---@type table<PrsCommentType, { mutation: string, input: string, payload: string }>
local EDITS = {
	issue = { mutation = "updateIssueComment", input = "id", payload = "issueComment" },
	review = { mutation = "updatePullRequestReview", input = "pullRequestReviewId", payload = "pullRequestReview" },
	review_comment = {
		mutation = "updatePullRequestReviewComment",
		input = "pullRequestReviewCommentId",
		payload = "pullRequestReviewComment",
	},
}

---Replaces the comment's whole body.
---@param comment PrsComment
---@param callback fun(ok: boolean, err: PrsError?)
function M.edit_comment(comment, body, callback)
	local edit = EDITS[comment.type]
	local query = string.format(
		"mutation($id: ID!, $body: String!) { %s(input: { %s: $id, body: $body }) { %s { id } } }",
		edit.mutation,
		edit.input,
		edit.payload
	)
	gh.graphql(query, { id = comment.id, body = body }, function(data, err)
		if err then
			callback(false, err)
			return
		end
		local payload = data and data[edit.mutation]
		if not (payload and payload[edit.payload]) then
			callback(false, { category = "Response Error", message = "unexpected response to the edit" })
			return
		end
		callback(true, nil)
	end)
end

---@class PrsApproveInfo
---@field viewer string?
---@field author string
---@field state string?
---@field is_draft boolean
---@field head_oid string?
---@field review { state: string, oid: string? }? the viewer's latest verdict

---Whether "Approve" is offered: not on your own PR, nor a closed or draft one. Approving
---again is pointless until a commit comes after the approval; when the review doesn't say
---which commit it was on, its state alone decides.
---@param info PrsApproveInfo
---@return 'hidden'|'disabled'|'ok'
function M.approve_state(info)
	local viewer = info.viewer
	if not viewer or viewer == "" or viewer:lower() == info.author:lower() then
		return "hidden"
	end
	if info.state ~= "OPEN" or info.is_draft then
		return "hidden"
	end
	local review = info.review
	if review and review.state == "APPROVED" then
		local stale = review.oid and info.head_oid and info.head_oid ~= "" and review.oid ~= info.head_oid
		if not stale then
			return "disabled"
		end
	end
	return "ok"
end

M.APPROVED_REASON = "already approved"

local NODE_ID = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
}
]]

---@param callback fun(id: string?, err: PrsError?)
function M.node_id(repo, number, callback)
	local owner, name = gh.split_repo(repo)
	gh.graphql(NODE_ID, { owner = owner, name = name, number = tonumber(number) }, function(data, err)
		if err then
			callback(nil, err)
			return
		end
		local node = data and data.repository and data.repository.pullRequest
		if not (node and node.id) then
			callback(nil, { category = "Not Found", message = string.format("no PR #%s in %s", number, repo) })
			return
		end
		callback(node.id, nil)
	end)
end

local APPROVE = [[
mutation($id: ID!) {
  addPullRequestReview(input: { pullRequestId: $id, event: APPROVE }) { pullRequestReview { id state } }
}
]]

---Approves without a body. Fetches the node id first when it isn't known.
---@param id string? GraphQL node id of the PR
---@param callback fun(ok: boolean, err: PrsError?)
function M.approve(repo, number, id, callback)
	local function send(node_id)
		gh.graphql(APPROVE, { id = node_id }, function(data, err)
			if err then
				callback(false, err)
				return
			end
			local payload = data and data.addPullRequestReview
			if not (payload and payload.pullRequestReview) then
				callback(false, { category = "Response Error", message = "unexpected response to the approval" })
				return
			end
			callback(true, nil)
		end)
	end
	if id and id ~= "" then
		send(id)
		return
	end
	require("prs.queue").extra(function(cb)
		M.node_id(repo, number, cb)
	end, function(node_id, err)
		if err or not node_id then
			callback(false, err)
			return
		end
		send(node_id)
	end)
end

---@class PrsUpdateBranchInfo
---@field state string?
---@field mergeable string?
---@field can_update_branch boolean?

---Whether "Update branch" is offered, as on GitHub's button: the PR is open, GitHub found no
---conflict with the base (`UNKNOWN` is not known: hidden), and `viewerCanUpdateBranch` says the
---head is behind the base and the viewer may update it.
---@param info PrsUpdateBranchInfo
---@return boolean
function M.can_update_branch(info)
	return info.state == "OPEN" and info.mergeable == "MERGEABLE" and info.can_update_branch == true
end

local UPDATE_BRANCH = [[
mutation($id: ID!, $oid: GitObjectID!) {
  updatePullRequestBranch(input: { pullRequestId: $id, expectedHeadOid: $oid, updateMethod: MERGE }) {
    pullRequest { id }
  }
}
]]

---Merges the base into the head with a merge commit, like GitHub's "Update with merge commit".
---`head_oid` is the head the caller saw: GitHub refuses when the head has moved since.
---Fetches the node id first when it isn't known.
---@param id string? GraphQL node id of the PR
---@param head_oid string
---@param callback fun(ok: boolean, err: PrsError?)
function M.update_branch(repo, number, id, head_oid, callback)
	local function send(node_id)
		gh.graphql(UPDATE_BRANCH, { id = node_id, oid = head_oid }, function(data, err)
			if err then
				callback(false, err)
				return
			end
			local payload = data and data.updatePullRequestBranch
			if not (payload and payload.pullRequest) then
				callback(false, { category = "Response Error", message = "unexpected response to the update" })
				return
			end
			callback(true, nil)
		end)
	end
	if id and id ~= "" then
		send(id)
		return
	end
	require("prs.queue").extra(function(cb)
		M.node_id(repo, number, cb)
	end, function(node_id, err)
		if err or not node_id then
			callback(false, err)
			return
		end
		send(node_id)
	end)
end

function M._reset_cache()
	with_copilot = true
end

return M
