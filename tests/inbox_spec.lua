local helpers = require("tests.helpers")
local inbox = require("prs.inbox")

local ME = "maxdlr"

---A PullRequest node as `gh api graphql` returns it, round-tripped through JSON.
---@param overrides table?
---@return table
local function node(overrides)
	local number = (overrides and overrides.number) or 1
	local raw = vim.tbl_extend("force", {
		number = number,
		title = "Fix login",
		url = "https://github.com/acme/api/pull/" .. number,
		isDraft = false,
		createdAt = "2026-12-01T10:00:00Z",
		updatedAt = "2026-12-02T10:00:00Z",
		reviewDecision = vim.NIL,
		mergeable = "MERGEABLE",
		headRefName = "fix-login",
		headRefOid = "head2",
		author = { login = ME },
		repository = { nameWithOwner = "acme/api" },
		reviewThreads = { nodes = {} },
		commits = { nodes = { { commit = { statusCheckRollup = vim.NIL } } } },
		latestOpinionatedReviews = { nodes = {} },
		latestReviews = { nodes = {} },
		reviewRequests = { nodes = {} },
	}, overrides or {})
	return vim.json.decode(vim.json.encode(raw), { luanil = { object = true, array = true } })
end

---@param state string
---@return table
local function rollup(state)
	return { nodes = { { commit = { statusCheckRollup = { state = state } } } } }
end

---@param login string
---@param state string
---@param oid string?
---@return table
local function review(login, state, oid)
	return { author = { login = login }, state = state, commit = { oid = oid or "head1" } }
end

---@param raw table
---@return PrsInboxPr
local function pr(raw)
	return assert(inbox.normalize(raw))
end

---@param mine table
---@return string? id
local function mine_section(mine)
	local sections = inbox.classify({ mine = { pr(mine) } }, ME)
	for _, section in ipairs(inbox.SECTIONS) do
		if #sections[section.id] == 1 then
			return section.id
		end
	end
end

---@param raw table
---@param source 'requested'|'reviewed'
---@return string? id
local function others_section(raw, source)
	local sections = inbox.classify({ [source] = { pr(raw) } }, ME)
	for _, section in ipairs(inbox.SECTIONS) do
		if #sections[section.id] == 1 then
			return section.id
		end
	end
end

describe("inbox.normalize", function()
	it("reads the description, for the Airtable links and the linked PRs", function()
		assert.equals("See x", pr(node({ body = "See x" })).body)
		assert.equals("", pr(node()).body)
		for _, has_airtable in ipairs({ true, false }) do
			local restore = helpers.stub(require("prs.airtable"), {
				api = function()
					return has_airtable and {} or nil
				end,
			})
			for _, query in pairs(inbox.queries({})) do
				assert.is_truthy(query:find("number title body url", 1, true))
			end
			assert.is_truthy(inbox.custom_query("custom_1"):find("number title body url", 1, true))
			restore()
		end
	end)

	it("reads the default branch of the repo, asked in the same query", function()
		local raw = node({ repository = { nameWithOwner = "acme/api", defaultBranchRef = { name = "develop" } } })
		assert.equals("develop", pr(raw).default_branch)
		assert.is_nil(pr(node()).default_branch)
		assert.is_truthy(inbox.custom_query("custom_1"):find("defaultBranchRef", 1, true))
	end)

	it("reads the base branch, which the queries ask for", function()
		assert.equals("main", pr(node({ baseRefName = "main" })).base)
		assert.equals("", pr(node()).base)
		for _, query in pairs(inbox.queries({})) do
			assert.is_truthy(query:find("baseRefName", 1, true))
		end
		assert.is_truthy(inbox.custom_query("custom_1"):find("baseRefName", 1, true))
	end)

	it("reads the fields of a search node", function()
		local normalized = pr(node({
			number = 12,
			isDraft = true,
			reviewDecision = "APPROVED",
			commits = rollup("FAILURE"),
			latestOpinionatedReviews = { nodes = { review("alice", "APPROVED", "abc") } },
			reviewRequests = { nodes = { { requestedReviewer = { login = "bob" } } } },
		}))
		assert.equals("acme/api", normalized.repo)
		assert.equals(12, normalized.number)
		assert.is_true(normalized.is_draft)
		assert.equals("fix-login", normalized.head)
		assert.equals("failure", normalized.ci)
		assert.equals("APPROVED", normalized.review_decision)
		assert.same({ { login = "alice", state = "APPROVED", oid = "abc" } }, normalized.reviews)
		assert.same({ "bob" }, normalized.requested)
	end)

	it("maps the check rollup states, and none when the PR has no checks", function()
		assert.equals("success", pr(node({ commits = rollup("SUCCESS") })).ci)
		assert.equals("failure", pr(node({ commits = rollup("ERROR") })).ci)
		assert.equals("pending", pr(node({ commits = rollup("EXPECTED") })).ci)
		assert.is_nil(pr(node()).ci)
	end)

	it("counts the unresolved threads only", function()
		local normalized = pr(node({
			reviewThreads = { nodes = { { isResolved = false }, { isResolved = true }, { isResolved = false } } },
		}))
		assert.equals(2, normalized.open_threads)
	end)

	it("skips a team in the review requests, which has no login", function()
		local normalized = pr(node({
			reviewRequests = { nodes = { { requestedReviewer = {} }, { requestedReviewer = { login = "bob" } } } },
		}))
		assert.same({ "bob" }, normalized.requested)
	end)

	it("falls back to ghost for a deleted author, and drops nodes that aren't PRs", function()
		local raw = node()
		raw.author = nil
		assert.equals("ghost", pr(raw).author)
		assert.same({}, inbox.normalize_all({ {}, vim.empty_dict() }))
	end)
end)

describe("inbox.classify: my PRs", function()
	it("puts drafts first, whatever else they are", function()
		assert.equals(
			"drafts",
			mine_section(node({ isDraft = true, commits = rollup("FAILURE"), reviewDecision = "CHANGES_REQUESTED" }))
		)
	end)

	it("puts changes requested in To act", function()
		assert.equals("to_act", mine_section(node({ reviewDecision = "CHANGES_REQUESTED" })))
	end)

	it("puts unresolved threads in To act, even when approved", function()
		assert.equals(
			"to_act",
			mine_section(node({ reviewDecision = "APPROVED", reviewThreads = { nodes = { { isResolved = false } } } }))
		)
	end)

	it("keeps To act ahead of CI failing", function()
		assert.equals(
			"to_act",
			mine_section(node({ reviewDecision = "CHANGES_REQUESTED", commits = rollup("FAILURE") }))
		)
	end)

	it("puts a failing CI in CI failing", function()
		assert.equals("ci_failing", mine_section(node({ commits = rollup("FAILURE") })))
		assert.equals("ci_failing", mine_section(node({ commits = rollup("FAILURE"), reviewDecision = "APPROVED" })))
	end)

	it("puts an approved, green, mergeable PR in Ready to merge", function()
		assert.equals("ready", mine_section(node({ reviewDecision = "APPROVED", commits = rollup("SUCCESS") })))
	end)

	it("treats a PR with no checks as green", function()
		assert.equals("ready", mine_section(node({ reviewDecision = "APPROVED" })))
	end)

	it("keeps an approved PR waiting while CI runs or when it can't merge", function()
		assert.equals(
			"waiting_review",
			mine_section(node({ reviewDecision = "APPROVED", commits = rollup("PENDING") }))
		)
		assert.equals("waiting_review", mine_section(node({ reviewDecision = "APPROVED", mergeable = "CONFLICTING" })))
		assert.equals("waiting_review", mine_section(node({ reviewDecision = "APPROVED", mergeable = "UNKNOWN" })))
	end)

	it("puts an open, non-draft, unapproved PR in Waiting review", function()
		assert.equals("waiting_review", mine_section(node({ reviewDecision = "REVIEW_REQUIRED" })))
		assert.equals("waiting_review", mine_section(node()))
	end)

	it("reads the decision off the reviews when the repo requires none", function()
		local approved = node({ latestOpinionatedReviews = { nodes = { review("alice", "APPROVED") } } })
		assert.equals("ready", mine_section(approved))
		local changes = node({
			latestOpinionatedReviews = { nodes = { review("alice", "APPROVED"), review("bob", "CHANGES_REQUESTED") } },
		})
		assert.equals("to_act", mine_section(changes))
	end)

	it("does not read the reviews when GitHub says a review is still required", function()
		local raw = node({
			reviewDecision = "REVIEW_REQUIRED",
			latestOpinionatedReviews = { nodes = { review("alice", "APPROVED") } },
		})
		assert.equals("waiting_review", mine_section(raw))
	end)

	it("ignores PRs of others in the mine source", function()
		local sections = inbox.classify({ mine = { pr(node({ author = { login = "alice" } })) } }, ME)
		assert.same({}, sections.waiting_review)
	end)
end)

describe("inbox.classify: the PRs of others", function()
	local function requested(raw)
		raw = raw or {}
		raw.author = raw.author or { login = "alice" }
		return raw
	end

	it("puts a PR that asks for my review in Review requested", function()
		assert.equals("to_review", others_section(node(requested()), "requested"))
	end)

	it("leaves drafts out of Review requested", function()
		assert.is_nil(others_section(node(requested({ isDraft = true })), "requested"))
	end)

	it("leaves out a PR I reviewed and was not asked about again", function()
		local raw = node(requested({ latestOpinionatedReviews = { nodes = { review(ME, "APPROVED") } } }))
		assert.is_nil(others_section(raw, "reviewed"))
	end)

	it("puts a PR I asked changes on, with no new commit, in Waiting author", function()
		local raw = node(requested({
			headRefOid = "head1",
			latestOpinionatedReviews = { nodes = { review(ME, "CHANGES_REQUESTED", "head1") } },
		}))
		assert.equals("waiting_author", others_section(raw, "reviewed"))
	end)

	it("moves it to Back to me when the author pushed after my review", function()
		local raw = node(requested({
			headRefOid = "head2",
			latestOpinionatedReviews = { nodes = { review(ME, "CHANGES_REQUESTED", "head1") } },
		}))
		assert.equals("back_to_me", others_section(raw, "reviewed"))
	end)

	it("moves it to Back to me when the author re-requested me, without a push", function()
		local raw = node(requested({
			headRefOid = "head1",
			latestOpinionatedReviews = { nodes = { review(ME, "CHANGES_REQUESTED", "head1") } },
		}))
		assert.equals("back_to_me", others_section(raw, "requested"))
	end)

	it("sees a re-request in the PR's own review requests", function()
		local raw = node(requested({
			headRefOid = "head1",
			latestOpinionatedReviews = { nodes = { review(ME, "CHANGES_REQUESTED", "head1") } },
			reviewRequests = { nodes = { { requestedReviewer = { login = "MaxDLR" } } } },
		}))
		assert.equals("back_to_me", others_section(raw, "reviewed"))
	end)

	it("keeps drafts in Waiting author", function()
		local raw = node(requested({
			isDraft = true,
			headRefOid = "head1",
			latestOpinionatedReviews = { nodes = { review(ME, "CHANGES_REQUESTED", "head1") } },
		}))
		assert.equals("waiting_author", others_section(raw, "reviewed"))
	end)

	it("takes only my review when others reviewed too", function()
		local raw = node(requested({
			headRefOid = "head1",
			latestOpinionatedReviews = {
				nodes = { review("bob", "CHANGES_REQUESTED", "old"), review(ME, "APPROVED", "head1") },
			},
		}))
		assert.is_nil(others_section(raw, "reviewed"))
	end)

	it("lists a PR once when both searches return it", function()
		local raw = pr(node(requested()))
		local sections = inbox.classify({ requested = { raw }, reviewed = { raw } }, ME)
		assert.equals(1, #sections.to_review)
	end)

	it("never lists my own PRs as someone else's", function()
		local sections = inbox.classify({ requested = { pr(node()) }, mentions = { pr(node()) } }, ME)
		assert.same({}, sections.to_review)
		assert.same({}, sections.mentioned)
	end)
end)

describe("inbox.classify: mentions", function()
	it("lists a mention that no other section holds", function()
		local mention = pr(node({ number = 5, author = { login = "alice" } }))
		local sections = inbox.classify({ mentions = { mention } }, ME)
		assert.equals(1, #sections.mentioned)
	end)

	it("leaves out a mention already in another section", function()
		local asked = pr(node({ number = 5, author = { login = "alice" } }))
		local sections = inbox.classify({ requested = { asked }, mentions = { asked } }, ME)
		assert.equals(1, #sections.to_review)
		assert.same({}, sections.mentioned)
	end)

	it("still lists a mention when the other sources failed to load", function()
		local sections = inbox.classify({ mentions = { pr(node({ author = { login = "alice" } })) } }, ME)
		assert.equals(1, #sections.mentioned)
	end)
end)

describe("inbox.classify: order", function()
	it("lists the oldest PR first, and every section even when empty", function()
		local newer = pr(node({ number = 2, createdAt = "2026-12-05T00:00:00Z" }))
		local older = pr(node({ number = 3, createdAt = "2026-12-01T00:00:00Z" }))
		local sections = inbox.classify({ mine = { newer, older } }, ME)
		assert.same(
			{ 3, 2 },
			vim.tbl_map(function(p)
				return p.number
			end, sections.waiting_review)
		)
		for _, section in ipairs(inbox.SECTIONS) do
			assert.is_table(sections[section.id])
		end
	end)
end)

describe("inbox.summary", function()
	it("counts what needs me, leaving zeros out", function()
		local sections = { to_act = { 1, 2 }, to_review = { 1 }, back_to_me = {} }
		assert.equals("2 to act · 1 to review", inbox.summary(sections))
		assert.same({ to_act = 2, to_review = 1, back_to_me = 0 }, inbox.counts(sections))
	end)

	it("says back to me with a space", function()
		assert.equals("3 back to me", inbox.summary({ back_to_me = { 1, 2, 3 } }))
	end)

	it("is empty when nothing needs me", function()
		assert.equals("", inbox.summary({}))
	end)
end)

describe("inbox.age", function()
	it("drops the ago", function()
		assert.equals("2d", inbox.age("2026-12-01T00:00:00Z", os.time({ year = 2026, month = 12, day = 3, hour = 12 })))
	end)
end)

describe("inbox.fetch", function()
	---@param extra table
	---@return string
	local function viewer_data(extra)
		return vim.json.encode({ data = vim.tbl_extend("force", { viewer = { login = ME } }, extra) })
	end

	it("sends three read-only queries, with @me and no mutation", function()
		local calls, restore = helpers.stub_system(function()
			return { stdout = viewer_data({}) }
		end)
		local requests = {}
		inbox.fetch(function(request)
			table.insert(requests, request)
		end)
		helpers.wait_for(function()
			return #requests == 3
		end)
		restore()
		table.sort(requests)
		assert.same({ "mentions", "mine", "others" }, requests)
		assert.equals(3, #calls)
		for _, command in ipairs(helpers.commands(calls)) do
			assert.is_truthy(command:find("api graphql", 1, true))
			assert.is_truthy(command:find("@me", 1, true))
			assert.is_nil(command:find("mutation", 1, true))
		end
	end)

	it("reads the search aliases of each request and the viewer", function()
		local _, restore = helpers.stub_system(function(cmd)
			local query = table.concat(cmd, " ")
			if query:find("requested: search", 1, true) then
				return {
					stdout = viewer_data({
						requested = { nodes = { node({ number = 8, author = { login = "alice" } }) } },
						reviewed = { nodes = {} },
					}),
				}
			end
			return { stdout = viewer_data({ mine = { nodes = {} }, mentions = { nodes = {} } }) }
		end)
		local got = {}
		inbox.fetch(function(request, sources, viewer, err)
			got[request] = { sources = sources, viewer = viewer, err = err }
		end)
		helpers.wait_for(function()
			return got.others and got.mine and got.mentions
		end)
		restore()
		assert.equals(ME, got.others.viewer)
		assert.equals(8, got.others.sources.requested[1].number)
		assert.same({}, got.others.sources.reviewed)
		assert.same({}, got.mine.sources.mine)
	end)

	it("reports a failed request alone", function()
		local _, restore = helpers.stub_system(function(cmd)
			if table.concat(cmd, " "):find("mentions: search", 1, true) then
				return { code = 1, stderr = "boom" }
			end
			return {
				stdout = viewer_data({ mine = { nodes = {} }, requested = { nodes = {} }, reviewed = { nodes = {} } }),
			}
		end)
		local got = {}
		inbox.fetch(function(request, sources, _, err)
			got[request] = { sources = sources, err = err }
		end)
		helpers.wait_for(function()
			return got.others and got.mine and got.mentions
		end)
		restore()
		assert.equals("boom", got.mentions.err.message)
		assert.is_nil(got.mentions.sources)
		assert.is_nil(got.mine.err)
		assert.is_nil(got.others.err)
	end)

	describe("scope", function()
		it("searches all of GitHub without a scope", function()
			assert.are.equal("", inbox.scope_terms(nil))
			assert.is_nil(inbox.queries(nil).mine:find("org:", 1, true))
		end)

		it("limits every search to the orgs and repos of the scope", function()
			local scope = { orgs = { "betakorn", "acme" }, repos = { "maxdlr/prs.nvim" } }
			assert.are.equal("org:betakorn org:acme repo:maxdlr/prs.nvim", inbox.scope_terms(scope))
			for name, query in pairs(inbox.queries(scope)) do
				assert.is_truthy(query:find("org:betakorn org:acme repo:maxdlr/prs.nvim", 1, true), name)
			end
		end)

		it("reads the scope from the config, dropping names that are not GitHub names", function()
			local config = require("prs.config")
			local warned = 0
			local notify = vim.notify
			vim.notify = function()
				warned = warned + 1
			end
			config.setup({ dashboard = { scope = { orgs = { "betakorn", 'x" or y' }, repos = { "bad" } } } })
			vim.notify = notify
			assert.are.same({ orgs = { "betakorn" }, repos = {} }, config.options.dashboard.scope)
			assert.are.equal(2, warned)
			config.setup({})
			assert.are.same({ orgs = {}, repos = {} }, config.options.dashboard.scope)
		end)
	end)
end)

describe("custom sections", function()
	local config = require("prs.config")
	local query = 'is:pr (repo:a/b OR repo:c/d) "quoted" -assignee:@me'
	local team = { title = "Team PRs", query = query, column = "others", group = "wait" }

	before_each(function()
		config.setup({ dashboard = { sections = { team } } })
	end)

	after_each(function()
		config.setup({})
	end)

	it("groups every built-in section, the others' To do ones side by side", function()
		local groups = {}
		for _, section in ipairs(inbox.SECTIONS) do
			groups[section.id] = section.column .. "/" .. section.group
		end
		assert.equals("mine/act", groups.to_act)
		assert.equals("mine/wait", groups.waiting_review)
		assert.equals("mine/rest", groups.drafts)
		assert.equals("others/act", groups.to_review)
		assert.equals("others/act", groups.back_to_me)
		assert.equals("others/wait", groups.waiting_author)
		assert.equals("others/rest", groups.mentioned)
	end)

	it("puts them after the built-in sections of their column and group, in config order", function()
		config.setup({
			dashboard = {
				sections = {
					team,
					{ title = "Mine again", query = "is:pr", column = "mine", group = "act" },
					{ title = "Second", query = "is:pr x", column = "others", group = "wait" },
				},
			},
		})
		local ids = vim.tbl_map(function(section)
			return section.id
		end, inbox.sections())
		assert.same({
			"to_act",
			"custom_2",
			"waiting_review",
			"ready",
			"ci_failing",
			"drafts",
			"to_review",
			"back_to_me",
			"waiting_reply",
			"waiting_author",
			"custom_1",
			"custom_3",
			"mentioned",
		}, ids)
		local requests = inbox.requests()
		table.sort(requests)
		assert.same({ "custom_1", "custom_2", "custom_3", "mentions", "mine", "others" }, requests)
	end)

	it("sends the search as a variable, never inside the query text", function()
		local text = inbox.custom_query("custom_1")
		assert.is_truthy(text:find("$q: String!", 1, true))
		assert.is_truthy(text:find("search(query: $q", 1, true))
		assert.is_nil(text:find("quoted", 1, true))
		assert.is_nil(text:find("repo:", 1, true))
	end)

	it("sends one extra request per custom section, with the query as it is", function()
		local calls, restore = helpers.stub_system(function()
			return { stdout = vim.json.encode({ data = { viewer = { login = ME }, custom_1 = { nodes = {} } } }) }
		end)
		local requests = {}
		inbox.fetch(function(request, sources, _, err)
			requests[request] = { sources = sources, err = err }
		end)
		helpers.wait_for(function()
			return requests.custom_1 ~= nil and requests.mine and requests.others and requests.mentions
		end)
		restore()
		assert.equals(4, #calls)
		local found = false
		for _, command in ipairs(helpers.commands(calls)) do
			if command:find("custom_1: search", 1, true) then
				found = true
				assert.is_truthy(command:find("-f q=" .. query, 1, true))
				assert.is_nil(command:find("is:pr is:open archived:false", 1, true))
			end
		end
		assert.is_true(found)
		assert.same({}, requests.custom_1.sources.custom_1)
	end)

	it("fails alone: a bad filter leaves the other requests as they are", function()
		local _, restore = helpers.stub_system(function(cmd)
			if table.concat(cmd, " "):find("custom_1: search", 1, true) then
				return { code = 1, stderr = "bad filter" }
			end
			return { stdout = vim.json.encode({ data = { viewer = { login = ME } } }) }
		end)
		local got = {}
		inbox.fetch(function(request, _, _, err)
			got[request] = err or true
		end)
		helpers.wait_for(function()
			return got.custom_1 and got.mine and got.others and got.mentions
		end)
		restore()
		assert.equals("bad filter", got.custom_1.message)
		assert.is_true(got.mine)
	end)

	it("sorts oldest first and does not remove what a built-in section holds", function()
		local first = pr(node({ number = 1, createdAt = "2026-12-05T00:00:00Z", author = { login = "bob" } }))
		local second = pr(node({ number = 2, createdAt = "2026-12-01T00:00:00Z", author = { login = "bob" } }))
		local sections = inbox.classify({ custom_1 = { first, second }, mentions = { second } }, ME)
		assert.same(
			{ 2, 1 },
			vim.tbl_map(function(item)
				return item.number
			end, sections.custom_1)
		)
		assert.equals(1, #sections.mentioned)
	end)

	it("leaves the section empty when its source did not load", function()
		assert.same({}, inbox.classify({}, ME).custom_1)
	end)
end)

describe("inbox.is_week_old", function()
	local now = os.time({ year = 2026, month = 12, day = 15, hour = 12 })

	it("is true from seven days", function()
		assert.is_false(inbox.is_week_old("2026-12-09T00:00:00Z", now))
		assert.is_true(inbox.is_week_old("2026-12-08T00:00:00Z", now))
		assert.is_true(inbox.is_week_old("2026-01-08T00:00:00Z", now))
	end)
end)

describe("config dashboard, old shape", function()
	local config = require("prs.config")

	---@return table<string, string[]> the ids of the sections of each column, in order
	local function shown()
		local out = {}
		for _, section in ipairs(inbox.sections()) do
			out[section.column] = out[section.column] or {}
			table.insert(out[section.column], section.id)
		end
		return out
	end

	after_each(function()
		config.setup({})
	end)

	it("puts a section in the others column, after the built-in ones of its group", function()
		config.setup({ dashboard = { sections = { { title = "T", query = "is:pr" } } } })
		local columns = config.options.dashboard.columns
		assert.same({ "mine", "others" }, vim.tbl_map(function(column)
			return column.id
		end, columns))
		assert.same({ name = "T", query = "is:pr", folded = false, index = 1 }, columns[2].sections[#columns[2].sections])
		assert.is_nil(config.options.dashboard.sections)
	end)

	it("takes the name, or the title of older configs, and keeps the description", function()
		config.setup({
			dashboard = {
				sections = {
					{ name = "N", title = "T", description = "What for", query = "is:pr" },
					{ title = "Old", query = "is:pr" },
					{ name = "Two", description = 3, query = "is:pr" },
				},
			},
		})
		local built = vim.tbl_filter(function(section)
			return section.query
		end, inbox.sections())
		assert.same({ "N", "Old" }, { built[1].title, built[2].title })
		assert.equals("What for", built[1].description)
		assert.is_nil(built[2].description)
		assert.equals(2, #built)
	end)

	it("accepts any non-empty column name, and rejects empty or non-string ones", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				sections = {
					{ name = "A", query = "q", column = "bumps & ff cleans" },
					{ name = "B", query = "q", column = 5 },
					{ name = "C", query = "q", column = "   " },
					{ name = "D", query = "q", column = "mine" },
				},
			},
		})
		restore()
		assert.equals(2, #notified)
		assert.same({ "mine", "others", "bumps & ff cleans" }, vim.tbl_map(function(column)
			return column.id
		end, config.options.dashboard.columns))
		assert.equals("custom_4", shown().mine[#shown().mine])
	end)

	it("keeps `folded`, and rejects a non-boolean one", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				sections = {
					{ name = "A", query = "q", folded = true },
					{ name = "B", query = "q", folded = "yes" },
				},
			},
		})
		restore()
		assert.equals(1, #notified)
		local customs = vim.tbl_filter(function(section)
			return section.query
		end, inbox.sections())
		assert.equals(1, #customs)
		assert.is_true(customs[1].folded)
	end)

	it("orders custom columns after mine and others, in config order, groups inside each", function()
		config.setup({
			dashboard = {
				sections = {
					{ name = "Z1", query = "q", column = "zed" },
					{ name = "B1", query = "q", column = "bumps", group = "wait" },
					{ name = "Z2", query = "q", column = "zed", group = "act" },
					{ name = "B2", query = "q", column = "bumps", group = "act" },
					{ name = "M", query = "q", column = "mine", group = "act" },
				},
			},
		})
		local order = vim.tbl_map(function(section)
			return section.column .. ":" .. section.id
		end, vim.tbl_filter(function(section)
			return section.query
		end, inbox.sections()))
		assert.same({ "mine:custom_5", "zed:custom_3", "zed:custom_1", "bumps:custom_4", "bumps:custom_2" }, order)
		assert.same({ "mine", "others", "zed", "bumps" }, vim.tbl_map(function(column)
			return column.id
		end, config.options.dashboard.columns))
	end)

	it("reads the widths of `dashboard.columns` as `dashboard.layout`, and falls back to the defaults", function()
		assert.same({ min_width = 50, folded_width = 6 }, config.options.dashboard.layout)
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { columns = { min_width = "wide", folded_width = 1 } } })
		restore()
		assert.equals(2, #notified)
		assert.is_truthy(notified[1].message:find("dashboard.columns.min_width", 1, true))
		assert.same({ min_width = 50, folded_width = 6 }, config.options.dashboard.layout)
		config.setup({ dashboard = { columns = { min_width = 60, folded_width = 8 } } })
		assert.same({ min_width = 60, folded_width = 8 }, config.options.dashboard.layout)
		assert.is_true(config.legacy_dashboard)
	end)

	it("warns about and drops an invalid entry, keeps the valid ones", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				sections = {
					{ title = "", query = "is:pr" },
					{ title = "T", query = "  " },
					{ title = "T", query = "is:pr", column = "" },
					{ title = "T", query = "is:pr", group = "later" },
					"nope",
					{ title = "Good", query = "is:pr", column = "mine", group = "act" },
				},
			},
		})
		restore()
		assert.equals(5, #notified)
		local customs = vim.tbl_filter(function(section)
			return section.query
		end, inbox.sections())
		assert.same({ "Good" }, vim.tbl_map(function(section)
			return section.title
		end, customs))
	end)

	it("hides a disabled built-in section, and reports an unknown id", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { disable = { "ready", "nope" } } })
		restore()
		assert.equals(1, #notified)
		assert.is_truthy(notified[1].message:find("nope", 1, true))
		assert.same({ "to_act", "waiting_review", "ci_failing", "drafts" }, shown().mine)
	end)

	it("makes the same sections as the new shape written for it, and only warns in the health check", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				disable = { "ready" },
				columns = { min_width = 50, folded_width = 10 },
				sections = {
					{ title = "Team", column = "others", group = "wait", query = "q1" },
					{ title = "Reviewed", column = "others", group = "wait", folded = true, query = "q2" },
					{ title = "Bumps", column = "misc", group = "wait", folded = true, query = "q3" },
					{ title = "Clean", column = "misc", group = "wait", query = "q4" },
				},
			},
		})
		restore()
		assert.same({}, notified)
		local old = shown()
		local old_titles = vim.tbl_map(function(section)
			return section.title
		end, inbox.sections())
		config.setup({
			dashboard = {
				layout = { min_width = 50, folded_width = 10 },
				columns = {
					{ id = "mine", sections = { "to_act", "waiting_review", "ci_failing", "drafts" } },
					{
						id = "others",
						sections = {
							"to_review",
							"back_to_me",
							"waiting_reply",
							"waiting_author",
							{ title = "Team", query = "q1" },
							{ title = "Reviewed", folded = true, query = "q2" },
							"mentioned",
						},
					},
					{
						title = "misc",
						sections = { { title = "Bumps", folded = true, query = "q3" }, { title = "Clean", query = "q4" } },
					},
				},
			},
		})
		assert.is_false(config.legacy_dashboard)
		assert.same(old, shown())
		assert.same(old_titles, vim.tbl_map(function(section)
			return section.title
		end, inbox.sections()))
		assert.same({ min_width = 50, folded_width = 10 }, config.options.dashboard.layout)
	end)
end)

describe("config dashboard.columns", function()
	local config = require("prs.config")

	---@return string[] "column:id" of every section, in order
	local function placed()
		return vim.tbl_map(function(section)
			return section.column .. ":" .. section.id
		end, inbox.sections())
	end

	after_each(function()
		config.setup({})
	end)

	it("defaults to the built-in sections in their columns, in their order", function()
		local expected = {}
		for _, section in ipairs(inbox.SECTIONS) do
			table.insert(expected, section.column .. ":" .. section.id)
		end
		assert.same(expected, placed())
		assert.is_false(config.legacy_dashboard)
		assert.same({ "My PRs", "Others' PRs" }, vim.tbl_map(function(column)
			return column.title
		end, config.options.dashboard.columns))
	end)

	it("shows the sections as written: columns left to right, sections top to bottom", function()
		config.setup({
			dashboard = {
				columns = {
					{ title = "Z", sections = { "mentioned", { title = "Mine", query = "q" }, "to_act" } },
					{ id = "others", sections = { "drafts", "to_review" } },
				},
			},
		})
		assert.same({ "Z:mentioned", "Z:custom_1", "Z:to_act", "others:drafts", "others:to_review" }, placed())
	end)

	it("hides a built-in section no column lists", function()
		config.setup({ dashboard = { columns = { { id = "mine", sections = { "to_act", "drafts" } } } } })
		assert.same({ "mine:to_act", "mine:drafts" }, placed())
		assert.is_nil(config.options.dashboard.disable)
	end)

	it("titles a column: its title, else the built-in one, else its id; the id defaults to the title", function()
		config.setup({
			dashboard = {
				columns = {
					{ id = "mine", sections = { "to_act" } },
					{ id = "others", title = "Theirs", sections = { "to_review" } },
					{ title = "Bumps & co", sections = { "drafts" } },
					{ id = "plain", sections = { "mentioned" } },
				},
			},
		})
		local columns = config.options.dashboard.columns
		assert.same({ "My PRs", "Theirs", "Bumps & co", "plain" }, vim.tbl_map(function(column)
			return column.title
		end, columns))
		assert.same({ "mine", "others", "Bumps & co", "plain" }, vim.tbl_map(function(column)
			return column.id
		end, columns))
		assert.equals("Theirs", inbox.column_title("others"))
		assert.equals("Bumps & co", inbox.sections()[3].column_title)
	end)

	it("reports an unknown built-in id and drops it", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { columns = { { id = "mine", sections = { "to_act", "nope" } } } } })
		restore()
		assert.equals(1, #notified)
		assert.is_truthy(notified[1].message:find("nope", 1, true))
		assert.same({ "mine:to_act" }, placed())
	end)

	it("reports an id listed twice and keeps the first", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				columns = {
					{ id = "mine", sections = { "to_act" } },
					{ id = "others", sections = { "to_review", "to_act" } },
				},
			},
		})
		restore()
		assert.equals(1, #notified)
		assert.is_truthy(notified[1].message:find("already placed", 1, true))
		assert.same({ "mine:to_act", "others:to_review" }, placed())
	end)

	it("reports a column without sections, with a bad type, or with a taken id, and keeps the others", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				columns = {
					{ title = "No sections" },
					{ title = "Empty", sections = {} },
					{ title = "Bad sections", sections = "to_act" },
					{ title = 5, sections = { "to_act" } },
					{ id = "", sections = { "to_act" } },
					{ sections = { "to_act" } },
					{ title = "Bad collapsed", collapsed = "yes", sections = { "to_act" } },
					"nope",
					{ id = "ok", sections = { "to_act" } },
					{ id = "ok", sections = { "drafts" } },
				},
			},
		})
		restore()
		assert.equals(9, #notified)
		assert.same({ "ok:to_act" }, placed())
	end)

	it("checks the sections of your own like the old ones, without `column`", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({
			dashboard = {
				columns = {
					{
						title = "C",
						sections = {
							{ title = "No query" },
							{ query = "q" },
							{ title = "T", query = "q", folded = 1 },
							{ title = "T", query = "q", description = 4 },
							{ title = "Good", description = "d", query = "q", folded = true, group = "wait" },
						},
					},
				},
			},
		})
		restore()
		assert.equals(4, #notified)
		local custom = inbox.sections()[1]
		assert.same({ "Good", "d", "q", true, "custom_1" }, { custom.title, custom.description, custom.query, custom.folded, custom.id })
	end)

	it("uses the defaults, and says so, when no column is valid or the value is no list", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { columns = { { title = "Nope" } } } })
		config.setup({ dashboard = { columns = "no" } })
		restore()
		assert.equals(3, #notified)
		assert.equals(10, #inbox.sections())
	end)

	it("reads the widths of `dashboard.layout`, and falls back to the defaults", function()
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { layout = { min_width = "wide", folded_width = 1 } } })
		restore()
		assert.equals(2, #notified)
		assert.is_truthy(notified[1].message:find("dashboard.layout.min_width", 1, true))
		assert.same({ min_width = 50, folded_width = 6 }, config.options.dashboard.layout)
		config.setup({ dashboard = { layout = { min_width = 60 } } })
		assert.same({ min_width = 60, folded_width = 6 }, config.options.dashboard.layout)
		assert.is_false(config.legacy_dashboard)
	end)
end)

describe("Waiting on my reply", function()
	local function talk(comments, resolved)
		return {
			reviewThreads = {
				nodes = {
					{
						isResolved = resolved == true,
						comments = {
							nodes = vim.tbl_map(function(login)
								return { id = login, author = { login = login } }
							end, comments),
						},
					},
				},
			},
			comments = { nodes = {} },
		}
	end

	local function with(discussion, overrides)
		return pr(node(vim.tbl_extend("force", {
			number = 5,
			author = { login = "alice" },
			reviewThreads = discussion.reviewThreads,
			comments = discussion.comments,
		}, overrides or {})))
	end

	it("holds a PR of others where someone answered me last, in a thread not resolved", function()
		local sections = inbox.classify({ reviewed = { with(talk({ ME, "alice" })) }, requested = {} }, ME)
		assert.equals(1, #sections.waiting_reply)
	end)

	it("leaves out a thread I answered last, a resolved one, and one I never wrote in", function()
		for _, discussion in ipairs({ talk({ "alice", ME }), talk({ ME, "alice" }, true), talk({ "alice", "bob" }) }) do
			local sections = inbox.classify({ reviewed = { with(discussion) }, requested = {} }, ME)
			assert.equals(0, #sections.waiting_reply)
		end
	end)

	it("holds a PR that mentions me where the last word of a thread is someone else's", function()
		local sections = inbox.classify({ mentions = { with(talk({ "alice", "bob" })) } }, ME)
		assert.equals(1, #sections.waiting_reply)
	end)

	it("counts a plain comment answered after mine", function()
		local discussion = {
			reviewThreads = { nodes = {} },
			comments = { nodes = { { id = "a", author = { login = ME } }, { id = "b", author = { login = "bob" } } } },
		}
		local sections = inbox.classify({ reviewed = { with(discussion) }, requested = {} }, ME)
		assert.equals(1, #sections.waiting_reply)
	end)

	it("can be disabled like every built-in section, and an unknown id is reported", function()
		local config = require("prs.config")
		local notified, restore = helpers.capture_notifications()
		config.setup({ dashboard = { disable = { "waiting_reply", "nope" } } })
		restore()
		assert.is_truthy(notified[1].message:find("nope", 1, true))
		assert.is_nil(vim.iter(inbox.sections()):find(function(section)
			return section.id == "waiting_reply"
		end))
		local sections = inbox.classify({ reviewed = { with(talk({ ME, "alice" })) }, requested = {} }, ME)
		assert.is_nil(sections.waiting_reply)
		config.setup({})
	end)

	it("keeps the PRs of a disabled Ready to merge in Waiting review, none lost", function()
		local config = require("prs.config")
		local ready = pr(node({ reviewDecision = "APPROVED", commits = rollup("SUCCESS") }))
		local other = pr(node({ reviewDecision = "REVIEW_REQUIRED" }))
		local sections = inbox.classify({ mine = { ready, other } }, ME)
		assert.equals(1, #sections.ready)
		config.setup({ dashboard = { disable = { "ready" } } })
		sections = inbox.classify({ mine = { ready, other } }, ME)
		config.setup({})
		assert.is_nil(sections.ready)
		assert.equals(2, #sections.waiting_review)
		assert.is_true(vim.tbl_contains(vim.tbl_map(function(item)
			return item.url
		end, sections.waiting_review), ready.url))
	end)

	it("asks for few comment authors only, to keep the search cheap", function()
		local query = inbox.queries({}).mine
		assert.is_truthy(query:find("reviewThreads(first: 50)", 1, true))
		assert.is_truthy(query:find("comments(first: 5) { nodes { id author { login } replyTo { id } } }", 1, true))
		assert.is_truthy(query:find("comments(last: 10) { nodes { id author { login } } }", 1, true))
		local _, bodies = query:gsub("body", "")
		assert.equals(1, bodies)
	end)
end)


describe("inbox.fetch queue", function()
	local gh = require("prs.gh")
	local ratelimit = require("prs.ratelimit")
	local sent, restore

	before_each(function()
		helpers.setup()
		ratelimit._reset()
		sent = {}
		restore = helpers.stub(gh, {
			graphql = function(query, _, cb)
				table.insert(sent, { query = query, cb = cb })
			end,
		})
	end)

	after_each(function()
		restore()
		ratelimit._reset()
		require("prs.config").setup({})
	end)

	local function ok(alias)
		return { viewer = { login = ME }, [alias] = { nodes = {} }, requested = { nodes = {} }, reviewed = { nodes = {} } }
	end

	it("sends the requests one after the other, each one filling as it lands", function()
		local landed = {}
		inbox.fetch(function(request, sources, _, err)
			table.insert(landed, request)
			assert.is_nil(err)
			assert.is_table(sources)
		end)
		assert.equals(1, #sent)
		assert.is_truthy(sent[1].query:find("mine: search", 1, true))
		sent[1].cb(ok("mine"), nil)
		assert.same({ "mine" }, landed)
		assert.equals(2, #sent)
		assert.is_truthy(sent[2].query:find("requested: search", 1, true))
		sent[2].cb(ok("mine"), nil)
		assert.equals(3, #sent)
		assert.is_truthy(sent[3].query:find("mentions: search", 1, true))
		sent[3].cb(ok("mentions"), nil)
		assert.same({ "mine", "others", "mentions" }, landed)
		assert.equals(3, #sent)
	end)

	it("sends the custom sections after the built-in ones", function()
		require("prs.config").setup({
			dashboard = { sections = { { title = "Team", query = "is:pr x", column = "others", group = "wait" } } },
		})
		inbox.fetch(function() end)
		for i = 1, 3 do
			sent[i].cb(ok("mine"), nil)
		end
		assert.equals(4, #sent)
		assert.is_truthy(sent[4].query:find("custom_1: search", 1, true))
	end)

	it("goes on after a plain failure", function()
		local got = {}
		inbox.fetch(function(request, _, _, err)
			got[request] = err
		end)
		sent[1].cb(nil, { category = "gh", message = "boom" })
		assert.equals("boom", got.mine.message)
		assert.equals(2, #sent)
	end)

	for name, message in pairs({
		primary = "gh: API rate limit already exceeded for user ID 1.",
		secondary = "You have exceeded a secondary rate limit.",
		http = "Too Many Requests (HTTP 429)",
	}) do
		it("stops on a " .. name .. " rate limit: the rest is not sent, and says so", function()
			local got = {}
			inbox.fetch(function(request, _, _, err)
				table.insert(got, { request = request, err = err })
			end)
			sent[1].cb(nil, { category = "gh", message = message })
			assert.equals(1, #sent)
			assert.same({ "mine", "others", "mentions" }, vim.tbl_map(function(entry)
				return entry.request
			end, got))
			assert.is_nil(got[1].err.skipped)
			assert.is_true(got[2].err.skipped)
			assert.is_true(got[3].err.skipped)
		end)
	end

	it("recognises the GraphQL RATE_LIMIT type", function()
		inbox.fetch(function() end)
		sent[1].cb(nil, { category = "GraphQL Error", message = "slow down", type = "RATE_LIMIT" })
		assert.equals(1, #sent)
	end)

	it("drops the requests not sent yet when cancelled", function()
		local cancel = inbox.fetch(function() end)
		cancel()
		sent[1].cb(ok("mine"), nil)
		assert.equals(1, #sent)
	end)
end)
