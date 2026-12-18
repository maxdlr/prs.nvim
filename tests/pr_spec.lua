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
		comments = {
			nodes = {
				{ id = "IC_1", viewerDidAuthor = true, author = { login = "carl" }, body = "hi\r\n", createdAt = "2026-01-02T00:00:00Z" },
			},
		},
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

	it("types each comment, marks the viewer's, and keeps the body as written", function()
		local carl = pr.comments[1]
		assert.same({ "IC_1", "issue", true }, { carl.id, carl.type, carl.mine })
		assert.equals("review", pr.comments[2].type)
		assert.is_false(pr.comments[2].mine)
		assert.equals("review_comment", pr.threads[1].comments[1].type)

		local html = pr_api.normalize(
			raw({ comments = { nodes = { { id = "IC_2", author = { login = "bot" }, body = '<img alt="ok" src="x"> done' } } } }),
			"owner/repo"
		)
		local comment = html.comments[1]
		assert.equals("ok done", comment.body)
		assert.equals('<img alt="ok" src="x"> done', comment.raw_body)
	end)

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

	it("is applied to review summaries", function()
		local pr = pr_api.normalize(
			raw({
				reviews = {
					nodes = {
						{ author = { login = "copilot-pull-request-reviewer" }, state = "COMMENTED", body = table.concat({ "<!-- ccr-overview-v2 -->", "### Changes", "", '- <picture><img alt="High severity"></picture> [Fix](https://x) · New' }, "\r\n"), submittedAt = "2026-01-05T00:00:00Z" },
					},
				},
			}),
			"owner/repo"
		)
		local review = pr.comments[#pr.comments]
		assert.equals("### Changes\n\n- [Fix](https://x) · New", review.body)
		assert.same({ [3] = "high" }, review.flags)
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

describe("pr.request_review", function()
	it("asks GitHub to request the review again", function()
		local calls, restore = helpers.stub_system(function()
			return { stdout = "{}" }
		end)
		local result
		pr_api.request_review("owner/repo", 7, "alice", function(ok)
			result = ok
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		restore()
		assert.is_true(result)
		assert.same(
			{ "gh", "api", "--method", "POST", "repos/owner/repo/pulls/7/requested_reviewers", "-f", "reviewers[]=alice" },
			calls[1].cmd
		)
	end)
end)

describe("pr.edit_comment", function()
	local calls, restore

	after_each(function()
		restore()
	end)

	local function edit(comment_type, mutation, input, payload)
		calls, restore = helpers.stub_system(function()
			return { stdout = vim.json.encode({ data = { [mutation] = { [payload] = { id = "X" } } } }) }
		end)
		local result
		pr_api.edit_comment({ id = "X", type = comment_type }, "new text", function(ok, err)
			result = { ok = ok, err = err }
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		local cmd = table.concat(calls[1].cmd, " ")
		assert.is_true(result.ok, vim.inspect(result.err))
		assert.truthy(cmd:find(string.format("%s(input: { %s: $id, body: $body })", mutation, input), 1, true), cmd)
		assert.matches("%-f id=X", cmd)
		assert.matches("%-f body=new text", cmd)
	end

	it("uses the mutation of each comment type", function()
		edit("issue", "updateIssueComment", "id", "issueComment")
		restore()
		edit("review", "updatePullRequestReview", "pullRequestReviewId", "pullRequestReview")
		restore()
		edit("review_comment", "updatePullRequestReviewComment", "pullRequestReviewCommentId", "pullRequestReviewComment")
	end)

	it("reports GitHub's refusal", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = '{"data":null,"errors":[{"message":"Resource not accessible by integration"}]}' }
		end)
		local result
		pr_api.edit_comment({ id = "X", type = "issue" }, "t", function(ok, err)
			result = { ok = ok, err = err }
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		assert.is_false(result.ok)
		assert.equals("Resource not accessible by integration", result.err.message)
	end)
end)

describe("pr.reply_to_thread", function()
	local calls, restore

	after_each(function()
		restore()
	end)

	local function run(stdout)
		calls, restore = helpers.stub_system(function()
			return { stdout = stdout }
		end)
		local result
		pr_api.reply_to_thread("PRRT_1", "Fixed, thanks", function(ok, err)
			result = { ok = ok, err = err }
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		return result, table.concat(calls[1].cmd, " ")
	end

	it("replies in the thread with addPullRequestReviewThreadReply", function()
		local result, cmd = run('{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"C1"}}}}')
		assert.is_true(result.ok)
		assert.matches("addPullRequestReviewThreadReply%(input: { pullRequestReviewThreadId: %$thread, body: %$body }%)", cmd)
		assert.matches("%-f thread=PRRT_1", cmd)
		assert.matches("%-f body=Fixed, thanks", cmd)
	end)

	it("reports GitHub's refusal", function()
		local result = run('{"data":null,"errors":[{"message":"Resource not accessible by integration"}]}')
		assert.is_false(result.ok)
		assert.equals("Resource not accessible by integration", result.err.message)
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

	it("posts a conversation comment with its body through stdin", function()
		local done
		pr_api.comment("owner/repo", 7, "> quoted\n\nanswer", function(ok)
			done = ok
		end)
		helpers.wait_for(function()
			return done ~= nil
		end)
		assert.same({ "gh", "pr", "comment", "7", "-R", "owner/repo", "--body-file", "-" }, calls[1].cmd)
		assert.equals("> quoted\n\nanswer", calls[1].stdin)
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

describe("prs.pr merge_async", function()
	local calls, restore, restore_notify, answers, timers, ensure
	local base = "repos/owner/repo/pulls/7/merge-async"

	before_each(function()
		helpers.setup()
		answers, timers = {}, { started = 0, closed = 0 }
		calls, restore = helpers.stub_system(function(cmd)
			local answer = table.remove(answers, 1)
			return answer or {}
		end)
		pr_api.POLL_MS = { 5, 5 }
		pr_api.POLL_TIMEOUT_MS = 100
		local new_timer = vim.uv.new_timer
		ensure = helpers.stub(vim.uv, {
			new_timer = function()
				local timer = new_timer()
				local close = timer.close
				timers.started = timers.started + 1
				return setmetatable({
					close = function()
						timers.closed = timers.closed + 1
						return close(timer)
					end,
				}, {
					__index = function(_, name)
						return function(_, ...)
							return timer[name](timer, ...)
						end
					end,
				})
			end,
		})
		local _
		_, restore_notify = helpers.capture_notifications()
	end)

	after_each(function()
		restore()
		ensure()
		restore_notify()
		pr_api.POLL_MS = { 2000, 4000, 8000, 16000, 30000 }
		pr_api.POLL_TIMEOUT_MS = 180000
	end)

	local function run()
		local got
		pr_api.merge_async("owner/repo", 7, "squash", "abc", function(result, err)
			got = { result = result, err = err }
		end)
		helpers.wait_for(function()
			return got ~= nil
		end)
		return got
	end

	local function json(tbl)
		return { stdout = vim.json.encode(tbl) }
	end

	it("sends sha and merge_method on stdin to the merge-async endpoint with the stacks version", function()
		answers = { json({ status = "merged", details = { message = "ok" } }) }
		local got = run()
		assert.equals("merged", got.result.status)
		local cmd = table.concat(calls[1].cmd, " ")
		assert.matches("%-X PUT", cmd)
		assert.matches("X%-GitHub%-Api%-Version: 2026%-03%-10", cmd)
		assert.matches(base, cmd, 1, true)
		assert.same({ merge_method = "squash", sha = "abc" }, vim.json.decode(calls[1].opts.stdin))
	end)

	it("polls a 202 until merged, then stops its timers", function()
		answers = {
			json({ status = "pending", details = { uuid = "u1" } }),
			json({ status = "pending", details = { uuid = "u1" } }),
			json({ status = "merged", details = { message = "done", sha = "m" } }),
		}
		local got = run()
		assert.equals("merged", got.result.status)
		assert.equals(3, #calls)
		assert.equals(base .. "/u1", calls[2].cmd[#calls[2].cmd])
		assert.is_true(timers.started >= 2)
		assert.equals(timers.started, timers.closed)
	end)

	it("passes on enqueued and failed with GitHub's message", function()
		answers = { json({ status = "enqueued", details = { message = "queued" } }) }
		assert.equals("enqueued", run().result.status)
		answers = { json({ status = "failed", details = { message = "conflict" } }) }
		local got = run()
		assert.equals("failed", got.result.status)
		assert.equals("conflict", got.result.message)
	end)

	it("attaches to the pending request on a 409", function()
		answers = {
			{ code = 1, stderr = "gh: Conflict (HTTP 409)", stdout = vim.json.encode({ status = "pending", details = { uuid = "u9" } }) },
			json({ status = "merged", details = {} }),
		}
		local got = run()
		assert.equals("merged", got.result.status)
		assert.equals(base .. "/u9", calls[2].cmd[#calls[2].cmd])
	end)

	it("reports a 400 as an error", function()
		answers = { { code = 1, stderr = "Pull request is closed (HTTP 400)", stdout = "{}" } }
		local got = run()
		assert.matches("HTTP 400", got.err.message)
		assert.equals(1, #calls)
	end)

	it("gives up after the timeout and closes every timer", function()
		for _ = 1, 30 do
			table.insert(answers, json({ status = "pending", details = { uuid = "u1" } }))
		end
		local got = run()
		assert.matches("still pending", got.err.message)
		assert.equals(timers.started, timers.closed)
	end)

	it("never blocks: gh is called with a callback only", function()
		answers = { json({ status = "merged", details = {} }) }
		local waited = false
		local system = require("prs.gh").system
		local undo = helpers.stub(require("prs.gh"), {
			system = function(cmd, opts, on_exit)
				waited = waited or on_exit == nil
				return system(cmd, opts, on_exit)
			end,
		})
		run()
		undo()
		assert.is_false(waited)
	end)
end)
