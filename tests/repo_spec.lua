local helpers = require("tests.helpers")
local repo_api = require("prs.repo")

local RAW = vim.json.encode({
	{
		number = 3,
		title = "Draft thing",
		author = { login = "max" },
		isDraft = true,
		state = "OPEN",
		headRefName = "draft-thing",
		baseRefName = "main",
		updatedAt = "2026-01-01T00:00:00Z",
		reviewDecision = "",
		labels = { { name = "wip" } },
		url = "u3",
	},
	{
		number = 2,
		title = "Ready thing",
		author = { login = "alice" },
		isDraft = false,
		state = "OPEN",
		headRefName = "ready-thing",
		baseRefName = "main",
		updatedAt = "2026-01-01T00:00:00Z",
		reviewDecision = "APPROVED",
		labels = {},
		url = "u2",
	},
})

describe("repo.list", function()
	local calls, restore

	before_each(function()
		calls, restore = helpers.stub_system(function()
			return { stdout = RAW }
		end)
	end)

	after_each(function()
		restore()
	end)

	local function run(config, opts)
		local items
		repo_api.list(config, vim.tbl_extend("force", { repo = "o/r", limit = 50 }, opts or {}), function(result)
			items = result
		end)
		helpers.wait_for(function()
			return items ~= nil
		end)
		return items, table.concat(calls[#calls].cmd, " ")
	end

	it("passes state, search and author through", function()
		local _, cmd = run({ name = "x", state = "open", search = "review-requested:@me", author = "@me" })
		assert.equals(
			"gh pr list -R o/r --json number,title,author,isDraft,state,headRefName,baseRefName,updatedAt,reviewDecision,labels,url --limit 50 --state open --search review-requested:@me --author @me",
			cmd
		)
	end)

	it("resolves @branch to the current branch", function()
		local _, cmd = run({ name = "x", head = "@branch" }, { branch = "feat" })
		assert.matches("%-%-head feat$", cmd)
	end)

	it("normalizes items, an empty review decision as none", function()
		local items = run({ name = "x" })
		assert.equals(2, #items)
		assert.equals("max", items[1].author)
		assert.is_true(items[1].is_draft)
		assert.same({ "wip" }, items[1].labels)
		assert.is_nil(items[1].review_decision)
		assert.equals("APPROVED", items[2].review_decision)
	end)

	it("hides drafts when draft = false", function()
		local items = run({ name = "x", draft = false })
		assert.same({ 2 }, vim.tbl_map(function(i)
			return i.number
		end, items))
	end)
end)

describe("repo runs and settings", function()
	local calls, restore

	before_each(function()
		calls, restore = helpers.stub_system(function()
			return {}
		end)
	end)

	after_each(function()
		restore()
	end)

	it("lists the merge methods the repo allows", function()
		local stub_calls
		stub_calls, restore = helpers.stub_system(function()
			return {
				stdout = vim.json.encode({
					data = { repository = { mergeCommitAllowed = false, squashMergeAllowed = true, rebaseMergeAllowed = true } },
				}),
			}
		end)
		local methods
		repo_api.merge_methods("owner/repo", function(got)
			methods = got
		end)
		helpers.wait_for(function()
			return methods ~= nil
		end)
		assert.same({ "squash", "rebase" }, methods)
		assert.truthy(stub_calls[1].cmd[1] == "gh")
	end)

	it("fetches a failed check's failed steps, and a passing one's whole job", function()
		local done = 0
		local function bump()
			done = done + 1
		end
		repo_api.check_log("owner/repo", { state = "failure", run_id = "123", job_id = "456" }, bump)
		repo_api.check_log("owner/repo", { state = "success", run_id = "123" }, bump)
		helpers.wait_for(function()
			return done == 2
		end)
		assert.same({ "gh", "run", "view", "123", "-R", "owner/repo", "--job", "456", "--log-failed" }, calls[1].cmd)
		assert.same({ "gh", "run", "view", "123", "-R", "owner/repo", "--log" }, calls[2].cmd)
	end)

	it("re-runs only the failed jobs of a run", function()
		local ok
		repo_api.rerun_failed("owner/repo", "123", function(result)
			ok = result
		end)
		helpers.wait_for(function()
			return ok ~= nil
		end)
		assert.same({ "gh", "run", "rerun", "123", "-R", "owner/repo", "--failed" }, calls[1].cmd)
	end)
end)
