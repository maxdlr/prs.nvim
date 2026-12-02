local gh = require("prs.gh")

local M = {}

---@alias PrsMergeMethod 'merge'|'squash'|'rebase'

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

---Scoped to the repo: a GitHub-wide user search is slow and noisy in large orgs.
---@param callback fun(logins: string[]?, err: PrsError?)
function M.assignable_users(repo, callback)
	cached("users:" .. repo, function(done)
		gh.api_lines(string.format("repos/%s/assignees?per_page=100", repo), ".[].login", done)
	end, callback)
end

---@param callback fun(labels: { name: string, color: string }[]?, err: PrsError?)
function M.labels(repo, callback)
	cached("labels:" .. repo, function(done)
		gh.json({ "label", "list", "-R", repo, "--limit", "500", "--json", "name,color" }, nil, done)
	end, callback)
end

---Not cached: branches come and go during a session.
---@param callback fun(branches: string[]?, err: PrsError?)
function M.branches(repo, callback)
	gh.api_lines(string.format("repos/%s/branches?per_page=100", repo), ".[].name", callback)
end

local MERGE_METHODS_QUERY = [[
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) { mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed }
}
]]

---In the order merge, squash, rebase. Not cached: repo settings can change mid-session.
---@param callback fun(methods: PrsMergeMethod[]?, err: PrsError?)
function M.merge_methods(repo, callback)
	local owner, name = gh.split_repo(repo)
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
		for method, allowed in pairs({
			merge = settings.mergeCommitAllowed,
			squash = settings.squashMergeAllowed,
			rebase = settings.rebaseMergeAllowed,
		}) do
			if allowed then
				table.insert(methods, method)
			end
		end
		local order = { merge = 1, squash = 2, rebase = 3 }
		table.sort(methods, function(a, b)
			return order[a] < order[b]
		end)
		callback(methods, nil)
	end)
end

---The failed steps only when the check failed, the whole job otherwise.
---@param check PrsCheck with a `run_id`
---@param callback fun(log: string?, err: PrsError?)
function M.check_log(repo, check, callback)
	local args = { "run", "view", check.run_id, "-R", repo }
	if check.job_id then
		vim.list_extend(args, { "--job", check.job_id })
	end
	table.insert(args, check.state == "failure" and "--log-failed" or "--log")
	gh.run(args, nil, callback)
end

---Jobs that passed are kept.
function M.rerun_failed(repo, run_id, callback)
	gh.run({ "run", "rerun", run_id, "-R", repo, "--failed" }, nil, gh.ok(callback))
end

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
		vim.list_extend(args, { "--head", list.head == "@branch" and opts.branch or list.head })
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
					author = (raw.author and raw.author.login) or "ghost",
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

function M._reset_cache()
	cache = {}
end

return M
