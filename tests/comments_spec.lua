local helpers = require("tests.helpers")
local actions = require("prs.actions")
local comments = require("prs.comments")
local compose = require("prs.compose")
local honcho = require("honcho")
local pr_api = require("prs.pr")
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

describe("comments.quote", function()
	it("quotes the comment like GitHub's Quote reply, leaving room to answer", function()
		local lines = comments.quote({ author = "alice", body = "Looks good\n\nbut keep the query" })
		assert.same({ "> @alice: Looks good", ">", "> but keep the query", "", "" }, lines)
	end)
end)

describe("writing comments", function()
	local session, restores, sent, refreshed, notified, answer

	before_each(function()
		helpers.setup()
		compose._reset()
		restores, sent, refreshed, answer = {}, {}, 0, { true, nil }
		local restore_notify
		notified, restore_notify = helpers.capture_notifications()
		table.insert(restores, restore_notify)
		session = { repo = "owner/repo", number = 7, pr = helpers.pr() }
		local function record(entry, cb)
			table.insert(sent, entry)
			cb(answer[1], answer[2])
		end
		table.insert(restores, helpers.stub(pr_api, {
			reply_to_thread = function(thread_id, body, cb)
				record({ thread = thread_id, body = body }, cb)
			end,
			comment = function(repo, number, body, cb)
				record({ repo = repo, number = number, body = body }, cb)
			end,
			edit_comment = function(comment, body, cb)
				record({ edit = comment.id, body = body }, cb)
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

	it("opens a float titled with the thread, and sends the reply in it on <C-CR>", function()
		comments.reply_to_thread(session, session.pr.threads[1])
		local win = vim.api.nvim_get_current_win()
		assert.is_true(is_float(win))
		assert.matches("Reply · src/a.lua:12", vim.api.nvim_win_get_config(win).title[1][1])

		type_and_send("Because the redirect needs it.")
		assert.same({ { thread = "T1", body = "Because the redirect needs it." } }, sent)
		assert.is_false(vim.api.nvim_win_is_valid(win))
		assert.equals(1, refreshed)
	end)

	it("highlights markdown without the markdown filetype, so markdown linters stay out", function()
		comments.reply_to_thread(session, session.pr.threads[1])
		assert.equals(compose.FILETYPE, vim.bo.filetype)
		local buf = vim.api.nvim_get_current_buf()
		assert.truthy(vim.treesitter.highlighter.active[buf] or vim.bo[buf].syntax == "markdown")
	end)

	it("turns completion off in the float", function()
		comments.reply_to_thread(session, session.pr.threads[1])
		assert.is_false(vim.b.completion)
		assert.is_true(vim.b.minicompletion_disable)
	end)

	it("doesn't send on :w", function()
		comments.reply_to_thread(session, session.pr.threads[1])
		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "text" })
		pcall(vim.cmd, "write")
		assert.equals(0, #sent)
	end)

	it("posts a quote reply to a conversation comment", function()
		comments.reply_to_comment(session, session.pr.comments[1])
		assert.same({ "> @alice: Looks good", "", "" }, float_lines())
		type_and_send("Thanks!")
		assert.same({ repo = "owner/repo", number = 7, body = "> @alice: Looks good\n\nThanks!" }, sent[1])
	end)

	it("keeps the text as a draft when closed with q, and reopens it", function()
		local thread = session.pr.threads[1]
		comments.reply_to_thread(session, thread)
		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "half written" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
		keys("q")
		assert.is_false(is_float(vim.api.nvim_get_current_win()))

		comments.reply_to_thread(session, thread)
		assert.same({ "half written" }, float_lines())
	end)

	it("refuses to send nothing", function()
		comments.reply_to_thread(session, session.pr.threads[1])
		keys("<Esc>" .. compose.SEND_KEY)
		assert.equals(0, #sent)
		assert.matches("nothing to send", notified[#notified].message)
	end)

	it("keeps the text as a draft when GitHub refuses, reopened by the next reply", function()
		answer = { false, { category = "GraphQL Error", message = "Resource not accessible" } }
		comments.reply_to_thread(session, session.pr.threads[1])
		local win = vim.api.nvim_get_current_win()
		type_and_send("still here")
		assert.is_false(vim.api.nvim_win_is_valid(win))
		local messages = table.concat(vim.tbl_map(function(n)
			return n.message
		end, notified), "\n")
		assert.matches("Resource not accessible", messages)
		assert.matches("text is kept", messages)
		assert.equals(0, refreshed)
		comments.reply_to_thread(session, session.pr.threads[1])
		assert.same({ "still here" }, float_lines())
	end)

	it("closes on send before GitHub answers, refusing a second send meanwhile", function()
		local pending
		table.insert(restores, helpers.stub(pr_api, {
			reply_to_thread = function(thread_id, body, cb)
				table.insert(sent, { thread = thread_id, body = body })
				pending = cb
			end,
		}))
		comments.reply_to_thread(session, session.pr.threads[1])
		local win = vim.api.nvim_get_current_win()
		type_and_send("async")
		assert.is_false(vim.api.nvim_win_is_valid(win))
		assert.is_false(is_float(vim.api.nvim_get_current_win()))

		comments.reply_to_thread(session, session.pr.threads[1])
		assert.is_false(is_float(vim.api.nvim_get_current_win()))
		assert.matches("still sending", notified[#notified].message)

		pending(true, nil)
		assert.equals(1, #sent)
		assert.equals(1, refreshed)
		comments.reply_to_thread(session, session.pr.threads[1])
		assert.same({ "" }, float_lines())
	end)

	it("edits a comment from its text as written, not as displayed", function()
		local comment = session.pr.comments[1]
		comment.mine = true
		comment.raw_body = '<img alt="logo" src="x"> Looks good'
		comments.edit(session, comment)
		assert.matches("Edit comment", vim.api.nvim_win_get_config(0).title[1][1])
		assert.same({ '<img alt="logo" src="x"> Looks good' }, float_lines())

		vim.cmd("stopinsert")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { '<img alt="logo" src="x"> Looks great' })
		keys(compose.SEND_KEY)
		assert.same({ { edit = "PRR_1", body = '<img alt="logo" src="x"> Looks great' } }, sent)
		assert.equals(1, refreshed)
	end)
end)

describe("the comment under the cursor", function()
	local restores, opened, session

	local function lines()
		return vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
	end
	local function goto_text(text)
		vim.api.nvim_win_set_cursor(0, { helpers.find_row(lines(), text) + 1, 0 })
	end
	local function labels()
		return vim.tbl_map(function(i)
			return i.label
		end, opened.items)
	end

	before_each(function()
		helpers.setup()
		opened = nil
		local server = helpers.pr()
		server.threads[1].comments[1].mine = true
		restores = {
			helpers.stub(pr_api, {
				fetch = function(_, _, cb)
					cb(vim.deepcopy(server), nil)
				end,
			}),
			helpers.stub(honcho, {
				menu = function(title, items)
					opened = { title = title, items = items }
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

	it("is found in a thread or the conversation, along with its thread", function()
		goto_text("Looks good")
		assert.equals("PRR_1", view.comment_at_cursor(session).id)
		assert.is_nil(view.thread_at_cursor(session))
		goto_text("Why b?")
		assert.equals("PRRC_1", view.comment_at_cursor(session).id)
		assert.equals("T1", view.thread_at_cursor(session).id)
		goto_text("```diff")
		assert.is_nil(view.comment_at_cursor(session))
		assert.equals("T1", view.thread_at_cursor(session).id)
	end)

	it("offers Edit comment… on your own comments only", function()
		goto_text("Why b?")
		actions.open(session)
		assert.same({ "Reply…", "Edit comment…", "Resolve thread" }, vim.list_slice(labels(), 1, 3))
		goto_text("Looks good")
		actions.open(session)
		assert.equals("Reply…", labels()[1])
		assert.is_false(vim.tbl_contains(labels(), "Edit comment…"))
	end)
end)
