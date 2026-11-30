local gh = require("prs.gh")
local pr_api = require("prs.pr")
local helpers = require("tests.helpers")

local function raw(overrides)
	return vim.tbl_extend("force", {
		id = "PR_1",
		number = 7,
		title = "T",
		body = "a\r\nb\r\n",
		url = "u",
		state = "OPEN",
		isDraft = true,
		author = { login = "max" },
		baseRefName = "main",
		headRefName = "feat",
		headRefOid = "sha",
		assignees = { nodes = { { login = "max" } } },
		labels = { nodes = { { name = "bug", color = "ff0000" } } },
		latestReviews = {
			nodes = {
				{ author = { login = "alice" }, state = "APPROVED" },
				{ author = { login = "bob" }, state = "CHANGES_REQUESTED" },
			},
		},
		reviewRequests = {
			nodes = {
				{ requestedReviewer = { __typename = "User", login = "bob" } },
				{ requestedReviewer = { __typename = "Team", slug = "core" } },
			},
		},
		reviews = {
			nodes = {
				{ author = { login = "alice" }, state = "APPROVED", body = "", submittedAt = "2026-01-03T00:00:00Z" },
				{ author = { login = "alice" }, state = "COMMENTED", body = "", submittedAt = "2026-01-01T00:00:00Z" },
			},
		},
		comments = { nodes = { { author = { login = "carl" }, body = "hi\r\n", createdAt = "2026-01-02T00:00:00Z" } } },
		commits = {
			nodes = {
				{
					commit = {
						statusCheckRollup = {
							contexts = {
								nodes = {
									{ __typename = "CheckRun", name = "ci", status = "COMPLETED", conclusion = "SUCCESS" },
									{ __typename = "CheckRun", name = "e2e", status = "IN_PROGRESS" },
									{ __typename = "CheckRun", name = "lint", status = "COMPLETED", conclusion = "TIMED_OUT" },
									{ __typename = "StatusContext", context = "deploy", state = "ERROR", targetUrl = "x" },
								},
							},
						},
					},
				},
			},
		},
		reviewThreads = {
			nodes = {
				{ id = "R", path = "b", line = 1, isResolved = true, comments = { nodes = {} } },
				{ id = "U2", path = "b", line = 5, isResolved = false, comments = { nodes = {} } },
				{ id = "U1", path = "a", line = 9, isResolved = false, comments = { nodes = { { author = { login = "x" }, body = "c", diffHunk = "@@ h" } } } },
			},
		},
	}, overrides or {})
end

describe("pr.normalize", function()
	local pr = pr_api.normalize(raw(), "owner/repo")

	it("strips CRLF from bodies", function()
		assert.equals("a\nb\n", pr.body)
		assert.equals("hi\n", pr.comments[1].body)
	end)

	it("merges reviews and requests, a re-request winning over a review", function()
		assert.same({
			{ login = "alice", state = "APPROVED" },
			{ login = "bob", state = "REQUESTED" },
			{ login = "core", state = "REQUESTED", team = true },
		}, pr.reviewers)
	end)

	it("maps check runs and statuses to four states", function()
		assert.same({ "success", "pending", "failure", "failure" }, vim.tbl_map(function(c)
			return c.state
		end, pr.checks))
	end)

	it("keeps review summaries with a verdict or a body, sorted with comments by date", function()
		assert.equals(2, #pr.comments)
		assert.equals("carl", pr.comments[1].author)
		assert.equals("APPROVED", pr.comments[2].state)
	end)

	it("sorts unresolved threads first, then by path and line", function()
		assert.same({ "U1", "U2", "R" }, vim.tbl_map(function(t)
			return t.id
		end, pr.threads))
		assert.equals("@@ h", pr.threads[1].diff_hunk)
	end)

	it("reads draft state and missing authors", function()
		assert.is_true(pr.is_draft)
		local no_author = raw()
		no_author.author = nil
		local ghost = pr_api.normalize(no_author, "owner/repo")
		assert.equals("ghost", ghost.author)
	end)
end)

describe("pr writes", function()
	local calls, restore

	before_each(function()
		calls = {}
		restore = helpers.stub(gh, {
			system = function(cmd, opts, on_exit)
				table.insert(calls, { cmd = cmd, stdin = opts.stdin })
				local result = { code = 0, stdout = "", stderr = "" }
				if on_exit then
					on_exit(result)
					return
				end
				return {
					wait = function()
						return result
					end,
				}
			end,
		})
	end)

	after_each(function()
		restore()
	end)

	it("sends the body through stdin", function()
		local ok = pr_api.update("owner/repo", 7, { title = "New", body = "Body" })
		assert.is_true(ok)
		assert.same({ "gh", "pr", "edit", "7", "-R", "owner/repo", "--title", "New", "--body-file", "-" }, calls[1].cmd)
		assert.equals("Body", calls[1].stdin)
	end)

	it("adds and removes list values in one command", function()
		local done
		pr_api.edit_list("owner/repo", 7, "reviewer", { "a", "b" }, { "c" }, function(ok)
			done = ok
		end)
		helpers.wait_for(function()
			return done ~= nil
		end)
		assert.same(
			{ "gh", "pr", "edit", "7", "-R", "owner/repo", "--add-reviewer", "a,b", "--remove-reviewer", "c" },
			calls[1].cmd
		)
	end)

	it("toggles draft with gh pr ready", function()
		local n = 0
		pr_api.set_draft("owner/repo", 7, true, function()
			n = n + 1
		end)
		pr_api.set_draft("owner/repo", 7, false, function()
			n = n + 1
		end)
		helpers.wait_for(function()
			return n == 2
		end)
		assert.same({ "gh", "pr", "ready", "7", "-R", "owner/repo", "--undo" }, calls[1].cmd)
		assert.same({ "gh", "pr", "ready", "7", "-R", "owner/repo" }, calls[2].cmd)
	end)

	it("reports gh's stderr as the error", function()
		restore()
		restore = helpers.stub(gh, {
			system = function()
				return {
					wait = function()
						return { code = 1, stdout = "", stderr = "GraphQL: not allowed\n" }
					end,
				}
			end,
		})
		local ok, err = pr_api.update("owner/repo", 7, { title = "x" })
		assert.is_false(ok)
		assert.equals("GraphQL: not allowed", err.message)
	end)
end)
