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

	it("keeps Copilot's severity per comment, and the highest one per thread", function()
		local copilot = pr_api.normalize(
			raw({
				reviewThreads = {
					nodes = {
						{
							id = "C",
							path = "a",
							line = 1,
							isResolved = false,
							comments = {
								nodes = {
									{ author = { login = "copilot-pull-request-reviewer" }, body = "x", isCopilotCodeReview = true, copilotCodeReviewSeverity = "MEDIUM" },
									{ author = { login = "max" }, body = "y", isCopilotCodeReview = false },
									{ author = { login = "copilot-pull-request-reviewer" }, body = "z", isCopilotCodeReview = true, copilotCodeReviewSeverity = "HIGH" },
									{ author = { login = "copilot-pull-request-reviewer" }, body = "w", isCopilotCodeReview = true, copilotCodeReviewSeverity = "LOW" },
								},
							},
						},
						{ id = "H", path = "b", line = 1, isResolved = false, comments = { nodes = { { author = { login = "max" }, body = "h" } } } },
					},
				},
			}),
			"owner/repo"
		)
		local thread = copilot.threads[1]
		assert.equals("medium", thread.comments[1].severity)
		assert.is_nil(thread.comments[2].severity)
		assert.equals("high", thread.comments[3].severity)
		assert.equals("low", thread.comments[4].severity)
		assert.equals("high", thread.severity)
		assert.is_nil(copilot.threads[2].severity)
	end)

	it("reads draft state and missing authors", function()
		assert.is_true(pr.is_draft)
		local no_author = raw()
		no_author.author = nil
		local ghost = pr_api.normalize(no_author, "owner/repo")
		assert.equals("ghost", ghost.author)
	end)
end)

local OVERVIEW = table.concat({
	"<!-- ccr-overview-v2 -->",
	"",
	"### 🟡 Changes recommended",
	"",
	"An active finding remains.",
	"",
	"<details open>",
	"<summary><strong>2 open issues</strong></summary>",
	"",
	'- <picture><source media="(prefers-color-scheme: dark)" srcset="https://x/low-v2-dark.svg"><img src="https://x/low-v2-light.png" alt="Low severity" width="62" height="18" align="texttop"></picture> [Add a test](https://github.com/o/r/pull/1#discussion_r1) · New',
	'- <picture><img src="https://x/high-v2-light.png" alt="High severity"></picture> [Fix the bug](https://github.com/o/r/pull/1#discussion_r2) · New',
	"</details>",
	"",
	"<details>",
	"<summary><strong>What changed in this PR</strong></summary>",
	"",
	"| File | Description |",
	"| ---- | ----------- |",
	"| `src/\226\128\139api/\226\128\139a.ts` | Gates it. |",
	"</details>",
	"",
	"<sub>Review effort: Lite</sub>",
	"",
}, "\n")

describe("pr.clean_body", function()
	local body, flags = pr_api.clean_body(OVERVIEW)
	local lines = vim.split(body, "\n", { plain = true })

	it("turns the overview's HTML into readable markdown", function()
		assert.same({
			"### 🟡 Changes recommended",
			"",
			"An active finding remains.",
			"",
			"**2 open issues**",
			"",
			"- [Add a test](https://github.com/o/r/pull/1#discussion_r1) · New",
			"- [Fix the bug](https://github.com/o/r/pull/1#discussion_r2) · New",
			"",
			"**What changed in this PR**",
			"",
			"| File | Description |",
			"| ---- | ----------- |",
			"| `src/api/a.ts` | Gates it. |",
			"",
			"Review effort: Lite",
		}, lines)
	end)

	it("keeps each severity badge as a flag on its line", function()
		assert.same({ [7] = "low", [8] = "high" }, flags)
	end)

	it("leaves plain markdown, and `<` in prose, untouched", function()
		local plain = "Use `Vec<String>` here, a < b and <T>.\n\n- [link](https://x)\n\n[1]: https://example.com"
		local same, none = pr_api.clean_body(plain)
		assert.equals(plain, same)
		assert.is_nil(none)
	end)

	it("reduces a bot's HTML (Vercel) to its text and markdown links", function()
		local cleaned = pr_api.clean_body(table.concat({
			"[vc]: #iMnOC61eyJpc01vbm9yZXBvIjp0cnVl",
			"The latest updates on your projects. Learn more about [Vercel for GitHub](https://vercel.link/x).",
			"",
			"| Project | Deployment | Updated |",
			"| :--- | :----- | :----- |",
			'| <a href="https://vercel.com/p"><sup><img src="https://vercel.com/avatar" width="16" alt="" /></sup></a> [demo](https://vercel.com/p) | ![Ready](https://vercel.com/ready.svg) [Ready](https://vercel.com/d) | <relative-time datetime="2026-12-02T09:53:04.828Z">Dec 2, 2026 9:53am UTC</relative-time> |',
			"",
			'<a href="https://vercel.com/request-review"><picture><source media="x" srcset="y"><img src="z" alt="Request Review"></picture></a>',
			"",
		}, "\n"))
		assert.same({
			"The latest updates on your projects. Learn more about [Vercel for GitHub](https://vercel.link/x).",
			"",
			"| Project | Deployment | Updated |",
			"| :--- | :----- | :----- |",
			"| [demo](https://vercel.com/p) | [Ready](https://vercel.com/d) | Dec 2, 2026 9:53am UTC |",
			"",
			"[Request Review](https://vercel.com/request-review)",
		}, vim.split(cleaned, "\n", { plain = true }))
	end)

	it("is applied to review summaries", function()
		local pr = pr_api.normalize(
			raw({
				reviews = {
					nodes = {
						{ author = { login = "copilot-pull-request-reviewer" }, state = "COMMENTED", body = OVERVIEW:gsub("\n", "\r\n"), submittedAt = "2026-01-05T00:00:00Z" },
					},
				},
			}),
			"owner/repo"
		)
		local review = pr.comments[#pr.comments]
		assert.equals("### 🟡 Changes recommended", vim.split(review.body, "\n")[1])
		assert.same({ [7] = "low", [8] = "high" }, review.flags)
	end)
end)

describe("pr.fetch", function()
	local calls, restore

	after_each(function()
		restore()
		pr_api._reset_cache()
	end)

	it("asks for Copilot's severity, and retries without it where the server lacks it", function()
		local pr_json = vim.json.encode({ data = { repository = { pullRequest = raw() } } })
		calls, restore = helpers.stub_system(function(cmd)
			if table.concat(cmd, " "):find("copilotCodeReviewSeverity", 1, true) then
				return { stdout = vim.json.encode({ errors = { { message = "Field 'copilotCodeReviewSeverity' doesn't exist on type 'PullRequestReviewComment'" } } }) }
			end
			return { stdout = pr_json }
		end)
		local got
		pr_api.fetch("owner/repo", 7, function(pr, err)
			got = { pr = pr, err = err }
		end)
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.is_nil(got.err)
		assert.equals(7, got.pr.number)
		assert.equals(2, #calls)
		assert.truthy(table.concat(calls[1].cmd, " "):find("isCopilotCodeReview", 1, true))
		assert.falsy(table.concat(calls[2].cmd, " "):find("isCopilotCodeReview", 1, true))
		-- Remembered: the next fetch goes straight to the plain query.
		got = nil
		pr_api.fetch("owner/repo", 7, function(pr, err)
			got = { pr = pr, err = err }
		end)
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.equals(3, #calls)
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

	it("merges and closes with gh pr, never deleting the branch", function()
		local n = 0
		local function bump()
			n = n + 1
		end
		pr_api.merge("owner/repo", 7, "squash", bump)
		pr_api.close("owner/repo", 7, bump)
		helpers.wait_for(function()
			return n == 2
		end)
		assert.same({ "gh", "pr", "merge", "7", "-R", "owner/repo", "--squash" }, calls[1].cmd)
		assert.same({ "gh", "pr", "close", "7", "-R", "owner/repo" }, calls[2].cmd)
	end)

	it("lists the merge methods the repo allows", function()
		restore()
		local stub_calls
		stub_calls, restore = helpers.stub_system(function()
			return {
				stdout = vim.json.encode({
					data = { repository = { mergeCommitAllowed = false, squashMergeAllowed = true, rebaseMergeAllowed = true } },
				}),
			}
		end)
		local methods
		pr_api.merge_methods("owner/repo", function(got)
			methods = got
		end)
		helpers.wait_for(function()
			return methods ~= nil
		end)
		assert.same({ "squash", "rebase" }, methods)
		assert.truthy(stub_calls[1].cmd[1] == "gh")
	end)

	it("reads the Actions run and job from a check's link", function()
		local pr = pr_api.normalize(
			raw({
				commits = {
					nodes = {
						{
							commit = {
								statusCheckRollup = {
									contexts = {
										nodes = {
											{
												__typename = "CheckRun",
												name = "ci",
												status = "COMPLETED",
												conclusion = "FAILURE",
												detailsUrl = "https://github.com/owner/repo/actions/runs/123/job/456",
											},
											{ __typename = "StatusContext", context = "deploy", state = "SUCCESS", targetUrl = "https://x" },
										},
									},
								},
							},
						},
					},
				},
			}),
			"owner/repo"
		)
		assert.equals("123", pr.checks[1].run_id)
		assert.equals("456", pr.checks[1].job_id)
		assert.is_nil(pr.checks[2].run_id)
	end)

	it("fetches a failed check's failed steps, and a passing one's whole job", function()
		local done = 0
		local function bump()
			done = done + 1
		end
		pr_api.check_log("owner/repo", { state = "failure", run_id = "123", job_id = "456" }, bump)
		pr_api.check_log("owner/repo", { state = "success", run_id = "123" }, bump)
		helpers.wait_for(function()
			return done == 2
		end)
		assert.same({ "gh", "run", "view", "123", "-R", "owner/repo", "--job", "456", "--log-failed" }, calls[1].cmd)
		assert.same({ "gh", "run", "view", "123", "-R", "owner/repo", "--log" }, calls[2].cmd)
	end)

	it("re-runs only the failed jobs of a run", function()
		local ok
		pr_api.rerun_failed("owner/repo", "123", function(result)
			ok = result
		end)
		helpers.wait_for(function()
			return ok ~= nil
		end)
		assert.same({ "gh", "run", "rerun", "123", "-R", "owner/repo", "--failed" }, calls[1].cmd)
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
