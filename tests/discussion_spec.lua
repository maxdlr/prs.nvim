local discussion = require("prs.discussion")
local helpers = require("tests.helpers")

---@param id string
---@param login string
---@param overrides table?
---@return table
local function comment(id, login, overrides)
	return vim.tbl_extend("force", {
		id = id,
		author = { login = login },
		body = id .. " body",
		url = "https://x/" .. id,
		createdAt = "2026-12-01T00:00:00Z",
	}, overrides or {})
end

---@param comments table[]
---@param overrides table?
---@return table
local function thread(comments, overrides)
	return vim.tbl_extend("force", {
		isResolved = false,
		path = "src/a.lua",
		comments = { nodes = comments },
	}, overrides or {})
end

---@param threads table[]
---@param plain table[]?
---@return table
local function data(threads, plain)
	return {
		viewer = { login = "me" },
		repository = {
			pullRequest = {
				comments = { nodes = plain or {} },
				reviewThreads = { nodes = threads },
			},
		},
	}
end

---@param entries PrsDiscussionEntry[]
---@return string[]
local function ids(entries)
	return vim.tbl_map(function(entry)
		return entry.id
	end, entries)
end

describe("discussion.normalize", function()
	it("lists what others said and nobody resolved: open threads and plain comments", function()
		local result = discussion.normalize(data({
			thread({ comment("T1", "alice") }),
			thread({ comment("T2", "alice") }, { isResolved = true }),
			thread({ comment("T3", "me") }),
		}, { comment("C1", "bob"), comment("C2", "me") }))
		assert.same({ "C1", "T1" }, ids(result.others_open))
	end)

	it("counts review threads and plain comments apart", function()
		local result = discussion.normalize(data({ thread({ comment("T1", "alice") }) }, { comment("C1", "bob") }))
		assert.same({ "T1" }, ids(result.threads))
		assert.same({ "C1" }, ids(result.comments))
		assert.equals("thread", result.threads[1].kind)
		assert.equals("comment", result.comments[1].kind)
	end)

	it("lists the resolved threads", function()
		local result = discussion.normalize(data({ thread({ comment("T1", "alice") }, { isResolved = true }) }))
		assert.same({ "T1" }, ids(result.resolved))
	end)

	it("finds the replies to my comments, and only those", function()
		local result = discussion.normalize(data({
			thread({
				comment("T1", "me"),
				comment("R1", "alice", { replyTo = { id = "T1" } }),
				comment("R2", "bob", { replyTo = { id = "R1" } }),
				comment("R3", "me", { replyTo = { id = "R2" } }),
				comment("R4", "alice", { replyTo = { id = "R3" } }),
			}),
		}))
		assert.same({ "R1", "R4" }, ids(result.replies))
	end)

	it("finds my threads that others answered, or resolved", function()
		local result = discussion.normalize(data({
			thread({ comment("T1", "me"), comment("R1", "alice") }),
			thread({ comment("T2", "me") }, { isResolved = true, resolvedBy = { login = "bob" } }),
			thread({ comment("T3", "me") }, { isResolved = true, resolvedBy = { login = "me" } }),
			thread({ comment("T4", "me") }),
			thread({ comment("T5", "alice"), comment("R2", "me") }),
		}))
		assert.same({ "T1", "T2" }, ids(result.answered))
		assert.equals("answered by @alice", result.answered[1].note)
		assert.equals("resolved by @bob", result.answered[2].note)
	end)

	it("answers nil when the PR is missing", function()
		assert.is_nil(discussion.normalize({ repository = {} }))
		assert.is_nil(discussion.normalize({}))
	end)
end)

describe("discussion.fetch", function()
	it("asks GraphQL for the threads, their comments and the plain comments", function()
		local sent
		local restore = helpers.stub(require("prs.gh"), {
			graphql = function(query, variables, callback)
				sent = { query = query, variables = variables }
				callback(data({}), nil)
			end,
		})
		local got
		discussion.fetch("acme/api", 12, function(result, err)
			got = { result = result, err = err }
		end)
		restore()
		for _, field in ipairs({ "reviewThreads", "isResolved", "resolvedBy", "replyTo", "comments(first", "viewer" }) do
			assert.is_truthy(sent.query:find(field, 1, true), field)
		end
		assert.same({ owner = "acme", name = "api", number = 12 }, sent.variables)
		assert.is_nil(got.err)
		assert.same({}, got.result.threads)
	end)

	it("passes the error on", function()
		local restore = helpers.stub(require("prs.gh"), {
			graphql = function(_, _, callback)
				callback(nil, { category = "gh", message = "boom" })
			end,
		})
		local err
		discussion.fetch("acme/api", 1, function(_, e)
			err = e
		end)
		restore()
		assert.equals("boom", err.message)
	end)
end)

describe("discussion.waiting_count", function()
	it("adds what others left open to the replies to my comments", function()
		local pull = data({
			thread({ comment("T1", "alice") }),
			thread({ comment("T2", "me"), comment("R1", "bob", { replyTo = { id = "T2" } }) }),
		}, { comment("C1", "carol") }).repository.pullRequest
		assert.equals(3, discussion.waiting_count(pull, "me"))
		assert.equals(0, discussion.waiting_count({}, "me"))
	end)
end)

