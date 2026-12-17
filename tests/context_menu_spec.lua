local helpers = require("tests.helpers")
local actions = require("prs.actions")
local pr_api = require("prs.pr")
local view = require("prs.view")

describe("the <CR> menu follows the cursor", function()
	local restores, session, requested

	local function goto_text(text, col_text)
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		local row = helpers.find_row(lines, text)
		local col = col_text and lines[row + 1]:find(col_text, 1, true) - 1 or 0
		vim.api.nvim_win_set_cursor(0, { row + 1, col })
	end

	local function labels()
		return vim.tbl_map(function(i)
			return i.label
		end, actions.items(session))
	end

	local function count(list, value)
		return #vim.tbl_filter(function(v)
			return v == value
		end, list)
	end

	before_each(function()
		helpers.setup()
		requested = {}
		local server = helpers.pr()
		server.reviewers[1].state = "CHANGES_REQUESTED"
		server.threads[1].comments[1].url = "https://github.com/owner/repo/pull/7#discussion_r1"
		restores = {
			helpers.stub(pr_api, {
				fetch = function(_, _, cb)
					cb(vim.deepcopy(server), nil)
				end,
				request_review = function(repo, number, login, cb)
					table.insert(requested, { repo = repo, number = number, login = login })
					cb(true, nil)
				end,
			}),
		}
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
	end)

	after_each(function()
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	it("puts a row's action first and doesn't repeat it in its group", function()
		for text, first in pairs({
			["Assignees  "] = "Assignees",
			["Reviewers  "] = "Reviewers",
			["Labels  "] = "Labels",
			["Checks  "] = "Checks",
			["# Fix login"] = "Edit title",
			["Line 1"] = "Edit description",
		}) do
			goto_text(text)
			local l = labels()
			assert.equals(first, l[1], text)
			assert.equals(1, count(l, first), text)
		end
		goto_text("https://github.com/owner/repo/pull/7")
		assert.same({ "Open in browser", "Copy URL" }, vim.list_slice(labels(), 1, 2))
	end)

	it("keeps the default order elsewhere, without a separator on top", function()
		goto_text("## Review threads")
		local l = labels()
		assert.same({ "Diff", "Checks", "Checkout branch", "─────────── edit" }, vim.list_slice(l, 1, 4))
		assert.equals("Refresh", l[#l - 1])
		assert.equals("Search for stack", l[#l])
	end)

	it("offers to re-request a review on the handle of someone who reviewed", function()
		goto_text("Reviewers  ", "@alice")
		local items = actions.items(session)
		assert.equals("Re-request review", items[1].label)
		assert.equals("@alice · requested changes", items[1].desc)
		assert.equals("Reviewers", items[2].label)
		items[1].action()
		assert.same({ { repo = "owner/repo", number = 7, login = "alice" } }, requested)
	end)

	it("doesn't offer it on someone whose review is still requested, or beside the handles", function()
		goto_text("Reviewers  ", "@bob")
		assert.equals("Reviewers", labels()[1])
		goto_text("Reviewers  ")
		assert.equals("Reviewers", labels()[1])
	end)

	it("offers to apply a suggestion first, on its comment or its thread's header", function()
		session.pr.threads[1].comments[1].suggestions = {
			{ row = 1, original = { "x" }, context = {}, replacement = { "y" } },
		}
		goto_text("Why b?")
		assert.equals("Apply suggestion", labels()[1])
		goto_text("src/a.lua:12")
		assert.equals("Apply suggestion", labels()[1])
		goto_text("Done")
		assert.equals(0, count(labels(), "Apply suggestion"))
	end)

	it("offers to copy the URL of the comment under the cursor", function()
		goto_text("Why b?")
		local items = actions.items(session)
		local copy = vim.tbl_filter(function(i)
			return i.label == "Copy comment URL"
		end, items)[1]
		assert.truthy(copy)
		assert.equals("@alice", copy.desc)
	end)
end)
