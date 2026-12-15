local seen = require("prs.seen")

describe("seen", function()
	local file, original

	before_each(function()
		original = seen.file
		file = vim.fn.tempname() .. "/sub/seen.json"
		seen.file = function()
			return file
		end
		seen._reset()
	end)

	after_each(function()
		seen.file = original
		seen._reset()
		vim.fn.delete(vim.fn.fnamemodify(file, ":h:h"), "rf")
	end)

	local function pr(number, updated)
		return { repo = "o/r", number = number, updated_at = updated }
	end

	it("lives under stdpath('state')/prs by default", function()
		assert.equals(vim.fn.stdpath("state") .. "/prs/dashboard_seen.json", original())
	end)

	it("is fresh until something is written, and every PR is unseen then", function()
		assert.is_true(seen.is_fresh())
		assert.is_true(seen.is_unseen(pr(1, "a")))
	end)

	local function settled()
		assert.is_true(vim.wait(2000, seen.is_idle, 10))
	end

	it("writes the file later, without blocking, once for marks in a row", function()
		seen.mark(pr(1, "a"))
		seen.mark(pr(2, "b"))
		assert.equals(0, vim.fn.filereadable(file))
		assert.is_false(seen.is_idle())
		settled()
		local saved = vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))
		assert.same({ ["o/r#1"] = "a", ["o/r#2"] = "b" }, saved)
	end)

	it("marks a PR, writes the file, and sees a later update as unseen", function()
		assert.is_true(seen.mark(pr(1, "2026-01-01")))
		assert.is_false(seen.mark(pr(1, "2026-01-01")))
		settled()
		assert.is_false(seen.is_unseen(pr(1, "2026-01-01")))
		assert.is_true(seen.is_unseen(pr(1, "2026-01-02")))
		seen._reset()
		assert.is_false(seen.is_fresh())
		assert.is_false(seen.is_unseen(pr(1, "2026-01-01")))
	end)

	it("marks everything on a first sync and forgets the PRs that are gone", function()
		seen.sync({ pr(1, "a"), pr(2, "b") }, true)
		assert.is_false(seen.is_unseen(pr(2, "b")))
		seen.sync({ pr(2, "b") })
		settled()
		seen._reset()
		assert.is_true(seen.is_unseen(pr(1, "a")))
		assert.is_false(seen.is_unseen(pr(2, "b")))
	end)

	it("survives a broken file", function()
		vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
		vim.fn.writefile({ "{nope" }, file)
		assert.is_true(seen.is_unseen(pr(1, "a")))
	end)
end)
