-- PR data: one GraphQL query for everything the buffer shows, and `gh pr` commands
-- for every write. Each PR is addressed by repo ("owner/name") + number, so nothing
-- here depends on Neovim's cwd.

local gh = require("prs.gh")

local M = {}

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id number title body url state isDraft createdAt updatedAt
      baseRefName headRefName headRefOid
      additions deletions changedFiles
      mergeable reviewDecision
      author { login }
      assignees(first: 50) { nodes { login } }
      labels(first: 50) { nodes { name color } }
      reviewRequests(first: 50) {
        nodes { requestedReviewer { __typename ... on User { login } ... on Team { slug } ... on Bot { login } } }
      }
      latestReviews(first: 50) { nodes { author { login } state } }
      reviews(first: 100) { nodes { author { login } state body submittedAt url } }
      comments(first: 100) { nodes { author { login } body createdAt url } }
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
          comments(first: 100) { nodes { author { login } body createdAt url diffHunk%s } }
        }
      }
    }
  }
}
]]

-- Copilot's severity flag on its review comments. Missing on servers that predate it
-- (GitHub Enterprise), where the query is retried without it.
local COPILOT_FIELDS = " isCopilotCodeReview copilotCodeReviewSeverity"
local with_copilot = true

---@class PrsComment
---@field author string
---@field body string
---@field created_at string
---@field url string?
---@field state string? Review state, for review summaries ("APPROVED", ...)
---@field diff_hunk string?
---@field severity ('low'|'medium'|'high')? Copilot review comments only
---@field flags table<integer, string>? Body line index -> severity (Copilot review overviews)

---@class PrsThread
---@field id string
---@field path string
---@field line integer? Current line on the head side (nil when outdated)
---@field original_line integer?
---@field start_line integer?
---@field is_resolved boolean
---@field is_outdated boolean
---@field diff_side string
---@field diff_hunk string
---@field severity ('low'|'medium'|'high')? Highest severity among its Copilot comments
---@field comments PrsComment[]

---@class PrsReviewer
---@field login string
---@field state string APPROVED | CHANGES_REQUESTED | COMMENTED | DISMISSED | PENDING | REQUESTED
---@field team boolean?

---@class PrsCheck
---@field name string
---@field state 'success'|'failure'|'pending'|'skipped'
---@field url string?
---@field run_id string? GitHub Actions workflow run, when the check is an Actions job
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
---@field created_at string
---@field updated_at string
---@field additions integer
---@field deletions integer
---@field changed_files integer
---@field mergeable string
---@field review_decision string?
---@field assignees string[]
---@field labels { name: string, color: string }[]
---@field reviewers PrsReviewer[]
---@field checks PrsCheck[]
---@field comments PrsComment[] Conversation: issue comments + review summaries, by date
---@field threads PrsThread[]

-- GitHub stores bodies typed in the web UI with CRLF line endings.
---@param text string?
---@return string
function M.normalize_text(text)
	return ((text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))
end

local function nodes(connection)
	return (connection and connection.nodes) or {}
end

local function login(actor)
	return (actor and actor.login) or "ghost"
end

local SEVERITY_RANK = { low = 1, medium = 2, high = 3 }

---@param comment table GraphQL review comment node
---@return ('low'|'medium'|'high')?
local function severity(comment)
	if comment.isCopilotCodeReview ~= true or type(comment.copilotCodeReviewSeverity) ~= "string" then
		return nil
	end
	local value = comment.copilotCodeReviewSeverity:lower()
	return SEVERITY_RANK[value] and value or nil
end

local ZERO_WIDTH_SPACE = "\226\128\139"

-- Tags dropped from comment bodies (their content kept). Only these: `<` in prose,
-- like `Vec<String>`, is left alone.
local STRIP_TAGS = {
	a = true, details = true, div = true, p = true, span = true, sup = true, sub = true,
	source = true, picture = true, img = true, ins = true, kbd = true, ["relative-time"] = true,
	["g-emoji"] = true, center = true, small = true, big = true, u = true, hr = true,
}

---@param tag string e.g. `<img src="x" alt="Ready">`
---@param name string attribute
---@return string?
local function attribute(tag, name)
	return tag:match("%s" .. name .. '%s*=%s*"([^"]*)"') or tag:match("%s" .. name .. "%s*=%s*'([^']*)'")
end

-- One line of HTML-flavored markdown -> plain markdown.
---@param line string
---@return string
local function clean_line(line)
	-- Images: their alt text (a badge's "Request Review"), nothing when it has none.
	line = line:gsub("<picture>.-</picture>", function(picture)
		local img = picture:match("<img[^>]*>")
		return img and (attribute(img, "alt") or "") or ""
	end)
	line = line:gsub("<img[^>]*>", function(img)
		return attribute(img, "alt") or ""
	end)
	-- Links: markdown links, so `go` and link concealing work; empty ones (an avatar
	-- that was only an image) disappear.
	line = line:gsub("(<a%s[^>]*>)(.-)</a>", function(open, inner)
		local href = attribute(open, "href")
		inner = vim.trim((inner:gsub("<[^>]->", "")))
		if inner == "" then
			return ""
		end
		return href and string.format("[%s](%s)", inner, href) or inner
	end)
	-- A badge image followed by a link of the same text: GitHub shows the icon, we'd
	-- show the word twice.
	line = line:gsub("!%[([^%]]*)%]%([^%)]*%)%s*(%[%1%]%()", "%2")
	line = line
		:gsub("<summary>%s*<strong>(.-)</strong>%s*</summary>", "**%1**")
		:gsub("<summary>(.-)</summary>", "**%1**")
		:gsub("</?strong>", "**")
		:gsub("</?b>", "**")
		:gsub("</?em>", "_")
		:gsub("</?code>", "`")
		:gsub("<br%s*/?>", " ")
	line = line:gsub("<(/?)([%a][%w%-]*)[^>]*>", function(_, name)
		return STRIP_TAGS[name:lower()] and "" or nil
	end)
	return (line:gsub(ZERO_WIDTH_SPACE, ""))
end

-- Spaces left around removed tags (`| <a><img></a> [demo]`), indentation kept.
---@param before string
---@param after string
---@return string
local function squeeze(before, after)
	if after == before then
		return after
	end
	return (after:gsub("(%S)  +", "%1 "):gsub("%s+$", ""))
end

---Comment bodies hold HTML meant for GitHub's page (bots and Copilot especially).
---Turns it into readable markdown: HTML comments and invisible link definitions
---dropped, tags reduced to their text, links kept as markdown links. Copilot's
---severity badges (alt "Low severity") are cut out and returned as a flag on their
---line, for the buffer to draw as a pill. Text without HTML comes back as it was.
---@param body string
---@return string body
---@return table<integer, string>? flags line index (1-based, in the returned body) -> 'low'|'medium'|'high'
function M.clean_body(body)
	if not body:find("[<%[\226]") then
		return body, nil
	end
	body = body:gsub("<!%-%-.-%-%->", "")
	local lines, flags = {}, {}
	for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
		-- `[vc]: #data` and the like: link definitions GitHub never displays. Ones
		-- pointing at a URL are kept, since a `[text][ref]` may use them.
		local hidden = line:match("^%s*%[[^%]]+%]:%s*%S") and not line:match("^%s*%[[^%]]+%]:%s*<?https?://")
		if not hidden then
			local flag = line:match('alt="(%a+) severity"')
			flag = flag and flag:lower()
			if flag then
				line = line:gsub("<picture>.-</picture>%s*", "", 1)
			end
			local was_blank = vim.trim(line) == ""
			line = squeeze(line, clean_line(line))
			local blank = vim.trim(line) == ""
			-- A line that held only tags goes; one blank line at most between blocks.
			if not (blank and not was_blank) and not (blank and (#lines == 0 or lines[#lines] == "")) then
				table.insert(lines, blank and "" or line)
				if flag and SEVERITY_RANK[flag] then
					flags[#lines] = flag
				end
			end
		end
	end
	while lines[#lines] == "" do
		table.remove(lines)
	end
	return table.concat(lines, "\n"), next(flags) and flags or nil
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

---@param raw table GraphQL pullRequest node
---@param repo string
---@return PrsPullRequest
function M.normalize(raw, repo)
	local reviewers, seen = {}, {}
	for _, review in ipairs(nodes(raw.latestReviews)) do
		local name = login(review.author)
		if not seen[name] then
			seen[name] = true
			table.insert(reviewers, { login = name, state = review.state })
		end
	end
	for _, request in ipairs(nodes(raw.reviewRequests)) do
		local reviewer = request.requestedReviewer or {}
		local name = reviewer.login or reviewer.slug
		if name then
			-- A re-request after a review replaces that review's state.
			local existing
			for _, r in ipairs(reviewers) do
				if r.login == name then
					existing = r
				end
			end
			if existing then
				existing.state = "REQUESTED"
			else
				table.insert(reviewers, { login = name, state = "REQUESTED", team = reviewer.slug ~= nil })
			end
		end
	end

	local checks = {}
	local commit = nodes(raw.commits)[1]
	local rollup = commit and commit.commit and commit.commit.statusCheckRollup
	for _, node in ipairs(nodes(rollup and rollup.contexts)) do
		table.insert(checks, normalize_check(node))
	end

	local comments = {}
	for _, c in ipairs(nodes(raw.comments)) do
		local body, flags = M.clean_body(M.normalize_text(c.body))
		table.insert(comments, {
			author = login(c.author),
			body = body,
			flags = flags,
			created_at = c.createdAt,
			url = c.url,
		})
	end
	-- Review summaries: only those with a body, or a verdict (approve / request changes).
	for _, r in ipairs(nodes(raw.reviews)) do
		local body, flags = M.clean_body(M.normalize_text(r.body))
		if body ~= "" or r.state == "APPROVED" or r.state == "CHANGES_REQUESTED" then
			table.insert(comments, {
				author = login(r.author),
				body = body,
				flags = flags,
				created_at = r.submittedAt or "",
				url = r.url,
				state = r.state,
			})
		end
	end
	table.sort(comments, function(a, b)
		return (a.created_at or "") < (b.created_at or "")
	end)

	local threads = {}
	for _, t in ipairs(nodes(raw.reviewThreads)) do
		local thread_comments, thread_severity = {}, nil
		for _, c in ipairs(nodes(t.comments)) do
			local comment_severity = severity(c)
			if comment_severity and SEVERITY_RANK[comment_severity] > (SEVERITY_RANK[thread_severity] or 0) then
				thread_severity = comment_severity
			end
			table.insert(thread_comments, {
				author = login(c.author),
				body = (M.clean_body(M.normalize_text(c.body))),
				created_at = c.createdAt,
				url = c.url,
				diff_hunk = c.diffHunk,
				severity = comment_severity,
			})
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
			diff_hunk = M.normalize_text(thread_comments[1] and thread_comments[1].diff_hunk or ""),
			severity = thread_severity,
			comments = thread_comments,
		})
	end
	-- Unresolved first, then by file and line, so the open work reads top to bottom.
	table.sort(threads, function(a, b)
		if a.is_resolved ~= b.is_resolved then
			return not a.is_resolved
		end
		if a.path ~= b.path then
			return a.path < b.path
		end
		return (a.line or a.original_line or 0) < (b.line or b.original_line or 0)
	end)

	return {
		repo = repo,
		id = raw.id,
		number = raw.number,
		title = raw.title or "",
		body = M.normalize_text(raw.body),
		url = raw.url,
		state = raw.state,
		is_draft = raw.isDraft == true,
		author = login(raw.author),
		base = raw.baseRefName,
		head = raw.headRefName,
		head_oid = raw.headRefOid,
		created_at = raw.createdAt,
		updated_at = raw.updatedAt,
		additions = raw.additions or 0,
		deletions = raw.deletions or 0,
		changed_files = raw.changedFiles or 0,
		mergeable = raw.mergeable,
		review_decision = raw.reviewDecision,
		assignees = vim.tbl_map(function(a)
			return a.login
		end, nodes(raw.assignees)),
		labels = vim.tbl_map(function(l)
			return { name = l.name, color = l.color }
		end, nodes(raw.labels)),
		reviewers = reviewers,
		checks = checks,
		comments = comments,
		threads = threads,
	}
end

---@param repo string owner/name
---@return string owner, string name
local function split_repo(repo)
	local owner, name = repo:match("^([^/]+)/(.+)$")
	return owner, name
end

---@param repo string
---@param number integer
---@param callback fun(pr: PrsPullRequest?, err: PrsError?)
function M.fetch(repo, number, callback)
	local owner, name = split_repo(repo)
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
		callback(M.normalize(raw, repo), nil)
	end)
end

-- Writes ------------------------------------------------------------------------

local function pr_args(repo, number, args)
	return vim.list_extend({ "pr", args[1], tostring(number), "-R", repo }, vim.list_slice(args, 2))
end

-- Title and/or body. The body goes through stdin, so its size never hits ARG_MAX.
-- Without a callback, blocks and returns (ok, err).
---@param fields { title: string?, body: string? }
---@param callback fun(ok: boolean?, err: PrsError?)?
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
	local function done(_, err)
		if callback then
			callback(err == nil, err)
		end
		return err == nil, err
	end
	if callback then
		gh.run(pr_args(repo, number, args), opts, done)
		return
	end
	return done(gh.run(pr_args(repo, number, args), opts))
end

-- Adds/removes logins or names from a list field.
---@param kind 'assignee'|'reviewer'|'label'
---@param add string[]
---@param remove string[]
---@param callback fun(ok: boolean?, err: PrsError?)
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
	gh.run(pr_args(repo, number, args), nil, function(_, err)
		callback(err == nil, err)
	end)
end

function M.set_base(repo, number, base, callback)
	gh.run(pr_args(repo, number, { "edit", "--base", base }), nil, function(_, err)
		callback(err == nil, err)
	end)
end

---@param draft boolean true: convert to draft, false: mark ready for review
function M.set_draft(repo, number, draft, callback)
	local args = draft and { "ready", "--undo" } or { "ready" }
	gh.run(pr_args(repo, number, args), nil, function(_, err)
		callback(err == nil, err)
	end)
end

---Log of one Actions check: the failed steps only when the check failed, the whole job
---otherwise. Needs `check.run_id`.
---@param check PrsCheck
---@param callback fun(log: string?, err: PrsError?)
function M.check_log(repo, check, callback)
	local args = { "run", "view", check.run_id, "-R", repo }
	if check.job_id then
		vim.list_extend(args, { "--job", check.job_id })
	end
	table.insert(args, check.state == "failure" and "--log-failed" or "--log")
	gh.run(args, nil, callback)
end

---Re-runs the failed jobs of a workflow run; jobs that passed are kept.
function M.rerun_failed(repo, run_id, callback)
	gh.run({ "run", "rerun", run_id, "-R", repo, "--failed" }, nil, function(_, err)
		callback(err == nil, err)
	end)
end

local MERGE_METHODS_QUERY = [[
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) { mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed }
}
]]

---@alias PrsMergeMethod 'merge'|'squash'|'rebase'

---Merge methods the repo allows, in the order merge, squash, rebase. Not cached:
---repo settings can change during a session.
---@param callback fun(methods: PrsMergeMethod[]?, err: PrsError?)
function M.merge_methods(repo, callback)
	local owner, name = split_repo(repo)
	gh.graphql(MERGE_METHODS_QUERY, { owner = owner, name = name }, function(data, err)
		if err then
			callback(nil, err)
			return
		end
		local settings = data and data.repository
		if not settings then
			callback(nil, { category = "Not Found", message = "can't read the merge settings of " .. repo })
			return
		end
		local methods = {}
		if settings.mergeCommitAllowed then
			table.insert(methods, "merge")
		end
		if settings.squashMergeAllowed then
			table.insert(methods, "squash")
		end
		if settings.rebaseMergeAllowed then
			table.insert(methods, "rebase")
		end
		callback(methods, nil)
	end)
end

---Merges on GitHub only: never deletes the branch, never touches the local clone.
---@param method PrsMergeMethod
function M.merge(repo, number, method, callback)
	gh.run(pr_args(repo, number, { "merge", "--" .. method }), nil, function(_, err)
		callback(err == nil, err)
	end)
end

function M.close(repo, number, callback)
	gh.run(pr_args(repo, number, { "close" }), nil, function(_, err)
		callback(err == nil, err)
	end)
end

local RESOLVE = [[
mutation($id: ID!) { resolveReviewThread(input: { threadId: $id }) { thread { id isResolved } } }
]]
local UNRESOLVE = [[
mutation($id: ID!) { unresolveReviewThread(input: { threadId: $id }) { thread { id isResolved } } }
]]

-- Resolves or unresolves a review thread. Calls back with the thread's new state.
---@param thread_id string GraphQL node id ("PRRT_...")
---@param resolved boolean
---@param callback fun(is_resolved: boolean?, err: PrsError?)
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

---@param cwd string Local clone to check out in
function M.checkout(repo, number, cwd, callback)
	gh.run(pr_args(repo, number, { "checkout" }), { cwd = cwd }, function(_, err)
		callback(err == nil, err)
	end)
end

---@param callback fun(diff: string?, err: PrsError?)
function M.diff(repo, number, callback)
	gh.run(pr_args(repo, number, { "diff" }), nil, callback)
end

-- File content at a commit, without needing a local clone.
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

-- Repo lookups (cached for the session) -------------------------------------------

local cache = {}

local function cached(key, fetch, callback)
	if cache[key] then
		callback(cache[key], nil)
		return
	end
	fetch(function(value, err)
		if value then
			cache[key] = value
		end
		callback(value, err)
	end)
end

-- Users who can be assigned or asked for a review: scoped to the repo, so it's
-- instant even in large orgs (a GitHub-wide user search is slow and noisy).
---@param callback fun(logins: string[]?, err: PrsError?)
function M.assignable_users(repo, callback)
	cached("users:" .. repo, function(done)
		gh.run({ "api", "--paginate", string.format("repos/%s/assignees?per_page=100", repo), "--jq", ".[].login" }, nil, function(stdout, err)
			if err then
				done(nil, err)
				return
			end
			done(vim.split(vim.trim(stdout), "\n", { trimempty = true }), nil)
		end)
	end, callback)
end

---@param callback fun(labels: { name: string, color: string }[]?, err: PrsError?)
function M.repo_labels(repo, callback)
	cached("labels:" .. repo, function(done)
		gh.json({ "label", "list", "-R", repo, "--limit", "500", "--json", "name,color" }, nil, done)
	end, callback)
end

---@param callback fun(branches: string[]?, err: PrsError?)
function M.branches(repo, callback)
	-- Not cached: branches come and go during a session.
	gh.run({ "api", "--paginate", string.format("repos/%s/branches?per_page=100", repo), "--jq", ".[].name" }, nil, function(stdout, err)
		if err then
			callback(nil, err)
			return
		end
		callback(vim.split(vim.trim(stdout), "\n", { trimempty = true }), nil)
	end)
end

---@class PrsListItem
---@field number integer
---@field title string
---@field author string
---@field is_draft boolean
---@field state string
---@field head string
---@field base string
---@field updated_at string
---@field review_decision string?
---@field labels string[]
---@field url string

local LIST_FIELDS = "number,title,author,isDraft,state,headRefName,baseRefName,updatedAt,reviewDecision,labels,url"

---@param list PrsListConfig
---@param opts { repo: string, branch: string?, limit: integer }
---@param callback fun(items: PrsListItem[]?, err: PrsError?)
function M.list(list, opts, callback)
	local args = { "pr", "list", "-R", opts.repo, "--json", LIST_FIELDS, "--limit", tostring(opts.limit) }
	if list.state then
		vim.list_extend(args, { "--state", list.state })
	end
	if list.search then
		vim.list_extend(args, { "--search", list.search })
	end
	if list.author then
		vim.list_extend(args, { "--author", list.author })
	end
	if list.head then
		local head = list.head == "@branch" and opts.branch or list.head
		vim.list_extend(args, { "--head", head })
	end
	gh.json(args, nil, function(decoded, err)
		if err then
			callback(nil, err)
			return
		end
		local items = {}
		for _, raw in ipairs(decoded or {}) do
			if not (list.draft == false and raw.isDraft) then
				table.insert(items, {
					number = raw.number,
					title = raw.title or "",
					author = login(raw.author),
					is_draft = raw.isDraft == true,
					state = raw.state,
					head = raw.headRefName,
					base = raw.baseRefName,
					updated_at = raw.updatedAt or "",
					review_decision = raw.reviewDecision ~= "" and raw.reviewDecision or nil,
					labels = vim.tbl_map(function(l)
						return l.name
					end, raw.labels or {}),
					url = raw.url,
				})
			end
		end
		callback(items, nil)
	end)
end

-- Test hook.
function M._reset_cache()
	cache = {}
	with_copilot = true
end

return M
