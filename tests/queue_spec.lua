local queue = require("prs.queue")
local ratelimit = require("prs.ratelimit")

describe("queue", function()
	before_each(function()
		ratelimit._reset()
		queue.extras:clear()
	end)

	after_each(function()
		ratelimit._reset()
		queue.extras:clear()
	end)

	---@param limit integer
	---@return PrsQueue, string[], table<string, fun()>
	local function filled(limit, names)
		local q, started, finish = queue.new(limit), {}, {}
		for _, name in ipairs(names) do
			q:push(function(done)
				table.insert(started, name)
				finish[name] = done
			end)
		end
		return q, started, finish
	end

	it("starts the tasks in order, one at a time with a limit of 1", function()
		local _, started, finish = filled(1, { "a", "b", "c" })
		assert.same({ "a" }, started)
		finish.a()
		assert.same({ "a", "b" }, started)
		finish.b()
		assert.same({ "a", "b", "c" }, started)
	end)

	it("never runs more than its limit at once", function()
		local q, started, finish = filled(2, { "a", "b", "c", "d" })
		assert.same({ "a", "b" }, started)
		assert.equals(4, q:size())
		finish.b()
		assert.same({ "a", "b", "c" }, started)
		finish.a()
		assert.same({ "a", "b", "c", "d" }, started)
	end)

	it("ignores a second done of the same task", function()
		local _, started, finish = filled(1, { "a", "b", "c" })
		finish.a()
		finish.a()
		assert.same({ "a", "b" }, started)
	end)

	it("drops what has not started on clear, and an old task does not free a slot", function()
		local q, started, finish = filled(1, { "a", "b" })
		q:clear()
		q:push(function(done)
			table.insert(started, "c")
			finish.c = done
		end)
		assert.same({ "a", "c" }, started)
		finish.a()
		assert.equals(1, q:size())
		finish.c()
		assert.equals(0, q:size())
	end)

	it("keeps going when a task throws", function()
		local q = queue.new(1)
		local ran = false
		pcall(q.push, q, function()
			error("boom")
		end)
		q:push(function(done)
			ran = true
			done()
		end)
		assert.is_true(ran)
		assert.equals(0, q:size())
	end)

	describe("extra", function()
		it("sends two fetches at once and holds the others until one is back", function()
			local sent, answers = {}, {}
			for i = 1, 3 do
				queue.extra(function(cb)
					table.insert(sent, i)
					answers[i] = cb
				end, function() end)
			end
			assert.same({ 1, 2 }, sent)
			answers[1]()
			assert.same({ 1, 2, 3 }, sent)
		end)

		it("gives the answer to its callback after freeing the slot", function()
			local got
			local answer
			queue.extra(function(cb)
				answer = cb
			end, function(value, err)
				got = { value, err, queue.extras:size() }
			end)
			answer("x", nil)
			assert.same({ "x", nil, 0 }, got)
		end)

		it("drops a task nobody wants any more, without fetching", function()
			local fetched, first = 0, nil
			queue.extra(function(cb)
				first = cb
			end, function() end)
			queue.extra(function() end, function() end)
			queue.extra(function()
				fetched = fetched + 1
			end, function() end, function()
				return false
			end)
			first()
			assert.equals(0, fetched)
			assert.equals(1, queue.extras:size())
		end)

		it("fails at once with the retry time while rate limited, without fetching", function()
			ratelimit.hit({ category = "gh", message = "API rate limit already exceeded" })
			local fetched, got = false, nil
			queue.extra(function()
				fetched = true
			end, function(_, err)
				got = err
			end)
			vim.wait(200, function()
				return got ~= nil
			end, 5)
			assert.is_false(fetched)
			assert.is_true(got.skipped)
			assert.is_truthy(got.message:find("rate limited, retry at %d%d:%d%d"))
		end)
	end)
end)
