-- Writing comments: replies, and edits of the viewer's own comments. All go through
-- the compose float; the PR buffer reloads once GitHub has them.

local compose = require("prs.compose")
local pr_api = require("prs.pr")
local render = require("prs.render")

local M = {}

local function view()
	return require("prs.view")
end

---GitHub's "Quote reply": the comment quoted, then room for the answer.
---@param comment PrsComment
---@return string[]
function M.quote(comment)
	local lines = {}
	for i, line in ipairs(vim.split(comment.body, "\n", { plain = true })) do
		local text = i == 1 and ("@" .. comment.author .. ": " .. line) or line
		table.insert(lines, text == "" and ">" or ("> " .. text))
	end
	vim.list_extend(lines, { "", "" })
	return lines
end

---Threaded: the reply lands in the review thread itself.
---@param session PrsSession
---@param thread PrsThread
function M.reply_to_thread(session, thread)
	local location = render.thread_location(thread)
	compose.open({
		key = "reply:" .. thread.id,
		title = "Reply · " .. location,
		send = function(body, done)
			pr_api.reply_to_thread(thread.id, body, function(ok, err)
				done(ok)
				view().after_write(session, "reply posted on " .. location)(ok, err)
			end)
		end,
	})
end

---The conversation has no threads: a new comment quoting the one replied to.
---@param session PrsSession
---@param comment PrsComment
function M.reply_to_comment(session, comment)
	local pr = session.pr
	compose.open({
		key = "reply:" .. comment.id,
		title = "Reply to @" .. comment.author,
		lines = M.quote(comment),
		send = function(body, done)
			pr_api.comment(pr.repo, pr.number, body, function(ok, err)
				done(ok)
				view().after_write(session, "reply posted")(ok, err)
			end)
		end,
	})
end

---Starts from the comment as written (not as displayed: that drops its HTML).
---@param session PrsSession
---@param comment PrsComment one of the viewer's
---@param thread PrsThread? the review thread it's in
function M.edit(session, comment, thread)
	compose.open({
		key = "edit:" .. comment.id,
		title = thread and ("Edit · " .. render.thread_location(thread)) or "Edit comment",
		lines = vim.split(comment.raw_body, "\n", { plain = true }),
		verb = "save",
		send = function(body, done)
			pr_api.edit_comment(comment, body, function(ok, err)
				done(ok)
				view().after_write(session, "comment updated")(ok, err)
			end)
		end,
	})
end

return M
