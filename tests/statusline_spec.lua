local helpers = require("tests.helpers")
local pr_api = require("prs.pr")
local context = require("prs.context")
local statusline = require("prs.statusline")

describe("statusline.format", function()
	it("shows failing and pending checks, then open threads", function()
		local pr = helpers.pr({
			checks = {
				{ name = "a", state = "failure" },
				{ name = "b", state = "failure" },
				{ name = "c", state = "pending" },
				{ name = "d", state = "success" },
			},
		})
		assert.equals("PR #7 ✗2 ●1 · 1 thread", statusline.format(pr))
	end)

	it("shows a check mark when everything passes, and omits zero threads", function()
		local pr = helpers.pr({ checks = { { name = "a", state = "success" } }, threads = {} })
		assert.equals("PR #7 ✓", statusline.format(pr))
	end)

	it("pluralizes threads and tolerates no checks", function()
		local pr = helpers.pr({ checks = {} })
		pr.threads = {
			{ is_resolved = false, comments = {} },
			{ is_resolved = false, comments = {} },
			{ is_resolved = true, comments = {} },
		}
		assert.equals("PR #7 · 2 threads", statusline.format(pr))
	end)

	it("shows the state of a PR that isn't open", function()
		assert.equals("PR #7 merged", statusline.format(helpers.pr({ state = "MERGED" })))
	end)
end)

describe("statusline.get", function()
	local restores, fetches, current

	before_each(function()
		statusline._reset()
		fetches = 0
		current = { repo = { name = "owner/repo", root = "/tmp" }, branch = "fix", number = 7 }
		restores = {
			helpers.stub(context, {
				current = function(cb)
					cb(current, nil)
				end,
			}),
			helpers.stub(pr_api, {
				fetch = function(_, _, cb)
					fetches = fetches + 1
					cb(helpers.pr({ checks = { { name = "a", state = "failure" } }, threads = {} }), nil)
				end,
			}),
		}
	end)

	after_each(function()
		for i = #restores, 1, -1 do
			restores[i]()
		end
		statusline._reset()
	end)

	it("returns instantly, then serves the fetched text from the cache", function()
		statusline.get()
		assert.equals("PR #7 ✗1", statusline.get())
		assert.equals(1, fetches)
	end)

	it("is empty when the branch has no PR", function()
		current.number = nil
		statusline.get()
		assert.equals("", statusline.get())
		assert.equals(0, fetches)
	end)

	it("doesn't fetch twice while a fetch is in flight", function()
		local pending
		restores[#restores + 1] = helpers.stub(pr_api, {
			fetch = function(_, _, cb)
				fetches = fetches + 1
				pending = cb
			end,
		})
		statusline.get()
		statusline.get()
		assert.equals(1, fetches)
		pending(helpers.pr({ checks = {}, threads = {} }), nil)
		assert.equals("PR #7", statusline.get())
	end)

	it("stays empty when the fetch fails", function()
		restores[#restores + 1] = helpers.stub(pr_api, {
			fetch = function(_, _, cb)
				cb(nil, { category = "gh api", message = "offline" })
			end,
		})
		statusline.get()
		assert.equals("", statusline.get())
	end)

	it("refreshes on focus, but not more than every few seconds", function()
		statusline.get()
		vim.api.nvim_exec_autocmds("FocusGained", {})
		assert.equals(1, fetches)
	end)

	it("is exposed as require('prs').statusline()", function()
		assert.equals("function", type(require("prs").statusline))
		require("prs").statusline()
		assert.equals(1, fetches)
	end)
end)
