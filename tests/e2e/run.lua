-- `make e2e`: reads real GitHub data (needs `gh auth login`). Every write (pr edit,
-- ready, checkout, create, merge, close, GraphQL mutations) is intercepted and recorded
-- instead, so write flows run end to end and assert the exact command they'd send.
-- Nothing on GitHub is modified. Targets: PRS_E2E_THREADS (default neovim/neovim#42378,
-- public, with review threads) and PRS_E2E_REPO (default ../airtable.nvim).

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.cmd("runtime plugin/prs.lua")

local THREADS_REPO, THREADS_PR = (vim.env.PRS_E2E_THREADS or "neovim/neovim#42378"):match("^(.+)#(%d+)$")
THREADS_PR = tonumber(THREADS_PR)
local OWN_REPO_DIR = vim.env.PRS_E2E_REPO or vim.fn.fnamemodify(root .. "/../airtable.nvim", ":p"):gsub("/$", "")

require("snacks").setup({ picker = { enabled = true }, notifier = { enabled = false } })
require("prs").setup({ autosave = { debounce_ms = 50 } })

local gh = require("prs.gh")
local view = require("prs.view")

local WRITES = { edit = true, ready = true, checkout = true, create = true, merge = true, close = true, comment = true, review = true }
local intercepted = {}
local real_system = gh.system
gh.system = function(cmd, opts, on_exit)
	local is_write = cmd[1] == "gh" and cmd[2] == "pr" and WRITES[cmd[3]]
	-- `gh api` with a method other than GET would write too.
	for i, arg in ipairs(cmd) do
		if (arg == "-X" or arg == "--method") and cmd[i + 1] ~= "GET" then
			is_write = true
		end
	end
	-- GraphQL mutations (resolve/unresolve a thread, reply in one) go through `gh api
	-- graphql` like reads do: catch them by their query, and answer like GitHub would.
	local stdout = ""
	for i, arg in ipairs(cmd) do
		if arg:match("^query=%s*mutation") then
			is_write = true
			local name = arg:match("(%a+)%(input:") or "unknown"
			local id = ""
			for j = i, #cmd do
				id = cmd[j]:match("^id=(.+)$") or id
			end
			-- One payload fits every mutation sent: each reads only its own field.
			local node = { id = id ~= "" and id or "e2e" }
			stdout = vim.json.encode({
				data = {
					[name] = {
						thread = { id = id, isResolved = name == "resolveReviewThread" },
						comment = node,
						issueComment = node,
						pullRequestReview = node,
						pullRequestReviewComment = node,
					},
				},
			})
		end
	end
	if not is_write then
		return real_system(cmd, opts, on_exit)
	end
	table.insert(intercepted, { cmd = vim.deepcopy(cmd), stdin = opts and opts.stdin })
	local result = { code = 0, stdout = stdout, stderr = "" }
	if on_exit then
		vim.schedule(function()
			on_exit(result)
		end)
		return
	end
	return {
		wait = function()
			return result
		end,
	}
end

local notes = {}
local original_notify = vim.notify
vim.notify = function(message, level, o)
	table.insert(notes, { message = tostring(message), level = level or 2, title = o and o.title })
end

local passed, failed = 0, 0
local function log(...)
	io.stdout:write(table.concat(vim.tbl_map(tostring, { ... }), " ") .. "\n")
end

local function wait_for(fn, ms)
	return vim.wait(ms or 20000, function()
		local ok, result = pcall(fn)
		return ok and result
	end, 30)
end

local function check(name, fn)
	notes = {}
	intercepted = {}
	local ok, err = xpcall(fn, debug.traceback)
	for _, p in ipairs(Snacks.picker.get()) do
		p:close()
	end
	vim.wait(30)
	if ok then
		passed = passed + 1
		log("  \27[32m✓\27[0m " .. name)
	else
		failed = failed + 1
		log("  \27[31m✗\27[0m " .. name)
		log("    " .. tostring(err):gsub("\n", "\n    "))
	end
end

local function expect(cond, message)
	if not cond then
		error(message or "expectation failed", 2)
	end
end

local function eq(actual, expected, what)
	if not vim.deep_equal(actual, expected) then
		error(string.format("%s: expected %s, got %s", what or "value", vim.inspect(expected), vim.inspect(actual)), 2)
	end
end

local function lines(buf)
	return vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false)
end

local function find_row(text, buf)
	for i, line in ipairs(lines(buf)) do
		if line:find(text, 1, true) then
			return i - 1
		end
	end
end

local function picker(min)
	local p
	wait_for(function()
		p = Snacks.picker.get()[1]
		return p and p:count() >= (min or 1)
	end, 20000)
	return p
end

local function errors()
	return vim.tbl_filter(function(n)
		return n.level >= vim.log.levels.ERROR
	end, notes)
end

local function key(str)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(str, true, false, true), "xt", false)
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
end

local function cmdline(cmd)
	return table.concat(cmd, " ")
end

log(string.format("prs.nvim e2e · %s#%d · %s", THREADS_REPO, THREADS_PR, OWN_REPO_DIR))
vim.fn.chdir(root)

local threads_buf

log("\nPR buffer (" .. THREADS_REPO .. "#" .. THREADS_PR .. ")")

check(":e prs://… fetches and renders the PR", function()
	vim.cmd("edit prs://" .. THREADS_REPO .. "/" .. THREADS_PR)
	expect(wait_for(function()
		return view.session() ~= nil
	end), "no session")
	threads_buf = vim.api.nvim_get_current_buf()
	local l = lines()
	expect(l[1]:match("^# .+"), "title line: " .. l[1])
	expect(find_row("#" .. THREADS_PR .. "  "), "meta line")
	expect(find_row("## Description"), "description")
	expect(find_row("## Review threads"), "threads section")
	expect(find_row("## Conversation"), "conversation")
	eq(vim.bo.filetype, "prs", "filetype")
	eq(#errors(), 0, "errors")
	log("    " .. l[1] .. "  ·  " .. #lines() .. " lines, " .. #view.session().pr.threads .. " threads")
end)

check("]t walks the review threads and finds the one under the cursor", function()
	vim.api.nvim_win_set_cursor(0, { 1, 0 })
	local seen = {}
	for _ = 1, #view.session().pr.threads do
		key("]t")
		local thread = view.thread_at_cursor(view.session())
		expect(thread, "no thread at row " .. vim.api.nvim_win_get_cursor(0)[1])
		table.insert(seen, thread.id)
	end
	eq(#seen, #view.session().pr.threads, "threads visited")
	key("[t")
	expect(view.thread_at_cursor(view.session()).id == seen[#seen - 1] or #seen == 1, "[t goes back")
end)

check("the title is editable, read-only text is not", function()
	vim.api.nvim_win_set_cursor(0, { 1, 3 })
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
	expect(vim.bo.modifiable, "title not modifiable")
	vim.api.nvim_win_set_cursor(0, { find_row("## Review threads") + 1, 0 })
	vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
	expect(not vim.bo.modifiable, "threads section modifiable")
end)

check("gf on a thread opens a read-only snapshot of its file (not a clone of this repo)", function()
	local session = view.session()
	local thread = session.pr.threads[1]
	vim.api.nvim_win_set_cursor(0, { 1, 0 })
	key("]t")
	key("gf")
	expect(wait_for(function()
		return vim.api.nvim_buf_get_name(0):match("/blob/")
	end), "no snapshot opened")
	local name = vim.api.nvim_buf_get_name(0)
	expect(name:find(thread.path, 1, true), "snapshot of the wrong file: " .. name)
	eq(vim.api.nvim_win_get_cursor(0)[1], thread.line or thread.original_line, "cursor line")
	expect(not vim.bo.modifiable, "snapshot modifiable")
	expect(vim.api.nvim_buf_line_count(0) > 10, "snapshot looks empty")
	-- The snapshot is the file at the PR head: the hunk's last line is at the thread's line.
	local hunk_last = require("prs.render").hunk_tail(thread.diff_hunk, 1)[1]:sub(2)
	eq(vim.api.nvim_get_current_line(), hunk_last, "line under cursor matches the diff hunk")
	log("    " .. name)
	vim.api.nvim_set_current_buf(threads_buf)
end)

check("za collapses an open thread and expands it back", function()
	local session = view.session(threads_buf)
	vim.api.nvim_set_current_buf(threads_buf)
	local thread
	for _, t in ipairs(session.pr.threads) do
		if not t.is_resolved then
			thread = t
			break
		end
	end
	expect(thread, "no open thread on this PR")
	local function goto_header()
		for _, section in ipairs(session.sections) do
			if section.thread and section.thread.id == thread.id then
				local row = vim.api.nvim_buf_get_extmark_by_id(session.buf, view.SECTION_NS, section.mark, {})[1]
				vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
			end
		end
	end
	goto_header()
	local function folded()
		return vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]) ~= -1
	end
	expect(not folded(), "open thread not expanded: " .. vim.api.nvim_get_current_line())
	key("za")
	expect(folded(), "not collapsed: " .. vim.api.nvim_get_current_line())
	key("za")
	expect(not folded(), "not expanded back")
end)

check("Resolve thread sends the mutation (intercepted), then collapses and marks it", function()
	local session = view.session(threads_buf)
	vim.api.nvim_set_current_buf(threads_buf)
	vim.api.nvim_win_set_cursor(0, { 1, 0 })
	key("]t")
	local thread = view.thread_at_cursor(session)
	expect(thread and not thread.is_resolved, "first thread should be open")
	local open_before = #vim.tbl_filter(function(t)
		return not t.is_resolved
	end, session.pr.threads)

	key("<CR>")
	local p = picker(5)
	eq(p:items()[2].menu_item.label, "Resolve thread", "second menu item")
	p.list:view(2)
	p:action("confirm")
	expect(wait_for(function()
		return #intercepted > 0 and vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]) ~= -1
	end, 5000), "thread not collapsed after resolving")

	local sent = cmdline(intercepted[1].cmd)
	expect(sent:match("resolveReviewThread") and not sent:match("unresolve"), "mutation: " .. sent)
	expect(sent:find("id=" .. thread.id, 1, true), "thread id not sent")
	expect(find_row(string.format("%d open · ", open_before - 1)), "section counts not updated")
	log("    " .. vim.api.nvim_get_current_line())
end)

check("Unresolve thread on the collapsed thread reopens and expands it", function()
	local session = view.session(threads_buf)
	local thread = view.thread_at_cursor(session)
	expect(thread and thread.is_resolved, "cursor should still be on the resolved thread")
	key("<CR>")
	local p = picker(5)
	eq(p:items()[2].menu_item.label, "Unresolve thread", "second menu item")
	p.list:view(2)
	p:action("confirm")
	expect(wait_for(function()
		return #intercepted > 0 and vim.fn.foldclosed(vim.api.nvim_win_get_cursor(0)[1]) == -1
	end, 5000), "thread not expanded after unresolving")
	expect(cmdline(intercepted[1].cmd):match("unresolveReviewThread"), "mutation")
end)

-- Types `text` on the last line of the current compose float and sends it.
local function send_reply(text)
	vim.api.nvim_buf_set_lines(0, -2, -1, false, { text })
	key("<Esc><C-CR>")
	expect(wait_for(function()
		return #intercepted > 0
	end, 5000), "nothing sent")
	expect(wait_for(function()
		return vim.api.nvim_get_current_buf() == threads_buf
	end, 5000), "compose not closed after sending")
end

check("Reply… on a thread sends the threaded reply mutation (intercepted)", function()
	local session = view.session(threads_buf)
	vim.api.nvim_set_current_buf(threads_buf)
	vim.api.nvim_win_set_cursor(0, { 1, 0 })
	key("]t")
	local thread = view.thread_at_cursor(session)
	require("prs.comments").reply_to_thread(session, thread)
	send_reply("e2e reply")
	local sent = cmdline(intercepted[1].cmd)
	expect(sent:match("addPullRequestReviewThreadReply"), "mutation: " .. sent)
	expect(sent:find("thread=" .. thread.id, 1, true), "thread id not sent")
	expect(sent:find("body=e2e reply", 1, true), "body not sent")
end)

check("Reply… on a conversation comment posts a quote reply through stdin (intercepted)", function()
	local session = view.session(threads_buf)
	vim.api.nvim_set_current_buf(threads_buf)
	local comment = session.pr.comments[1]
	expect(comment, "no conversation comment on this PR")
	require("prs.comments").reply_to_comment(session, comment)
	send_reply("e2e answer")
	local last = intercepted[#intercepted]
	eq(cmdline(last.cmd), string.format("gh pr comment %d -R %s --body-file -", THREADS_PR, THREADS_REPO), "command")
	expect(vim.startswith(last.stdin, "> @" .. comment.author .. ": "), "not a quote: " .. last.stdin)
	expect(vim.endswith(last.stdin, "e2e answer"), "answer missing: " .. last.stdin)
end)

-- Not the viewer's comment (the PR is someone else's): the edit is intercepted anyway,
-- so it only checks the mutation it would send for a real comment id.
check("Edit comment… sends the update mutation of the comment's type (intercepted)", function()
	local session = view.session(threads_buf)
	vim.api.nvim_set_current_buf(threads_buf)
	local comment = session.pr.threads[1].comments[1]
	require("prs.comments").edit(session, comment, session.pr.threads[1])
	eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.split(comment.raw_body, "\n", { plain = true }), "starts from")
	send_reply("e2e edit")
	local sent = cmdline(intercepted[1].cmd)
	expect(sent:match("updatePullRequestReviewComment%(input: { pullRequestReviewCommentId: %$id"), "mutation: " .. sent)
	expect(sent:find("id=" .. comment.id, 1, true), "comment id not sent")
end)

check("<CR> menu offers the PR actions (merge/close only on an open PR)", function()
	vim.api.nvim_win_set_cursor(0, { 3, 0 })
	key("<CR>")
	local p = picker(8)
	expect(p, "no menu")
	local labels = vim.tbl_map(function(i)
		return i.menu_item.label
	end, p:items())
	for _, want in ipairs({ "Diff", "Checks", "Checkout branch", "Assignees", "Reviewers", "Labels", "Base branch", "Refresh" }) do
		expect(vim.tbl_contains(labels, want), "missing " .. want)
	end
	local is_open = view.session(threads_buf).pr.state == "OPEN"
	for _, label in ipairs({ "Merge…", "Close PR…" }) do
		eq(vim.tbl_contains(labels, label), is_open, label .. " offered")
	end
end)

check("Checks lists the real check runs, failures first", function()
	local session = view.session(threads_buf)
	require("prs.checks").open(session)
	local p = picker(1)
	expect(p, "no checks picker")
	eq(p:count(), #session.pr.checks, "checks listed")
	log("    " .. p:count() .. " checks")
end)

log("\nReview diff")

check("the diff picker lists every hunk, with thread counts", function()
	vim.cmd("PrsDiff")
	local p = picker(2)
	expect(p, "no diff picker")
	local with_threads = vim.tbl_filter(function(i)
		return #i.threads > 0
	end, p:items())
	expect(#with_threads > 0, "no hunk carries a thread")
	log(string.format("    %d hunks, %d with threads", p:count(), #with_threads))
end)

check("the preview shows the hunk and its threads", function()
	vim.cmd("PrsDiff")
	local p = picker(2)
	for idx, item in ipairs(p:items()) do
		if #item.threads > 0 then
			p.list:view(idx)
			break
		end
	end
	expect(wait_for(function()
		local l = vim.api.nvim_buf_get_lines(p.preview.win.buf, 0, -1, false)
		return l[1] and l[1]:match("^@@") and table.concat(l, "\n"):match("━━ 💬")
	end, 5000), "preview lacks hunk or threads")
end)

check("<CR> on a hunk opens the file at the PR head, at the first change", function()
	vim.cmd("PrsDiff")
	local p = picker(2)
	local item = p:items()[1]
	p.list:view(1)
	p:action("confirm")
	expect(wait_for(function()
		return vim.api.nvim_buf_get_name(0):find(item.hunk.file, 1, true)
	end), "file not opened")
	eq(vim.api.nvim_win_get_cursor(0)[1], item.hunk.line, "cursor line")
	-- The first "+" line of the hunk is what's at that line.
	for _, l in ipairs(item.hunk.lines) do
		if l:sub(1, 1) == "+" then
			eq(vim.api.nvim_get_current_line(), l:sub(2), "line under cursor")
			break
		end
	end
	vim.api.nvim_set_current_buf(threads_buf)
end)

check("deep search (--) matches inside hunks", function()
	vim.cmd("PrsDiff")
	local p = picker(2)
	local total = p:count()
	-- A distinctive added line: blank or common context would match every hunk.
	local probe
	for _, l in ipairs(p:items()[1].hunk.lines) do
		if l:sub(1, 1) == "+" and #vim.trim(l) > 12 then
			probe = vim.trim(l:sub(2)):sub(1, 30)
			break
		end
	end
	expect(probe, "no added line to search for")
	p.input:set("--" .. probe)
	p:find({ refresh = false })
	-- p:count() is the total; the filtered count is the list's.
	expect(wait_for(function()
		return p.list:count() >= 1 and p.list:count() < total
	end, 5000), "deep search didn't narrow (" .. p.list:count() .. "/" .. total .. ")")
	log(string.format('    "--%s" → %d/%d hunks', probe, p.list:count(), total))
end)

log("\nYour repo (" .. OWN_REPO_DIR .. ")")

if not vim.uv.fs_stat(OWN_REPO_DIR) then
	log("  - skipped: no clone at " .. OWN_REPO_DIR)
else
	vim.fn.chdir(OWN_REPO_DIR)
	local own_repo, own_pr

	check("context resolves the repo, branch and PR of the cwd", function()
		local current
		require("prs.context").current(function(c)
			current = c
		end)
		expect(wait_for(function()
			return current
		end), "no context")
		own_repo = current.repo.name
		log(string.format("    %s on %s, PR: %s", own_repo, current.branch, tostring(current.number)))
	end)

	check("launcher shows the configured actions", function()
		vim.cmd("Prs")
		local p = picker(5)
		local labels = vim.tbl_map(function(i)
			return i.menu_item.label
		end, p:items())
		eq(labels[1], "Create", "first action")
		expect(vim.tbl_contains(labels, "List · Review requested"), "review list")
	end)

	check("a list with state=all shows real PRs and previews them", function()
		require("prs.config").options.lists[1] = { name = "All", state = "all" }
		vim.cmd("PrsList All")
		local p = picker(1)
		expect(p, "no PR in the list")
		own_pr = p:items()[1].pr
		expect(wait_for(function()
			local l = vim.api.nvim_buf_get_lines(p.preview.win.buf, 0, 1, false)[1] or ""
			return l:match("^# ")
		end, 15000), "preview never loaded")
		log(string.format("    %d PR(s), first #%d %s", p:count(), own_pr.number, own_pr.title))
		p:action("confirm")
		expect(wait_for(function()
			return view.session() and view.session().number == own_pr.number
		end), "PR buffer not opened from the list")
	end)

	if own_pr then
		check("editing the title autosaves through `gh pr edit` (intercepted)", function()
			local session = view.session()
			vim.api.nvim_win_set_cursor(0, { 1, #lines()[1] })
			vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
			key("A (e2e)<Esc>")
			expect(wait_for(function()
				return #intercepted > 0
			end, 5000), "no save")
			eq(
				cmdline(intercepted[1].cmd),
				string.format("gh pr edit %d -R %s --title %s (e2e)", own_pr.number, own_repo, session.pr.title:gsub(" %(e2e%)$", "")),
				"save command"
			)
			expect(wait_for(function()
				return session.status == "saved"
			end, 5000), "status " .. tostring(session.status))
		end)

		check("editing the description sends it through stdin (intercepted)", function()
			local session = view.session()
			local body_region
			for _, r in ipairs(session.regions) do
				if r.field == "body" then
					body_region = r
				end
			end
			local _, _, er, ec = require("prs.regions").range(session.buf, body_region)
			vim.api.nvim_win_set_cursor(0, { er + 1, ec })
			vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
			key("a<CR>e2e line<Esc>")
			vim.cmd("write")
			expect(#intercepted > 0, "no save")
			local last = intercepted[#intercepted]
			eq(cmdline(last.cmd), string.format("gh pr edit %d -R %s --body-file -", own_pr.number, own_repo), "save command")
			expect(last.stdin:match("e2e line$"), "stdin: " .. tostring(last.stdin))
		end)

		check("Assignees opens with the repo's users, current ones preselected", function()
			local session = view.session()
			require("prs.actions").edit_assignees(session)
			local p = picker(1)
			expect(p, "no assignee picker")
			expect(wait_for(function()
				return #p:selected() == #session.pr.assignees
			end, 3000), "preselection")
			log(string.format("    %d user(s), %d preselected", p:count(), #p:selected()))
		end)

		check("Labels and Base branch open with real choices", function()
			local session = view.session()
			require("prs.actions").edit_labels(session)
			local p = picker(1)
			expect(p, "no labels picker")
			p:close()
			require("prs.actions").edit_base(session)
			p = picker(1)
			expect(p, "no branch picker")
			log("    base choices: " .. p:count())
		end)

		check("draft toggle sends `gh pr ready` (intercepted)", function()
			local session = view.session()
			require("prs.actions").toggle_draft(session)
			expect(wait_for(function()
				return #intercepted > 0
			end, 5000), "nothing sent")
			local expected = string.format("gh pr ready %d -R %s", own_pr.number, own_repo)
			if not session.pr.is_draft then
				expected = expected .. " --undo"
			end
			eq(cmdline(intercepted[1].cmd), expected, "draft command")
		end)
	end

	check("View on a branch without PR explains why", function()
		require("prs.launcher").view()
		expect(wait_for(function()
			return #notes > 0
		end), "no message")
		local message = notes[#notes].message
		log("    " .. message)
	end)
end

vim.notify = original_notify
log(string.format("\n%d passed, %d failed", passed, failed))
-- Unsaved edits must not reach GitHub on exit: everything above was intercepted, and
-- the buffers are wiped before quitting so VimLeavePre has nothing to flush.
for _, buf in ipairs(vim.api.nvim_list_bufs()) do
	if vim.api.nvim_buf_get_name(buf):match("^prs://") then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
	end
end
os.exit(failed == 0 and 0 or 1)
