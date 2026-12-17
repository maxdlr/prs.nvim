---Pure: the PRs a text points at, and the PRs of a list that point at one another. No Neovim
---state, no network: the callers decide what to do with a `#12` that may be an issue.
local M = {}

---@class PrsLinkRef
---@field repo string owner/name
---@field number integer
---@field certain boolean a PR URL; `#12` and `owner/repo#12` may name an issue
---@field start integer 1-based byte where it begins in the text
---@field stop integer 1-based byte where it ends

---@class PrsLink
---@field repo string
---@field number integer
---@field key string `owner/name#12`, lower case
---@field certain boolean known to be a PR
---@field title string? when a PR of the dashboard, or fetched
---@field pr table? the PR when the dashboard holds it
---@field notes string[] `links here`, `stack parent`, `stack child`
---@field mentioned boolean? the description of the PR names it

local NAME = "[%w][%w-]*/[%w._-]+"

---@param repo string
---@param number integer
---@return string
function M.key(repo, number)
	return string.format("%s#%d", repo:lower(), number)
end

---@param text string
---@param from integer
---@param to integer
---@return string text with the range blanked, same length
local function blank(text, from, to)
	return text:sub(1, from - 1) .. string.rep(" ", to - from + 1) .. text:sub(to + 1)
end

---Blanks what is not prose: fenced blocks, inline code and HTML comments. Same length, so the
---positions stay.
---shortcut: indented code blocks are not seen as code (they are list continuations as often); upgrade if refs in them show up.
---@param text string
---@return string
function M.mask(text)
	local lines, fence = {}, nil
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		local marker = line:match("^%s?%s?%s?(```+)") or line:match("^%s?%s?%s?(~~~+)")
		if fence then
			if marker and marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence then
				fence = nil
			end
			line = string.rep(" ", #line)
		elseif marker then
			fence = marker
			line = string.rep(" ", #line)
		end
		table.insert(lines, line)
	end
	local out = table.concat(lines, "\n")
	out = out:gsub("<!%-%-.-%-%->", function(comment)
		return comment:gsub("[^\n]", " ")
	end)
	out = out:gsub("(`+).-%1", function(code)
		return code:gsub("[^\n]", " ")
	end)
	return out
end

---@param text string
---@param at integer
---@return boolean true when the byte before `at` could be part of a longer word or path
local function glued(text, at)
	return at > 1 and text:sub(at - 1, at - 1):match("[%w_%./&#%-]") ~= nil
end

---Every reference of the text, in order, with its place. `#12` needs `default_repo`.
---@param text string
---@param default_repo string?
---@return PrsLinkRef[]
function M.scan(text, default_repo)
	local found = {}
	local function add(start, stop, repo, number, certain)
		table.insert(found, { repo = repo, number = tonumber(number), certain = certain, start = start, stop = stop })
	end
	local rest = text
	for start, repo, number, stop in text:gmatch("()https?://[^/%s]+/([%w._-]+/[%w._-]+)/pull/(%d+)%f[%W]()") do
		add(start, stop - 1, repo, number, true)
		rest = blank(rest, start, stop - 1)
	end
	local plain = rest
	for start, repo, number, stop in plain:gmatch("()github%.com/([%w._-]+/[%w._-]+)/pull/(%d+)%f[%W]()") do
		if not glued(plain, start) then
			add(start, stop - 1, repo, number, true)
			rest = blank(rest, start, stop - 1)
		end
	end
	plain = rest
	for start, repo, number, stop in plain:gmatch("()(" .. NAME .. ")#(%d+)%f[%W]()") do
		if not glued(plain, start) then
			add(start, stop - 1, repo, number, false)
			rest = blank(rest, start, stop - 1)
		end
	end
	if default_repo then
		plain = rest
		for start, number, stop in plain:gmatch("()#(%d+)%f[%W]()") do
			if not glued(plain, start) then
				add(start, stop - 1, default_repo, number, false)
			end
		end
	end
	table.sort(found, function(a, b)
		return a.start < b.start
	end)
	return found
end

---@type table<string, PrsLinkRef[]>
local cache = {}

---The PR references of a description, in order, once each, code left out. A PR is not its own
---link. Each body is parsed once per session.
---@param body string?
---@param repo string the repo of the PR the body belongs to: what `#12` means
---@param number integer? the PR itself, left out
---@return PrsLinkRef[]
function M.refs(body, repo, number)
	if type(body) ~= "string" or body == "" then
		return {}
	end
	local id = repo .. "\0" .. body
	if not cache[id] then
		local refs, seen = {}, {}
		for _, ref in ipairs(M.scan(M.mask(body), repo)) do
			local key = M.key(ref.repo, ref.number)
			if not seen[key] then
				seen[key] = ref
				table.insert(refs, ref)
			elseif ref.certain then
				seen[key].certain = true
			end
		end
		cache[id] = refs
	end
	local own = number and M.key(repo, number)
	return vim.tbl_filter(function(ref)
		return M.key(ref.repo, ref.number) ~= own
	end, cache[id])
end

---One reference, written whole: a PR URL, `owner/repo#12`, or `#12` with a default repo. For
---other plugins (`require("prs").parse_ref`).
---@param text string?
---@param default_repo string?
---@return string? repo owner/name
---@return integer? number
---@return boolean? certain false when it may be an issue
function M.parse_ref(text, default_repo)
	if type(text) ~= "string" then
		return nil
	end
	text = vim.trim(text)
	local repo, number = text:match("^https?://[^/%s]+/([%w._-]+/[%w._-]+)/pull/(%d+)%f[%W]")
	if repo then
		return repo, tonumber(number), true
	end
	repo, number = text:match("^github%.com/([%w._-]+/[%w._-]+)/pull/(%d+)%f[%W]")
	if repo then
		return repo, tonumber(number), true
	end
	repo, number = text:match("^(" .. NAME .. ")#(%d+)$")
	if repo then
		return repo, tonumber(number), false
	end
	number = text:match("^#(%d+)$")
	if number and default_repo then
		return default_repo, tonumber(number), false
	end
end

---The reference of a line that covers a column, URLs included.
---@param line string
---@param col integer 0-based byte, as `nvim_win_get_cursor` gives it
---@param default_repo string?
---@return string? repo
---@return integer? number
---@return boolean? certain
function M.ref_at(line, col, default_repo)
	for _, ref in ipairs(M.scan(line, default_repo)) do
		if col + 1 >= ref.start and col + 1 <= ref.stop then
			return ref.repo, ref.number, ref.certain
		end
	end
end

---@class PrsLinkSource
---@field repo string
---@field number integer
---@field body string?
---@field head string?
---@field base string?
---@field title string?

---@class PrsLinkIndex
---@field by_key table<string, PrsLinkSource>
---@field incoming table<string, PrsLinkSource[]> the PRs whose body links to a key
---@field by_head table<string, PrsLinkSource[]> `repo\0branch` of the PRs open from a branch
---@field by_base table<string, PrsLinkSource[]> `repo\0branch` of the PRs opened against a branch

---Built once for a list of PRs (the dashboard's): every lookup after it costs a few table reads.
---@param prs PrsLinkSource[]
---@return PrsLinkIndex
function M.index(prs)
	local index = { by_key = {}, incoming = {}, by_head = {}, by_base = {} }
	for _, pr in ipairs(prs) do
		local key = M.key(pr.repo, pr.number)
		if not index.by_key[key] then
			index.by_key[key] = pr
			local function put(map, branch)
				if branch and branch ~= "" then
					local id = pr.repo:lower() .. "\0" .. branch
					map[id] = map[id] or {}
					table.insert(map[id], pr)
				end
			end
			put(index.by_head, pr.head)
			put(index.by_base, pr.base)
			for _, ref in ipairs(M.refs(pr.body, pr.repo, pr.number)) do
				local target = M.key(ref.repo, ref.number)
				index.incoming[target] = index.incoming[target] or {}
				table.insert(index.incoming[target], pr)
			end
		end
	end
	return index
end

---Every PR linked with `pr`: the ones its description names, the stack around it (the PR it is
---based on, the PRs based on it) and the PRs of the index whose description names it. A link
---found twice says each way.
---@param index PrsLinkIndex
---@param pr PrsLinkSource
---@return PrsLink[]
function M.of(index, pr)
	local list, by_key = {}, {}
	local own = M.key(pr.repo, pr.number)
	local function add(repo, number, certain, note, known, mentioned)
		local key = M.key(repo, number)
		if key == own then
			return
		end
		local link = by_key[key]
		if not link then
			known = known or index.by_key[key]
			link = {
				repo = known and known.repo or repo,
				number = number,
				key = key,
				certain = certain or known ~= nil,
				title = known and known.title or nil,
				pr = known,
				notes = {},
			}
			by_key[key] = link
			table.insert(list, link)
		end
		link.certain = link.certain or certain
		link.mentioned = link.mentioned or mentioned or nil
		if note and not vim.tbl_contains(link.notes, note) then
			table.insert(link.notes, note)
		end
	end
	for _, ref in ipairs(M.refs(pr.body, pr.repo, pr.number)) do
		add(ref.repo, ref.number, ref.certain, nil, nil, true)
	end
	local repo = pr.repo:lower()
	for _, parent in ipairs(pr.base and index.by_head[repo .. "\0" .. pr.base] or {}) do
		add(parent.repo, parent.number, true, "stack parent", parent)
	end
	for _, child in ipairs(pr.head and index.by_base[repo .. "\0" .. pr.head] or {}) do
		add(child.repo, child.number, true, "stack child", child)
	end
	for _, source in ipairs(index.incoming[own] or {}) do
		add(source.repo, source.number, true, "links here", source)
	end
	return list
end

---@param link PrsLink
---@return boolean whether it is surely a PR, with no fetch: the badge counts those only
function M.is_sure(link)
	return link.certain or link.pr ~= nil
end

function M._reset()
	cache = {}
end

return M
