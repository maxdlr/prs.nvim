local helpers = require("tests.helpers")
local hover = require("prs.hover")
local pr_api = require("prs.pr")
local view = require("prs.view")

local function floats()
	return vim.tbl_filter(function(win)
		return vim.api.nvim_win_get_config(win).relative ~= ""
	end, vim.api.nvim_list_wins())
end

local function float_lines()
	local win = floats()[1]
	return win and vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false) or {}
end

local function press_k()
	vim.api.nvim_feedkeys("K", "xt", false)
end

describe("PR link hover", function()
	local session, fetched, restores, other

	before_each(function()
		helpers.setup()
		hover._reset()
		local _, restore_notify = helpers.capture_notifications()
		fetched = {}
		other = helpers.pr({
			repo = "acme/api",
			number = 42,
			title = "Add rate limiting",
			body = table.concat(vim.tbl_map(tostring, vim.fn.range(1, 20)), "\n"),
			is_draft = true,
			url = "https://github.com/acme/api/pull/42",
		})
		local current = helpers.pr({ body = "Depends on https://github.com/acme/api/pull/42/files first" })
		restores = {
			restore_notify,
			helpers.stub(pr_api, {
				fetch = function(repo, number, cb)
					table.insert(fetched, repo .. "#" .. number)
					cb(vim.deepcopy(repo == "acme/api" and other or current), nil)
				end,
			}),
		}
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		session = view.session()
		fetched = {}
	end)

	after_each(function()
		for _, win in ipairs(floats()) do
			vim.api.nvim_win_close(win, true)
		end
		vim.api.nvim_buf_delete(session.buf, { force = true })
		for i = #restores, 1, -1 do
			restores[i]()
		end
	end)

	it("reads the repo and number of any PR link", function()
		assert.same({ "acme/api", 42 }, { hover.parse_url("https://github.com/acme/api/pull/42/files#diff-1") })
		assert.is_nil(hover.parse_url("https://github.com/acme/api/issues/42"))
	end)

	it("shows the linked PR's title, state and a cut description on K", function()
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		local row = helpers.find_row(lines, "acme/api/pull/42")
		vim.api.nvim_win_set_cursor(0, { row + 1, lines[row + 1]:find("https") + 5 })
		press_k()
		assert.is_true(helpers.wait_for(function()
			return float_lines()[1] == "# Add rate limiting"
		end))
		assert.same({ "acme/api#42" }, fetched)
		local text = table.concat(float_lines(), "\n")
		assert.truthy(text:find("#42  main ← fix-login", 1, true))
		assert.truthy(text:find("\n8\n…", 1, true))
		assert.falsy(text:find("\n9\n", 1, true))
		assert.equals(session.buf, vim.api.nvim_get_current_buf())
		local float_buf = vim.api.nvim_win_get_buf(floats()[1])
		assert.truthy(vim.treesitter.highlighter.active[float_buf] or vim.bo[float_buf].syntax == "markdown")

		press_k()
		assert.is_true(helpers.wait_for(function()
			return vim.api.nvim_get_current_win() == floats()[1]
		end))
		assert.same({ "acme/api#42" }, fetched)
	end)

	it("leaves K alone off a PR link", function()
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		assert.equals("K", vim.fn.maparg("K", "n", false, true).callback())
	end)
end)
