local compose = require("prs.compose")
local pr_api = require("prs.pr")
local render = require("prs.render")

local M = {}

local function view()
	return require("prs.view")
end

local CAVEAT = "It can't be edited or deleted from here."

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
function M.to_thread(session, thread)
	local location = render.thread_location(thread)
	compose.open({
		key = "thread:" .. thread.id,
		title = "Reply · " .. location,
		confirm = {
			title = "Reply on " .. location,
			lines = { "Posts it to this review thread, on GitHub right now.", CAVEAT },
			label = "Yes, send",
		},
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
function M.to_comment(session, comment)
	local pr = session.pr
	compose.open({
		key = "comment:" .. (comment.url or string.format("%s#%d:%s", pr.repo, pr.number, comment.created_at)),
		title = "Reply to @" .. comment.author,
		lines = M.quote(comment),
		confirm = {
			title = "Reply to @" .. comment.author,
			lines = { string.format("Posts a new comment on #%d, on GitHub right now.", pr.number), CAVEAT },
			label = "Yes, send",
		},
		send = function(body, done)
			pr_api.comment(pr.repo, pr.number, body, function(ok, err)
				done(ok)
				view().after_write(session, "reply posted")(ok, err)
			end)
		end,
	})
end

return M
