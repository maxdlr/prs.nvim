local fit = require("legolar.fit")
local layout = require("prs.dashboard_rows")

describe("dashboard_rows rows", function()
	local function entry(repo, old)
		return { repo = repo, old = old == true }
	end

	it("groups the PRs by repo, repos in order of first appearance, each in its own order", function()
		local prs =
			{ { repo = "o/b", n = 1 }, { repo = "o/a", n = 2 }, { repo = "o/b", n = 3 }, { repo = "o/a", n = 4 } }
		local order = vim.tbl_map(function(pr)
			return pr.n
		end, layout.group_by_repo(prs))
		assert.same({ 1, 3, 2, 4 }, order)
	end)

	local function kinds(entries)
		return vim.tbl_map(function(lines)
			return vim.tbl_map(function(line)
				return line.kind
			end, lines)
		end, layout.plan(entries))
	end

	it("puts a header before each repo, an empty line before all but the first, a rule between two PRs", function()
		local above = layout.plan({ entry("a"), entry("a"), entry("b"), entry("b") })
		assert.same(
			{ { "repo" }, { "rule" }, { "blank", "repo" }, { "rule" } },
			kinds({ entry("a"), entry("a"), entry("b"), entry("b") })
		)
		assert.equals("b", above[3][2].repo)
	end)

	it("puts the age step before the first row under a week old, only when old rows of its repo come before", function()
		assert.same({ { "repo" }, { "age" }, { "rule" } }, kinds({ entry("a", true), entry("a"), entry("a") }))
		assert.same({ { "repo" }, { "rule" } }, kinds({ entry("a"), entry("a") }))
		assert.same({ { "repo" }, { "rule" } }, kinds({ entry("a", true), entry("a", true) }))
		assert.same({ { "repo" }, { "blank", "repo" } }, kinds({ entry("a", true), entry("b") }))
	end)

	it("puts no rule before the child of a stack, and skips a context row for the age step", function()
		local child = { repo = "a", old = false, depth = 1 }
		assert.same({ { "repo" }, {}, { "rule" } }, kinds({ entry("a"), child, entry("a") }))
		local context = { repo = "a", old = false, context = true }
		assert.same({ { "repo" }, { "rule" }, { "age" } }, kinds({ entry("a", true), context, entry("a") }))
	end)

	it("counts the screen rows, virtual lines included", function()
		assert.equals(7, fit.screen_rows(layout.plan({ entry("a"), entry("a"), entry("b") })))
		assert.equals(0, fit.screen_rows({}))
	end)

	it("counts the rows a short float cuts off, the footer taking a row", function()
		local above = layout.plan({ entry("a"), entry("a"), entry("a"), entry("a") })
		assert.same({ 1, 3 }, { fit.overflow(above, 7, "line") })
		assert.same({ 0, 4 }, { fit.overflow(above, 8, "line") })
		assert.same({ 2, 2 }, { fit.overflow(above, 5, "line") })
		assert.same({ 3, 1 }, { fit.overflow(above, 1, "line") })
	end)

	describe("stack", function()
		before_each(function()
			require("tests.helpers").setup()
		end)

		local function pr(number, head, base, repo)
			return { repo = repo or "o/a", number = number, head = head, base = base }
		end

		local function shape(entries)
			return vim.tbl_map(function(e)
				return string.format("%s%d%s", e.prefix, e.pr.number, e.context and "*" or "")
			end, entries)
		end

		it("puts a child right after its parent, indented with tree glyphs, nested levels included", function()
			local a, b, c, d = pr(1, "a", "main"), pr(2, "b", "a"), pr(3, "c", "b"), pr(4, "d", "a")
			local entries = layout.stack({ a, b, c, d }, { a, b, c, d })
			assert.same({ "1", "├─ 2", "│  └─ 3", "└─ 4" }, shape(entries))
			assert.same(
				{ 0, 1, 2, 1 },
				vim.tbl_map(function(e)
					return e.depth
				end, entries)
			)
		end)

		it("keeps the order of the others, and puts a stack where its first PR was", function()
			local a, x, b = pr(1, "a", "main"), pr(2, "x", "main"), pr(3, "b", "a")
			assert.same({ "1", "└─ 3", "2" }, shape(layout.stack({ a, x, b }, { a, x, b })))
		end)

		it("shows a parent the section does not hold once, as a context row above its children", function()
			local parent, one, two = pr(1, "p", "main"), pr(2, "one", "p"), pr(3, "two", "p")
			local entries = layout.stack({ one, two }, { parent, one, two })
			assert.same({ "1*", "├─ 2", "└─ 3" }, shape(entries))
			assert.is_true(entries[1].context)
			assert.is_false(entries[2].context)
		end)

		it("only stacks PRs of the same repo, and survives a loop", function()
			local a, b = pr(1, "a", "main", "o/a"), pr(2, "b", "a", "o/b")
			assert.same({ "1", "2" }, shape(layout.stack({ a, b }, { a, b })))
			local x, y = pr(3, "x", "y"), pr(4, "y", "x")
			assert.equals(2, #layout.stack({ x, y }, { x, y }))
		end)

		it("numbers the PRs of a stack and links each child to its parent", function()
			local a, b, c, x = pr(1, "a", "main"), pr(2, "b", "a"), pr(3, "c", "b"), pr(4, "x", "main")
			local entries = layout.stack({ a, b, c, x }, { a, b, c, x })
			assert.same({ 1, 2, 3 }, { entries[1].position, entries[2].position, entries[3].position })
			assert.equals(3, entries[1].total)
			assert.is_nil(entries[4].position)
			assert.is_nil(entries[1].parent)
			assert.equals(2, entries[3].parent.number)
		end)

		it("does not stack PRs on a PR whose head is a long-lived branch", function()
			local ctx = pr(1, "feat/article", "develop")
			local c1, c2 = pr(2, "c1", "feat/article"), pr(3, "c2", "c1")
			local u1, u2 = pr(4, "u1", "develop"), pr(5, "u2", "develop")
			local release = pr(6, "develop", "main")
			local known = { ctx, c1, c2, u1, u2, release }
			local entries = layout.stack({ c1, c2, u1, u2 }, known)
			assert.same({ "1*", "└─ 2", "   └─ 3", "4", "5" }, shape(entries))
			assert.same({ 1, 2, 3 }, { entries[1].position, entries[2].position, entries[3].position })
			assert.equals(3, entries[1].total)
			assert.is_nil(entries[4].position)
			local above = layout.plan(vim.tbl_map(function(e)
				return { repo = e.repo, old = false, depth = e.depth, context = e.context }
			end, entries))
			assert.equals("rule", above[5][1].kind)
		end)

		it("does not stack on the default branch of the repo, nor on a configured long-lived one", function()
			local release, a = pr(1, "gedeon-v2", "main"), pr(2, "a", "gedeon-v2")
			release.default_branch = "gedeon-v2"
			assert.same({ "1", "2" }, shape(layout.stack({ release, a }, { release, a })))
			release.default_branch = nil
			assert.same({ "1", "└─ 2" }, shape(layout.stack({ release, a }, { release, a })))
			require("prs.config").options.dashboard.stack.long_lived = { "gedeon-v2" }
			assert.same({ "1", "2" }, shape(layout.stack({ release, a }, { release, a })))
		end)

		it("turns the shared base rule off with shared_base = 0", function()
			require("prs.config").options.dashboard.stack.shared_base = 0
			local hub = pr(1, "release", "main")
			local list = { hub }
			for n = 2, 7 do
				table.insert(list, pr(n, "f" .. n, "release"))
			end
			assert.equals(6, #vim.tbl_filter(function(e)
				return e.depth > 0
			end, layout.stack(list, list)))
		end)

		it("does not stack PRs on a branch many PRs are based on", function()
			local hub = pr(1, "release", "main")
			local list = { hub }
			for n = 2, 6 do
				table.insert(list, pr(n, "f" .. n, "release"))
			end
			assert.equals(0, #vim.tbl_filter(function(e)
				return e.depth > 0
			end, layout.stack(list, list)))
		end)

		it("groups the stacks by repo", function()
			local a, b, c = pr(1, "a", "main", "o/a"), pr(2, "b", "main", "o/b"), pr(3, "c", "a", "o/a")
			assert.same({ "1", "└─ 3", "2" }, shape(layout.stack({ a, b, c }, { a, b, c })))
		end)
	end)
end)

describe("dashboard.stack config", function()
	local function stack_after(setup)
		local helpers = require("tests.helpers")
		local _, restore = helpers.capture_notifications()
		helpers.setup(setup)
		restore()
		return require("prs.config").options.dashboard.stack
	end

	it("keeps the defaults, and takes valid values", function()
		assert.equals(5, stack_after().shared_base)
		assert.is_true(vim.tbl_contains(stack_after().long_lived, "develop"))
		local own = stack_after({ dashboard = { stack = { long_lived = { "gedeon-v2" }, shared_base = 0 } } })
		assert.same({ "gedeon-v2" }, own.long_lived)
		assert.equals(0, own.shared_base)
	end)

	it("falls back to the defaults on a wrong value", function()
		local bad = stack_after({ dashboard = { stack = { long_lived = "main", shared_base = -1 } } })
		assert.equals(5, bad.shared_base)
		assert.is_true(vim.tbl_contains(bad.long_lived, "main"))
	end)
end)

describe("dashboard_rows.strip", function()
	local function plan()
		return layout.plan({
			{ repo = "a/x", old = false },
			{ repo = "a/x", old = false },
			{ repo = "a/y", old = false },
		})
	end

	it("leaves a section that fits alone", function()
		local above = plan()
		assert.equals(above, fit.strip(above, fit.screen_rows(above)))
	end)

	it("takes the virtual lines off, the rows of the PRs never", function()
		local above = plan()
		table.insert(above[1], 1, { kind = "description", text = "what it is" })
		local full = fit.screen_rows(above)
		local stripped = fit.strip(above, full - 1)
		assert.equals(full - 1, fit.screen_rows(stripped))
		assert.equals(full, fit.screen_rows(above))
		assert.equals(3, #stripped)
		assert.equals(3, fit.screen_rows(fit.strip(above, 3)))
		assert.same({ 0, 3 }, { fit.overflow(fit.strip(above, 3), 3, "line") })
	end)

	it("strips the description first, the repo headers last", function()
		local above = plan()
		table.insert(above[1], 1, { kind = "description", text = "x" })
		local kinds = {}
		for _, lines in ipairs(fit.strip(above, fit.screen_rows(above) - 1)) do
			for _, line in ipairs(lines) do
				kinds[line.kind] = true
			end
		end
		assert.is_nil(kinds.description)
		assert.is_true(kinds.repo)
		kinds = {}
		for _, lines in ipairs(fit.strip(above, 5)) do
			for _, line in ipairs(lines) do
				kinds[line.kind] = true
			end
		end
		assert.is_nil(kinds.rule)
		assert.is_nil(kinds.blank)
	end)
end)

