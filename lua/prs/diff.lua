local files = require("prs.files")
local markup = require("prs.markup")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

---@class PrsHunk
---@field file string head-side path (the old one for a deleted file)
---@field old_path string?
---@field status 'added'|'deleted'|'renamed'|'modified'
---@field header string? "@@ -a,b +c,d @@", nil for binary and rename-only changes
---@field lines string[] header + body
---@field old_start integer
---@field old_count integer
---@field new_start integer
---@field new_count integer
---@field line integer head-side line of the first change (old-side for a deleted file)
---@field adds integer
---@field dels integer

local function strip_prefix(path)
	if path == "/dev/null" then
		return nil
	end
	return (path:gsub("^[ab]/", ""))
end

---@param text string unified diff, as `gh pr diff` prints it
---@return PrsHunk[] in file order
function M.parse(text)
	local hunks = {}
	local file ---@type table?
	local hunk ---@type PrsHunk?
	local new_line, old_line

	-- Binary, rename-only and mode-only changes have no hunk: still listed.
	local function finish_file()
		if file and file.hunk_count == 0 then
			table.insert(hunks, {
				file = file.new_path or file.old_path,
				old_path = file.old_path,
				status = file.status,
				lines = { file.binary and "(binary file)" or "(no textual changes)" },
				old_start = 1,
				old_count = 0,
				new_start = 1,
				new_count = 0,
				line = 1,
				adds = 0,
				dels = 0,
			})
		end
	end

	for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
		local a, b = line:match("^diff %-%-git a/(.-) b/(.*)$")
		if a then
			finish_file()
			hunk = nil
			file = { old_path = a, new_path = b, status = a ~= b and "renamed" or "modified", hunk_count = 0 }
		elseif file and not hunk and line:match("^new file mode") then
			file.status = "added"
		elseif file and not hunk and line:match("^deleted file mode") then
			file.status = "deleted"
		elseif file and not hunk and line:match("^rename to ") then
			file.status = "renamed"
		elseif file and not hunk and line:match("^Binary files") then
			file.binary = true
		-- Only outside a hunk: inside one, "--- x" is a deleted line "-- x".
		elseif file and line:match("^%-%-%- ") and not hunk then
			file.old_path = strip_prefix(line:sub(5)) or file.old_path
			if line:sub(5) == "/dev/null" then
				file.status = "added"
			end
		elseif file and line:match("^%+%+%+ ") and not hunk then
			local path = strip_prefix(line:sub(5))
			if path then
				file.new_path = path
			else
				file.status = "deleted"
				file.new_path = nil
			end
		elseif file and line:match("^@@") then
			local os_, oc, ns, nc = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
			if os_ then
				file.hunk_count = file.hunk_count + 1
				hunk = {
					file = file.new_path or file.old_path,
					old_path = file.old_path,
					status = file.status,
					header = line,
					lines = { line },
					old_start = tonumber(os_),
					old_count = oc == "" and 1 or tonumber(oc),
					new_start = tonumber(ns),
					new_count = nc == "" and 1 or tonumber(nc),
					adds = 0,
					dels = 0,
				}
				new_line, old_line = hunk.new_start, hunk.old_start
				table.insert(hunks, hunk)
			end
		elseif hunk then
			local prefix = line:sub(1, 1)
			if prefix == "+" then
				hunk.adds = hunk.adds + 1
				hunk.line = hunk.line or new_line
				new_line = new_line + 1
			elseif prefix == "-" then
				hunk.dels = hunk.dels + 1
				hunk.line = hunk.line or (file.status == "deleted" and old_line or math.max(new_line, 1))
				old_line = old_line + 1
			elseif prefix == " " then
				new_line = new_line + 1
				old_line = old_line + 1
			elseif prefix ~= "\\" then
				hunk = nil
			end
			if hunk then
				table.insert(hunk.lines, line)
			end
		end
	end
	finish_file()

	for _, h in ipairs(hunks) do
		h.line = h.line or h.new_start
		while #h.lines > 1 and h.lines[#h.lines] == "" do
			table.remove(h.lines)
		end
	end
	return hunks
end

---Outdated threads have no current line, so they're in no hunk.
---@param hunk PrsHunk
---@param threads PrsThread[]
---@return PrsThread[]
function M.threads_in(hunk, threads)
	local found = {}
	for _, thread in ipairs(threads) do
		if thread.path == hunk.file and thread.line then
			local start, count = hunk.new_start, hunk.new_count
			if thread.diff_side == "LEFT" then
				start, count = hunk.old_start, hunk.old_count
			end
			if thread.line >= start and thread.line < start + math.max(count, 1) then
				table.insert(found, thread)
			end
		end
	end
	return found
end

---GitHub's anchor for a file and line in the "Files changed" tab.
---@param pr PrsPullRequest
---@param hunk PrsHunk
---@return string
function M.web_url(pr, hunk)
	return string.format("%s/files#diff-%sR%d", pr.url, vim.fn.sha256(hunk.file), hunk.line)
end

local STATUS_ICONS = {
	added = { "A", "DiagnosticOk" },
	deleted = { "D", "DiagnosticError" },
	renamed = { "R", "DiagnosticInfo" },
	modified = { "M", "DiagnosticWarn" },
}

local DEEP_SEARCH_PREFIX = "--"

-- Snacks matches on `text` (the path) only. A query starting with `--` searches the
-- hunks' contents instead.
---@param picker snacks.Picker
local function patch_matcher_for_deep_search(picker)
	local matcher = picker.matcher
	local original_match = matcher.match
	local DEFAULT_SCORE = require("snacks.picker.core.matcher").DEFAULT_SCORE
	matcher.match = function(self, item)
		local pattern = self.pattern or ""
		if pattern:sub(1, #DEEP_SEARCH_PREFIX) == DEEP_SEARCH_PREFIX then
			local query = vim.trim(pattern:sub(#DEEP_SEARCH_PREFIX + 1)):lower()
			if query == "" then
				return DEFAULT_SCORE
			end
			item._content = item._content or table.concat(item.hunk.lines, "\n"):lower()
			return item._content:find(query, 1, true) and DEFAULT_SCORE or 0
		end
		return original_match(self, item)
	end
end

---@return snacks.picker.Highlight[]
local function format_item(item)
	local hunk = item.hunk ---@type PrsHunk
	local status = STATUS_ICONS[hunk.status] or STATUS_ICONS.modified
	local dir, name = hunk.file:match("^(.*/)([^/]+)$")
	local chunks = {
		{ status[1] .. " ", status[2] },
		{ dir or "", "Comment" },
		{ name or hunk.file, "Normal" },
		{ ":" .. hunk.line, "LineNr" },
		{ "  " },
	}
	if hunk.adds > 0 then
		table.insert(chunks, { "+" .. hunk.adds .. " ", "DiagnosticOk" })
	end
	if hunk.dels > 0 then
		table.insert(chunks, { "−" .. hunk.dels .. " ", "DiagnosticError" })
	end
	if #item.threads > 0 then
		local open = vim.tbl_filter(function(t)
			return not t.is_resolved
		end, item.threads)
		table.insert(chunks, { string.format(" 💬 %d", #item.threads), #open > 0 and "DiagnosticWarn" or "Comment" })
	end
	return chunks
end

---@param ctx snacks.picker.preview.ctx
local function preview(ctx)
	local item = ctx.item
	local lines = vim.deepcopy(item.hunk.lines)
	for _, thread in ipairs(item.threads) do
		table.insert(lines, "")
		table.insert(lines, string.format("━━ 💬 line %d%s", thread.line, thread.is_resolved and " · resolved" or ""))
		for _, comment in ipairs(thread.comments) do
			local flag = style.severity_text(comment.severity)
			table.insert(
				lines,
				string.format("┃ @%s · %s%s", comment.author, ui.ago(comment.created_at), flag and (" · " .. flag) or "")
			)
			for _, body_line in ipairs(markup.plain_lines(comment.body)) do
				table.insert(lines, "┃   " .. body_line)
			end
		end
	end
	ctx.preview:reset()
	ctx.preview:set_lines(lines)
	ctx.preview:set_title(item.hunk.file)
	ctx.preview:highlight({ ft = "diff" })
end

---@param pr PrsPullRequest
---@param hunks PrsHunk[]
function M.show(pr, hunks)
	local items = {}
	for i, hunk in ipairs(hunks) do
		table.insert(items, {
			idx = i,
			text = hunk.file,
			hunk = hunk,
			threads = M.threads_in(hunk, pr.threads),
		})
	end

	local picker = Snacks.picker.pick({
		source = "prs_diff",
		title = string.format("#%d  %s  ·  <CR> open · <C-b> browser · <C-y> copy path", pr.number, pr.title),
		items = items,
		sort = { fields = { "score:desc", "idx" } },
		format = format_item,
		preview = preview,
		confirm = function(p, item)
			if not item then
				return
			end
			p:close()
			vim.schedule(function()
				files.open(pr, item.hunk.file, item.hunk.line, { deleted = item.hunk.status == "deleted" })
			end)
		end,
		actions = {
			prs_browser = function(_, item)
				if item then
					vim.ui.open(M.web_url(pr, item.hunk))
				end
			end,
			prs_copy_path = function(_, item)
				if item then
					vim.fn.setreg("+", item.hunk.file)
					notify.notify("Copied", item.hunk.file, vim.log.levels.INFO)
				end
			end,
		},
		win = {
			input = {
				keys = {
					["<C-b>"] = { "prs_browser", mode = { "n", "i" } },
					["<C-y>"] = { "prs_copy_path", mode = { "n", "i" } },
				},
			},
			list = {
				keys = {
					["<C-b>"] = "prs_browser",
					["<C-y>"] = "prs_copy_path",
				},
			},
		},
	})
	patch_matcher_for_deep_search(picker)
end

---@param pr PrsPullRequest? already loaded (from the PR buffer): not fetched again
function M.pick(repo, number, pr)
	notify.notify("Loading", string.format("fetching the diff of #%d…", number), vim.log.levels.INFO, { id = "prs_loading" })
	local diff_text, loaded_pr, failed
	local function done()
		if failed or not diff_text or not loaded_pr then
			return
		end
		local hunks = M.parse(diff_text)
		if #hunks == 0 then
			notify.notify("Empty Diff", string.format("#%d has no changes", number), vim.log.levels.INFO)
			return
		end
		M.show(loaded_pr, hunks)
	end
	-- Both requests run at once; only the first failure is reported.
	local function fail(err)
		if not failed then
			failed = true
			notify.error(err)
		end
	end

	-- Set before the diff request, whose callback may run first.
	loaded_pr = pr
	pr_api.diff(repo, number, function(text, err)
		if err then
			return fail(err)
		end
		diff_text = text
		done()
	end)
	if not pr then
		pr_api.fetch(repo, number, function(fetched, err)
			if err then
				return fail(err)
			end
			loaded_pr = fetched
			done()
		end)
	end
end

return M
