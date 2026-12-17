local helpers = require("tests.helpers")
local gh = require("prs.gh")
local context = require("prs.context")

describe("gh", function()
	local calls, restore

	after_each(function()
		if restore then
			restore()
			restore = nil
		end
	end)

	it("returns stdout synchronously without a callback", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = "out" }
		end)
		local stdout, err = gh.run({ "pr", "view" })
		assert.equals("out", stdout)
		assert.is_nil(err)
		assert.same({ "gh", "pr", "view" }, calls[1].cmd)
	end)

	it("calls back on the main loop, with stderr as the error message", function()
		calls, restore = helpers.stub_system(function()
			return { code = 1, stderr = "  no pull requests found\n" }
		end)
		local got
		gh.run({ "pr", "view" }, nil, function(stdout, err)
			got = { stdout = stdout, err = err, fast = vim.in_fast_event() }
		end)
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.is_nil(got.stdout)
		assert.equals("no pull requests found", got.err.message)
		assert.equals("gh pr", got.err.category)
		assert.is_false(got.fast)
	end)

	it("falls back to stdout, then a generic message, when stderr is empty", function()
		calls, restore = helpers.stub_system(function()
			return { code = 1, stdout = "from stdout" }
		end)
		assert.equals("from stdout", select(2, gh.run({ "x" })).message)
		restore()
		calls, restore = helpers.stub_system(function()
			return { code = 1 }
		end)
		assert.equals("command failed", select(2, gh.run({ "x" })).message)
	end)

	it("reports a missing executable instead of throwing", function()
		restore = helpers.stub(gh, {
			system = function()
				error("ENOENT: no such file or directory (cmd): 'gh'")
			end,
		})
		local _, sync_err = gh.run({ "pr" })
		assert.equals("Command Error", sync_err.category)
		local async_err
		gh.run({ "pr" }, nil, function(_, err)
			async_err = err
		end)
		helpers.wait_for(function()
			return async_err ~= nil
		end)
		assert.matches("ENOENT", async_err.message)
	end)

	it("passes cwd and stdin through", function()
		calls, restore = helpers.stub_system(function() end)
		gh.git({ "status" }, { cwd = "/tmp", stdin = "data" })
		assert.equals("/tmp", calls[1].opts.cwd)
		assert.equals("data", calls[1].opts.stdin)
		assert.same({ "git", "status" }, calls[1].cmd)
	end)

	it("decodes JSON, null as nil", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = '{"a":null,"b":[1]}' }
		end)
		local decoded
		gh.json({ "x" }, nil, function(d)
			decoded = d
		end)
		helpers.wait_for(function()
			return decoded ~= nil
		end)
		assert.same({ b = { 1 } }, decoded)
	end)

	it("reports undecodable JSON", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = "not json" }
		end)
		local err
		gh.json({ "x" }, nil, function(_, e)
			err = e
		end)
		helpers.wait_for(function()
			return err ~= nil
		end)
		assert.equals("Response Error", err.category)
	end)

	it("sends GraphQL strings with -f and numbers with -F", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = '{"data":{"ok":true}}' }
		end)
		local data
		gh.graphql("query{}", { owner = "o", number = 7 }, function(d)
			data = d
		end)
		helpers.wait_for(function()
			return data ~= nil
		end)
		assert.same({ ok = true }, data)
		local cmd = table.concat(calls[1].cmd, " ")
		assert.matches("%-f owner=o", cmd)
		assert.matches("%-F number=7", cmd)
		assert.matches("%-f query=query{}", cmd)
	end)

	it("surfaces GraphQL errors from a successful exit", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = '{"data":null,"errors":[{"message":"Could not resolve"}]}' }
		end)
		local err
		gh.graphql("q", {}, function(_, e)
			err = e
		end)
		helpers.wait_for(function()
			return err ~= nil
		end)
		assert.equals("GraphQL Error", err.category)
		assert.equals("Could not resolve", err.message)
	end)

	describe("with partial", function()
		---@param stdout string
		---@param opts table?
		---@return table? data
		---@return PrsError? err
		local function ask(stdout, opts)
			calls, restore = helpers.stub_system(function()
				return { stdout = stdout }
			end)
			local got, failed, done
			gh.graphql("q", {}, function(data, e)
				got, failed, done = data, e, true
			end, opts)
			helpers.wait_for(function()
				return done
			end)
			return got, failed
		end

		local NOT_FOUND = '{"type":"NOT_FOUND","message":"Could not resolve to an issue"}'

		it("keeps the data when every error is NOT_FOUND", function()
			local data, err = ask('{"data":{"a1":null,"a2":{"x":1}},"errors":[' .. NOT_FOUND .. "]}", { partial = true })
			assert.is_nil(err)
			assert.same({ x = 1 }, data.a2)
		end)

		it("still fails on another error, and without data", function()
			local _, err = ask(
				'{"data":{"a1":null},"errors":[' .. NOT_FOUND .. ',{"type":"FORBIDDEN","message":"no"}]}',
				{ partial = true }
			)
			assert.is_not_nil(err)
			_, err = ask('{"data":null,"errors":[' .. NOT_FOUND .. "]}", { partial = true })
			assert.is_not_nil(err)
		end)

		it("is off by default", function()
			local _, err = ask('{"data":{"a1":null},"errors":[' .. NOT_FOUND .. "]}")
			assert.is_not_nil(err)
		end)
	end)
end)

describe("context", function()
	local calls, restore

	before_each(function()
		context._reset_cache()
	end)

	after_each(function()
		restore()
	end)

	local function router(pr_view)
		return function(cmd)
			local line = table.concat(cmd, " ")
			if line:match("show%-toplevel") then
				return { stdout = "/repo\n" }
			elseif line:match("abbrev%-ref") then
				return { stdout = "feat\n" }
			elseif line:match("repo view") then
				return { stdout = '{"nameWithOwner":"o/r","url":"https://github.com/o/r"}' }
			elseif line:match("pr view") then
				return pr_view
			end
		end
	end

	local function sync(fn)
		local result
		fn(function(...)
			result = { ... }
		end)
		helpers.wait_for(function()
			return result ~= nil
		end)
		return unpack(result)
	end

	it("resolves the repo once per git root", function()
		calls, restore = helpers.stub_system(router())
		local repo = sync(context.repo)
		assert.same({ name = "o/r", url = "https://github.com/o/r", root = "/repo" }, repo)
		sync(context.repo)
		local repo_views = vim.tbl_filter(function(c)
			return c:match("repo view")
		end, helpers.commands(calls))
		assert.equals(1, #repo_views)
	end)

	it("finds the current branch's PR", function()
		calls, restore = helpers.stub_system(router({ stdout = '{"number":12,"url":"u"}' }))
		local current = sync(context.current)
		assert.equals("feat", current.branch)
		assert.equals(12, current.number)
		assert.equals("u", current.url)
	end)

	it("treats a branch without PR as an answer, not an error", function()
		calls, restore = helpers.stub_system(router({ code = 1, stderr = 'no pull requests found for branch "feat"' }))
		local current, err = sync(context.current)
		assert.is_nil(err)
		assert.is_nil(current.number)
		assert.equals("feat", current.branch)
	end)

	it("explains when the cwd isn't a repository", function()
		calls, restore = helpers.stub_system(function()
			return { code = 128, stderr = "fatal: not a git repository" }
		end)
		local repo, err = sync(context.repo)
		assert.is_nil(repo)
		assert.equals("Not a Repository", err.category)
	end)

	it("sends the headers and the path of api_json, and decodes the answer", function()
		calls, restore = helpers.stub_system(function()
			return { stdout = '[{"number": 9}]' }
		end)
		local got
		gh.api_json("repos/o/r/stacks?pull_request=1", { "X-GitHub-Api-Version: 2026-03-10" }, function(decoded)
			got = decoded
		end)
		helpers.wait_for(function()
			return got ~= nil
		end)
		assert.same({ "gh", "api", "-H", "X-GitHub-Api-Version: 2026-03-10", "repos/o/r/stacks?pull_request=1" }, calls[1].cmd)
		assert.equals(9, got[1].number)
	end)
end)
