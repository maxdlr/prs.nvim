local helpers = require("tests.helpers")
local compose = require("prs.compose")
local menu = require("prs.menu")
local pr_api = require("prs.pr")
local reply = require("prs.reply")
local view = require("prs.view")

local function keys(str)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(str, true, false, true), "xt", false)
end

local function is_float(win)
	return vim.api.nvim_win_get_config(win).relative ~= ""
end

local function float_lines()
	return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

describe("reply.quote", function()
	it("quotes the comment like GitHub's Quote reply, leaving room to answer", function()
		local lines = reply.quote({ author = "alice", body = "Looks good\n\nbut keep the query" })
		assert.same({ "> @alice: Looks good", ">", "> but keep the query", "", "" }, lines)
	end)
end)

describe("replying", function()
	local session, restores, confirms, sent, refreshed, notified, answer

	before_each(function()
		helpers.setup()
		compose._reset()
		restores, confirms, sent, refreshed, answer = {}, {}, {}, 0, { true, nil }
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		session = { repo = "owner/repo", number = 7, pr = helpers.pr() }
		table.insert(restores, helpers.stub(menu, {
			confirm = function(title, lines, label, on_confirm)
				table.insert(confirms, { title = title, lines = lines, label = label, on_confirm = on_confirm })
			end,
		}))
		table.insert(restores, helpers.stub(pr_api, {
			reply_to_thread = function(thread_id, body, cb)
				table.insert(sent, { thread = thread_id, body = body })
				cb(answer[1], answer[2])
			end,
			comment = function(repo, number, body, cb)
				table.insert(sent, { repo = repo, number = number, body = body })
				cb(answer[1], answer[2])
			end,
		}))
		table.insert(restores, helpers.stub(view, {
			refresh = function()
				refreshed = refreshed + 1
			end,
		}))
	end)

	after_each(function()
		vim.cmd("stopinsert")
		for _, win in ipairs(vim.api.nvim_list_wins()) do
			if is_float(win) then
				vim.api.nvim_win_close(win, true)
			end
		end
		for i = #restores, 1, -1 do
			restores[i]()
		end
		compose._reset()
	end)

	-- On the last line, where the compose puts the cursor.
	local function type_and_send(text)
		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, -2, -1, false, { text })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
		keys(compose.SEND_KEY)
	end

	it("opens a float titled with the thread, sends the reply in it on <C-CR> after confirming", function()
		local thread = session.pr.threads[1]
		reply.to_thread(session, thread)
		local win = vim.api.nvim_get_current_win()
		assert.is_true(is_float(win))
		assert.matches("Reply · src/a.lua:12", vim.api.nvim_win_get_config(win).title[1][1])

		type_and_send("Because the redirect needs it.")
		assert.equals(1, #confirms)
		assert.equals(0, #sent)
		assert.matches("Because the redirect", confirms[1].lines[1])

		confirms[1].on_confirm()
		assert.same({ { thread = "T1", body = "Because the redirect needs it." } }, sent)
		assert.is_false(vim.api.nvim_win_is_valid(win))
		assert.equals(1, refreshed)
	end)

	it("doesn't send on :w", function()
		reply.to_thread(session, session.pr.threads[1])
		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "text" })
		pcall(vim.cmd, "write")
		assert.equals(0, #confirms)
		assert.equals(0, #sent)
	end)

	it("posts a quote reply to a conversation comment", function()
		reply.to_comment(session, session.pr.comments[1])
		assert.same({ "> @alice: Looks good", "", "" }, float_lines())
		type_and_send("Thanks!")
		assert.equals("“Thanks!”", confirms[1].lines[1])
		confirms[1].on_confirm()
		assert.same({ repo = "owner/repo", number = 7, body = "> @alice: Looks good\n\nThanks!" }, sent[1])
	end)

	it("keeps the text as a draft when closed with q, and reopens it", function()
		local thread = session.pr.threads[1]
		reply.to_thread(session, thread)
		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "half written" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
		keys("q")
		assert.is_false(is_float(vim.api.nvim_get_current_win()))

		reply.to_thread(session, thread)
		assert.same({ "half written" }, float_lines())
	end)

	it("refuses to send nothing", function()
		reply.to_thread(session, session.pr.threads[1])
		keys("<Esc>" .. compose.SEND_KEY)
		assert.equals(0, #confirms)
		assert.matches("nothing to send", notified[#notified].message)
	end)

	it("keeps the float and its text when GitHub refuses", function()
		answer = { false, { category = "GraphQL Error", message = "Resource not accessible" } }
		reply.to_thread(session, session.pr.threads[1])
		local win = vim.api.nvim_get_current_win()
		type_and_send("still here")
		confirms[1].on_confirm()
		assert.is_true(vim.api.nvim_win_is_valid(win))
		assert.same({ "still here" }, float_lines())
		assert.equals("Resource not accessible", notified[#notified].message)
		assert.equals(0, refreshed)
	end)
end)

describe("the comment under the cursor", function()
	local restore

	before_each(function()
		helpers.setup()
		restore = helpers.stub(pr_api, {
			fetch = function(_, _, cb)
				cb(helpers.pr(), nil)
			end,
		})
	end)

	after_each(function()
		for _, buf in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_get_name(buf):match("^prs://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		restore()
	end)

	it("is found from anywhere in a conversation comment, not in a thread", function()
		view.open("owner/repo", 7, { quiet = true })
		helpers.wait_for(function()
			return view.session() ~= nil
		end)
		local session = view.session()
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		vim.api.nvim_win_set_cursor(0, { helpers.find_row(lines, "Looks good") + 1, 0 })
		assert.equals("alice", view.comment_at_cursor(session).author)
		vim.api.nvim_win_set_cursor(0, { helpers.find_row(lines, "Why b?") + 1, 0 })
		assert.is_nil(view.comment_at_cursor(session))
	end)
end)
