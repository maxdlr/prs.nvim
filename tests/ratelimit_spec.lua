local gh = require("prs.gh")
local helpers = require("tests.helpers")
local ratelimit = require("prs.ratelimit")

describe("ratelimit", function()
	local notified, restore_notify
	local NOW = os.time({ year = 2026, month = 12, day = 16, hour = 12 })

	before_each(function()
		ratelimit._reset()
		notified, restore_notify = helpers.capture_notifications()
	end)

	after_each(function()
		restore_notify()
		ratelimit._reset()
	end)

	describe("detect", function()
		it("knows primary, secondary, GraphQL and HTTP rate limit errors", function()
			for _, err in ipairs({
				{ category = "gh api", message = "gh: API rate limit already exceeded for user ID 1." },
				{ category = "gh api", message = "You have exceeded a secondary rate limit. Please wait" },
				{ category = "GraphQL Error", message = "slow down", type = "RATE_LIMIT" },
				{ category = "gh api", message = "gh: Too Many Requests (HTTP 429)" },
				{ category = "gh api", message = "You have triggered an abuse detection mechanism" },
			}) do
				assert.is_true(ratelimit.detect(err), err.message)
			end
		end)

		it("leaves the other errors alone, a plain 403 included", function()
			for _, err in ipairs({
				{ category = "gh api", message = "gh: Resource not accessible (HTTP 403)" },
				{ category = "gh api", message = "boom" },
				{ category = "gh api", message = "Could not resolve to a PullRequest" },
			}) do
				assert.is_false(ratelimit.detect(err), err.message)
			end
			assert.is_false(ratelimit.detect(nil))
		end)
	end)

	describe("hit", function()
		local err = { category = "gh api", message = "API rate limit already exceeded" }

		it("backs off 1, 2, 5 then 15 minutes, and stays at 15", function()
			local waits = {}
			for _ = 1, 6 do
				ratelimit.hit(err, NOW)
				table.insert(waits, (ratelimit.retry_at() - NOW) / 60)
			end
			assert.same({ 1, 2, 5, 15, 15, 15 }, waits)
		end)

		it("uses the reset time when gh printed it, else Retry-After", function()
			ratelimit.hit({ category = "gh", message = "rate limit\nX-Ratelimit-Reset: " .. (NOW + 777) }, NOW)
			assert.equals(NOW + 777, ratelimit.retry_at())
			ratelimit._reset()
			ratelimit.hit({ category = "gh", message = "secondary rate limit\nRetry-After: 45" }, NOW)
			assert.equals(NOW + 45, ratelimit.retry_at())
		end)

		it("ignores a reset time already past", function()
			ratelimit.hit({ category = "gh", message = "rate limit x-ratelimit-reset: " .. (NOW - 5) }, NOW)
			assert.equals(NOW + 60, ratelimit.retry_at())
		end)

		it("notifies once for a whole burst, then stays quiet", function()
			assert.is_true(ratelimit.hit(err))
			assert.is_false(ratelimit.hit(err))
			assert.is_false(ratelimit.hit(err))
			assert.equals(1, #notified)
			assert.is_truthy(notified[1].message:find("rate limited, retry at %d%d:%d%d"))
			assert.equals(vim.log.levels.WARN, notified[1].level)
		end)

		it("pauses until the retry time, then only stays active", function()
			ratelimit.hit(err, NOW)
			assert.is_true(ratelimit.active())
			assert.is_true(ratelimit.paused(NOW + 59))
			assert.is_false(ratelimit.paused(NOW + 60))
			assert.is_true(ratelimit.active())
		end)
	end)

	describe("observe", function()
		it("clears the state on the first success, and notifies again on the next limit", function()
			ratelimit.observe({ category = "gh", message = "API rate limit" })
			assert.is_true(ratelimit.active())
			ratelimit.observe({ category = "gh", message = "boom" })
			assert.is_true(ratelimit.active())
			ratelimit.observe(nil)
			assert.is_false(ratelimit.active())
			assert.equals("", ratelimit.text())
			ratelimit.observe({ category = "gh", message = "API rate limit" })
			assert.equals(2, #notified)
		end)
	end)

	describe("fed by gh", function()
		it("records a rate limited gh call, and clears on the next successful one", function()
			local _, restore = helpers.stub_system(function()
				return { code = 1, stderr = "gh: API rate limit already exceeded for user ID 42." }
			end)
			local got
			gh.run({ "api", "graphql" }, nil, function(_, err)
				got = err
			end)
			helpers.wait_for(function()
				return got ~= nil
			end)
			restore()
			assert.is_true(ratelimit.active())
			local ok
			_, restore = helpers.stub_system(function()
				return { stdout = "{}" }
			end)
			gh.run({ "api", "user" }, nil, function()
				ok = true
			end)
			helpers.wait_for(function()
				return ok
			end)
			restore()
			assert.is_false(ratelimit.active())
		end)

		it("reads the type of a GraphQL error", function()
			local _, restore = helpers.stub_system(function()
				return { stdout = vim.json.encode({ errors = { { type = "RATE_LIMIT", message = "slow" } } }) }
			end)
			local got
			gh.graphql("query { viewer { login } }", {}, function(_, err)
				got = err
			end)
			helpers.wait_for(function()
				return got ~= nil
			end)
			restore()
			assert.equals("RATE_LIMIT", got.type)
			assert.is_true(ratelimit.active())
		end)

		it("does not count a failed git command", function()
			local _, restore = helpers.stub_system(function()
				return { code = 1, stderr = "fatal: API rate limit" }
			end)
			local done
			gh.git({ "fetch" }, nil, function()
				done = true
			end)
			helpers.wait_for(function()
				return done
			end)
			restore()
			assert.is_false(ratelimit.active())
		end)
	end)
end)
