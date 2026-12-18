local discussion = require("prs.discussion")
local gh = require("prs.gh")
local ui = require("prs.ui")

local M = {}

---@alias PrsInboxColumn string `mine`, `others`, or the id of a column of your own
---@alias PrsInboxGroup 'act'|'wait'|'rest'
---@alias PrsInboxCi 'success'|'failure'|'pending'

---@class PrsInboxReview
---@field login string?
---@field state string
---@field oid string? commit the review was made on

---@class PrsInboxPr
---@field repo string owner/name
---@field number integer
---@field title string
---@field body string the description, where the Airtable links and the linked PRs are read
---@field url string
---@field author string
---@field is_draft boolean
---@field head string branch
---@field base string branch the PR is based on: the `head` of another PR when the two are stacked
---@field head_oid string
---@field created_at string
---@field updated_at string
---@field review_decision string?
---@field mergeable string?
---@field can_update_branch boolean head behind the base, and the viewer may update it
---@field ci PrsInboxCi? nil: no checks
---@field open_threads integer
---@field reviews PrsInboxReview[] latest opinionated review of each reviewer
---@field reviewers PrsInboxReview[] latest review of each reviewer, comments included
---@field requested string[] logins whose review is requested
---@field discussion table? the comments of the search node, for `discussion.waiting_count`

---@class PrsInboxSection
---@field id string
---@field title string
---@field column PrsInboxColumn
---@field column_title string? shown title of the column
---@field group PrsInboxGroup? built-in sections only: the group title above it
---@field deps string[] the requests the section depends on
---@field query string? a custom section: the raw GitHub search, sent as it is
---@field description string? a custom section: what it is for, under its title
---@field folded boolean? a custom section: folded when the dashboard opens

---@alias PrsInboxSources table<'mine'|'requested'|'reviewed'|'mentions', PrsInboxPr[]?>

---In display order, per column and group.
---@type PrsInboxSection[]
M.SECTIONS = {
	{ id = "to_act", title = "To act", column = "mine", group = "act", deps = { "mine" } },
	{ id = "waiting_review", title = "Waiting review", column = "mine", group = "wait", deps = { "mine" } },
	{ id = "ready", title = "Ready to merge", column = "mine", group = "rest", deps = { "mine" } },
	{ id = "ci_failing", title = "CI failing", column = "mine", group = "rest", deps = { "mine" } },
	{ id = "drafts", title = "Drafts", column = "mine", group = "rest", deps = { "mine" } },
	{ id = "to_review", title = "Review requested", column = "others", group = "act", deps = { "others" } },
	{ id = "back_to_me", title = "Back to me", column = "others", group = "act", deps = { "others" } },
	{
		id = "waiting_reply",
		title = "Waiting on my reply",
		column = "others",
		group = "act",
		deps = { "others", "mentions" },
	},
	{ id = "waiting_author", title = "Waiting author", column = "others", group = "wait", deps = { "others" } },
	{
		id = "mentioned",
		title = "Mentioned",
		column = "others",
		group = "rest",
		deps = { "mine", "others", "mentions" },
	},
}

---The sections of `dashboard.columns`, in the order written: columns left to right, sections top to
---bottom. A built-in section listed nowhere is not there. The id of a section of your own (`custom_1`,
---...) is also the name of its request.
---@return PrsInboxSection[]
function M.sections()
	local by_id = {}
	for _, section in ipairs(M.SECTIONS) do
		by_id[section.id] = section
	end
	local sections, count = {}, 0
	for _, column in ipairs(require("prs.config").options.dashboard.columns) do
		for _, entry in ipairs(column.sections) do
			if type(entry) == "string" then
				table.insert(sections, vim.tbl_extend("force", by_id[entry], { column = column.id, column_title = column.title }))
			else
				count = count + 1
				local id = "custom_" .. (entry.index or count)
				table.insert(sections, {
					id = id,
					title = entry.name,
					description = entry.description,
					column = column.id,
					column_title = column.title,
					deps = { id },
					query = entry.query,
					folded = entry.folded,
				})
			end
		end
	end
	return sections
end

---@param name string id of a column
---@return string title the one of `dashboard.columns`, else the built-in one, else the id
function M.column_title(name)
	local config = require("prs.config")
	for _, column in ipairs(config.options.dashboard.columns) do
		if column.id == name then
			return column.title
		end
	end
	return config.DASHBOARD_COLUMN_TITLES[name] or name
end

---@return string[] every request of a load: the three built-in ones, then one per custom section
function M.requests()
	local requests = { "mine", "others", "mentions" }
	for _, section in ipairs(M.sections()) do
		if section.query then
			table.insert(requests, section.id)
		end
	end
	return requests
end

---Pages are not followed: past this, the oldest are missing.
M.LIMIT = 50

---Only what the dashboard reads. The nested lists cost most (their sizes multiply, per PR): threads
---and their comments serve the open-thread count and the "waiting on my reply" checks, the
---plain comments the same; the reviews and requests are a handful of people.
---shortcut: 50 threads of 5 comments, the last 10 plain comments: past that a PR may look quieter than it is; upgrade by raising `first:`.
---@return string
local function fragment()
	return [[
fragment PrFields on PullRequest {
  number title body url isDraft createdAt updatedAt reviewDecision mergeable viewerCanUpdateBranch
  headRefName baseRefName headRefOid
  author { login }
  repository { nameWithOwner defaultBranchRef { name } }
  reviewThreads(first: 50) {
    nodes { isResolved comments(first: 5) { nodes { id author { login } replyTo { id } } } }
  }
  comments(last: 10) { nodes { id author { login } } }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
  latestOpinionatedReviews(first: 10) { nodes { author { login } state commit { oid } } }
  latestReviews(first: 10) { nodes { author { login } state commit { oid } } }
  reviewRequests(first: 10) { nodes { requestedReviewer { ... on User { login } } } }
}
]]
end

---@param scope PrsDashboardScope?
---@return string Search qualifiers that limit the PRs to the scope: `org:a org:b repo:o/r`, which GitHub ORs
function M.scope_terms(scope)
	local terms = {}
	for _, org in ipairs(scope and scope.orgs or {}) do
		table.insert(terms, "org:" .. org)
	end
	for _, repo in ipairs(scope and scope.repos or {}) do
		table.insert(terms, "repo:" .. repo)
	end
	return table.concat(terms, " ")
end

---@param alias string
---@param terms string GitHub search terms
---@param scope string Qualifiers of the scope, `""` for all of GitHub
---@return string
local function search(alias, terms, scope)
	return string.format(
		'%s: search(query: "is:pr is:open archived:false %s %s sort:created-asc", type: ISSUE, first: %d) { nodes { ...PrFields } }',
		alias,
		terms,
		scope,
		M.LIMIT
	)
end

---One request per source: a failure shows in the sections that depend on it only.
---@param scope PrsDashboardScope?
---@return table<string, string>
function M.queries(scope)
	local where = M.scope_terms(scope)
	return {
		mine = string.format("query { viewer { login } %s }\n%s", search("mine", "author:@me", where), fragment()),
		others = string.format(
			"query { viewer { login } %s %s }\n%s",
			search("requested", "review-requested:@me", where),
			search("reviewed", "reviewed-by:@me -author:@me", where),
			fragment()
		),
		mentions = string.format(
			"query { viewer { login } %s }\n%s",
			search("mentions", "mentions:@me -author:@me", where),
			fragment()
		),
	}
end

---The search is a variable, never part of the text: quotes and parentheses cannot break the request.
---@param id string alias of the search, and name of its request
---@return string
function M.custom_query(id)
	return string.format(
		"query($q: String!) { viewer { login } %s: search(query: $q, type: ISSUE, first: %d) { nodes { ...PrFields } } }\n%s",
		id,
		M.LIMIT,
		fragment()
	)
end

---@type table<string, PrsInboxCi>
local CI_STATES = {
	SUCCESS = "success",
	FAILURE = "failure",
	ERROR = "failure",
	PENDING = "pending",
	EXPECTED = "pending",
}
M.CI_STATES = CI_STATES

---@param nodes table?
---@return PrsInboxReview[]
local function reviews_of(nodes)
	local reviews = {}
	for _, node in ipairs(nodes or {}) do
		table.insert(reviews, {
			login = node.author and node.author.login,
			state = node.state,
			oid = node.commit and node.commit.oid,
		})
	end
	return reviews
end

---@param raw table a PullRequest node of a search
---@return PrsInboxPr?
function M.normalize(raw)
	if type(raw) ~= "table" or not raw.number or not raw.repository then
		return nil
	end
	local commit = raw.commits and raw.commits.nodes and raw.commits.nodes[1]
	local rollup = commit and commit.commit and commit.commit.statusCheckRollup
	local open_threads = 0
	for _, thread in ipairs(raw.reviewThreads and raw.reviewThreads.nodes or {}) do
		if not thread.isResolved then
			open_threads = open_threads + 1
		end
	end
	local requested = {}
	for _, request in ipairs(raw.reviewRequests and raw.reviewRequests.nodes or {}) do
		if request.requestedReviewer and request.requestedReviewer.login then
			table.insert(requested, request.requestedReviewer.login)
		end
	end
	return {
		repo = raw.repository.nameWithOwner,
		number = raw.number,
		title = raw.title or "",
		body = raw.body or "",
		url = raw.url,
		author = raw.author and raw.author.login or "ghost",
		is_draft = raw.isDraft == true,
		head = raw.headRefName or "",
		base = raw.baseRefName or "",
		default_branch = raw.repository.defaultBranchRef and raw.repository.defaultBranchRef.name or nil,
		head_oid = raw.headRefOid or "",
		created_at = raw.createdAt or "",
		updated_at = raw.updatedAt or "",
		review_decision = raw.reviewDecision,
		mergeable = raw.mergeable,
		can_update_branch = raw.viewerCanUpdateBranch == true,
		ci = rollup and CI_STATES[rollup.state] or nil,
		open_threads = open_threads,
		reviews = reviews_of(raw.latestOpinionatedReviews and raw.latestOpinionatedReviews.nodes),
		reviewers = reviews_of(raw.latestReviews and raw.latestReviews.nodes),
		requested = requested,
		discussion = { comments = raw.comments, reviewThreads = raw.reviewThreads },
	}
end

---@param nodes table[]?
---@return PrsInboxPr[]
function M.normalize_all(nodes)
	local prs = {}
	for _, raw in ipairs(nodes or {}) do
		local pr = M.normalize(raw)
		if pr then
			table.insert(prs, pr)
		end
	end
	return prs
end

---@param a string?
---@param b string?
---@return boolean
local function same_login(a, b)
	return a ~= nil and b ~= nil and a:lower() == b:lower()
end

---Without a required review on the repo, GitHub sends no decision: read it off the reviews.
---@param pr PrsInboxPr
---@return 'APPROVED'|'CHANGES_REQUESTED'|nil
function M.decision(pr)
	if pr.review_decision == "APPROVED" or pr.review_decision == "CHANGES_REQUESTED" then
		return pr.review_decision
	end
	if pr.review_decision then
		return nil
	end
	local approved = false
	for _, review in ipairs(pr.reviews) do
		if review.state == "CHANGES_REQUESTED" then
			return "CHANGES_REQUESTED"
		end
		approved = approved or review.state == "APPROVED"
	end
	return approved and "APPROVED" or nil
end

---@param pr PrsInboxPr
---@param has_ready boolean? the `ready` section is on (default true): off, its PRs go on down the chain, to `waiting_review`
---@return string section id
local function mine_section(pr, has_ready)
	if pr.is_draft then
		return "drafts"
	end
	local decision = M.decision(pr)
	if decision == "CHANGES_REQUESTED" or pr.open_threads > 0 then
		return "to_act"
	end
	if pr.ci == "failure" then
		return "ci_failing"
	end
	if has_ready ~= false and decision == "APPROVED" and pr.ci ~= "pending" and pr.mergeable == "MERGEABLE" then
		return "ready"
	end
	return "waiting_review"
end

---@param pr PrsInboxPr
---@param viewer string
---@param was_requested boolean
---@return string? section id
local function others_section(pr, viewer, was_requested)
	local mine
	for _, review in ipairs(pr.reviews) do
		if same_login(review.login, viewer) then
			mine = review
		end
	end
	local requested = was_requested or vim.tbl_contains(vim.tbl_map(string.lower, pr.requested), viewer:lower())
	if mine and mine.state == "CHANGES_REQUESTED" then
		return (requested or mine.oid ~= pr.head_oid) and "back_to_me" or "waiting_author"
	end
	if requested and not pr.is_draft then
		return "to_review"
	end
	return nil
end

---@param a PrsInboxPr
---@param b PrsInboxPr
---@return boolean
local function oldest_first(a, b)
	if a.created_at ~= b.created_at then
		return a.created_at < b.created_at
	end
	return a.url < b.url
end

---Every section of `M.sections()` is there, empty or not. A source that did not load
---(nil) leaves its sections empty. Every section is oldest first.
---@param sources PrsInboxSources
---@param viewer string login
---@return table<string, PrsInboxPr[]>
function M.classify(sources, viewer)
	local sections = {}
	for _, section in ipairs(M.sections()) do
		sections[section.id] = section.query and vim.list_slice(sources[section.id] or {}) or {}
	end
	local seen = {}
	local function put(id, pr)
		if sections[id] then
			table.insert(sections[id], pr)
		end
		seen[pr.url] = true
	end

	for _, pr in ipairs(sources.mine or {}) do
		if same_login(pr.author, viewer) then
			put(mine_section(pr, sections.ready ~= nil), pr)
		end
	end

	local requested_urls = {}
	for _, pr in ipairs(sources.requested or {}) do
		requested_urls[pr.url] = true
	end
	local candidates = {}
	for _, list in ipairs({ sources.requested or {}, sources.reviewed or {} }) do
		for _, pr in ipairs(list) do
			if not same_login(pr.author, viewer) and not candidates[pr.url] then
				candidates[pr.url] = true
				local id = others_section(pr, viewer, requested_urls[pr.url] == true)
				if id then
					put(id, pr)
				end
			end
		end
	end

	local mentioned = {}
	for _, pr in ipairs(sources.mentions or {}) do
		mentioned[pr.url] = true
	end
	local replied = {}
	for _, list in ipairs({ sources.requested or {}, sources.reviewed or {}, sources.mentions or {} }) do
		for _, pr in ipairs(list) do
			if
				not same_login(pr.author, viewer)
				and not replied[pr.url]
				and pr.discussion
				and discussion.needs_reply(pr.discussion, viewer, mentioned[pr.url] == true)
			then
				replied[pr.url] = true
				put("waiting_reply", pr)
			end
		end
	end

	for _, pr in ipairs(sources.mentions or {}) do
		if not same_login(pr.author, viewer) and not seen[pr.url] then
			put("mentioned", pr)
		end
	end

	for _, list in pairs(sections) do
		table.sort(list, oldest_first)
	end
	return sections
end

---@param sections table<string, PrsInboxPr[]>
---@return { to_act: integer, to_review: integer, back_to_me: integer }
function M.counts(sections)
	return {
		to_act = #(sections.to_act or {}),
		to_review = #(sections.to_review or {}),
		back_to_me = #(sections.back_to_me or {}),
	}
end

---`2 to act · 4 to review`, zeros left out.
---@param sections table<string, PrsInboxPr[]>
---@return string "" when there is nothing to do
function M.summary(sections)
	local counts = M.counts(sections)
	local parts = {}
	for _, key in ipairs({ "to_act", "to_review", "back_to_me" }) do
		if counts[key] > 0 then
			table.insert(parts, string.format("%d %s", counts[key], (key:gsub("_", " "))))
		end
	end
	return table.concat(parts, " · ")
end

---@type table<string, PrsInboxPr[]>?
local last_sections

---For the statusline: what the last complete dashboard load found.
---@param sections table<string, PrsInboxPr[]>
function M.remember(sections)
	last_sections = sections
end

---`2 to act · 4 to review` from the last dashboard load. Never fetches.
---@return string "" before the first load, or when nothing needs me
function M.status()
	return M.summary(last_sections or {})
end

function M._reset()
	last_sections = nil
end

---@param data table
---@return string
local function viewer_of(data)
	return data and data.viewer and data.viewer.login or ""
end

---@param data table
---@param aliases string[]
---@return PrsInboxSources
local function sources_of(data, aliases)
	local sources = {}
	for _, alias in ipairs(aliases) do
		sources[alias] = M.normalize_all(data[alias] and data[alias].nodes)
	end
	return sources
end

---@type table<string, string[]>
local ALIASES = { mine = { "mine" }, others = { "requested", "reviewed" }, mentions = { "mentions" } }

---@class PrsInboxJob
---@field request string
---@field query string
---@field variables table<string, string>
---@field aliases string[]

---@return PrsInboxJob[] in the order they are sent: the three built-in ones, then the custom sections
local function jobs()
	local queries = M.queries(require("prs.config").options.dashboard.scope)
	local list = {}
	for _, request in ipairs({ "mine", "others", "mentions" }) do
		table.insert(list, { request = request, query = queries[request], variables = {}, aliases = ALIASES[request] })
	end
	for _, section in ipairs(M.sections()) do
		if section.query then
			table.insert(list, {
				request = section.id,
				query = M.custom_query(section.id),
				variables = { q = section.query },
				aliases = { section.id },
			})
		end
	end
	return list
end

---Starts the requests (three, and one per custom section), one after the other, each calling back
---once as soon as it lands. On a rate limit the rest is not sent: each of them calls back with a
---`skipped` error.
---@param on_request fun(request: string, sources: PrsInboxSources?, viewer: string?, err: PrsError?)
---@return fun() cancel drops the requests not sent yet
function M.fetch(on_request)
	local ratelimit = require("prs.ratelimit")
	local queue = require("prs.queue").new(1)
	local sent, cancelled = {}, false
	local all = jobs()
	for _, job in ipairs(all) do
		queue:push(function(done)
			sent[job.request] = true
			gh.graphql(job.query, job.variables, function(data, err)
				if not err then
					on_request(job.request, sources_of(data or {}, job.aliases), viewer_of(data), nil)
					return done()
				end
				on_request(job.request, nil, nil, err)
				if not cancelled and ratelimit.detect(err) then
					queue:clear()
					for _, other in ipairs(all) do
						if not sent[other.request] then
							sent[other.request] = true
							on_request(other.request, nil, nil, ratelimit.skipped())
						end
					end
				end
				done()
			end)
		end)
	end
	return function()
		cancelled = true
		queue:clear()
	end
end

---A PR opened a week ago or more, by the age the rows show.
---@param iso string
---@param now integer? Unix time, for tests
---@return boolean
function M.is_week_old(iso, now)
	local count, unit = ui.ago(iso, now):match("^(%d+)(%a+) ago$")
	return unit == "mo" or unit == "y" or (unit == "d" and tonumber(count) >= 7)
end

---`2d` for a PR opened two days ago.
---@param iso string
---@param now integer? Unix time, for tests
---@return string
function M.age(iso, now)
	return (ui.ago(iso, now):gsub(" ago$", ""))
end

return M
