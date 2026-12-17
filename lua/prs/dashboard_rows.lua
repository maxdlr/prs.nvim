---The rows of the dashboard, pure: stacks of PRs and the virtual lines above each row.

local M = {}

---@param prs PrsInboxPr[]
---@return PrsInboxPr[] the same PRs, a repo after the other: repos in order of first appearance
function M.group_by_repo(prs)
	local order, by_repo = {}, {}
	for _, pr in ipairs(prs) do
		if not by_repo[pr.repo] then
			by_repo[pr.repo] = {}
			table.insert(order, pr.repo)
		end
		table.insert(by_repo[pr.repo], pr)
	end
	local grouped = {}
	for _, repo in ipairs(order) do
		vim.list_extend(grouped, by_repo[repo])
	end
	return grouped
end

---@class PrsStackEntry
---@field repo string
---@field pr PrsInboxPr
---@field prefix string the glyphs of the stack before the title, "" for a root
---@field depth integer
---@field context boolean a parent the section does not hold, shown only for its children
---@field parent PrsInboxPr? the PR it is based on, when that one is open too
---@field position integer? place in its stack, from 1 (none for a PR alone)
---@field total integer? size of its stack

---@param pr PrsInboxPr
---@return string
local function pr_key(pr)
	return pr.repo .. "#" .. pr.number
end

---@class PrsStackNode
---@field pr PrsInboxPr
---@field context boolean
---@field parent PrsInboxPr?
---@field children PrsStackNode[]

---@param node PrsStackNode
---@param trail string
---@param is_last boolean
---@param depth integer
---@param out PrsStackEntry[]
local function walk(node, trail, is_last, depth, out)
	local prefix = depth > 0 and (trail .. (is_last and "└─ " or "├─ ")) or ""
	table.insert(out, {
		repo = node.pr.repo,
		pr = node.pr,
		prefix = prefix,
		depth = depth,
		context = node.context,
		parent = node.parent,
	})
	local below = depth > 0 and (trail .. (is_last and "   " or "│  ")) or ""
	for i, child in ipairs(node.children) do
		walk(child, below, i == #node.children, depth + 1, out)
	end
end

---The branches `dashboard.stack.long_lived` names, as a set.
---@return table<string, boolean>
function M.long_lived()
	local set = {}
	for _, name in ipairs(require("prs.config").options.dashboard.stack.long_lived) do
		set[name] = true
	end
	return set
end

---Puts each PR under the one whose branch it is based on (`base` is the `head` of another open PR
---of the repo): the parent first, its children right after, one level more indented each time.
---A branch is never a parent when it is the repo's default branch, is in `dashboard.stack.long_lived`,
---or is the base of `dashboard.stack.shared_base` PRs or more of the repo (0 = off).
---A parent the section does not hold comes first as a context row, once, above its children. The
---rest keeps its order, a repo after the other (repos in order of first appearance).
---@param prs PrsInboxPr[] the section, in order
---@param known PrsInboxPr[] every PR the dashboard holds: where the parents are looked for
---@return PrsStackEntry[]
function M.stack(prs, known)
	local by_head, held, bases = {}, {}, {}
	local long_lived, shared_base = M.long_lived(), require("prs.config").options.dashboard.stack.shared_base
	for _, pr in ipairs(known) do
		local base = pr.repo .. "\0" .. (pr.base or "")
		bases[base] = (bases[base] or 0) + 1
	end
	for _, pr in ipairs(known) do
		local head = pr.repo .. "\0" .. (pr.head or "")
		local root = long_lived[pr.head or ""]
			or pr.head == pr.default_branch
			or (shared_base > 0 and (bases[head] or 0) >= shared_base)
		if (pr.head or "") ~= "" and not root and not by_head[head] then
			by_head[head] = pr
		end
	end
	for _, pr in ipairs(prs) do
		held[pr_key(pr)] = pr
	end
	local nodes, roots = {}, {}
	local function add(pr, parent)
		local key = pr_key(pr)
		if nodes[key] then
			return
		end
		local node = { pr = held[key] or pr, context = held[key] == nil, parent = parent, children = {} }
		nodes[key] = node
		table.insert(parent and nodes[pr_key(parent)].children or roots, node)
	end
	for _, pr in ipairs(prs) do
		local chain, seen, current = {}, {}, pr
		while current and not seen[pr_key(current)] do
			seen[pr_key(current)] = true
			table.insert(chain, 1, current)
			current = by_head[current.repo .. "\0" .. (current.base or "")]
		end
		for i, ancestor in ipairs(chain) do
			add(ancestor, chain[i - 1])
		end
	end
	local out = {}
	for _, root in ipairs(roots) do
		local first = #out + 1
		walk(root, "", true, 0, out)
		if #out > first then
			for i = first, #out do
				out[i].position, out[i].total = i - first + 1, #out - first + 1
			end
		end
	end
	return M.group_by_repo(out) --[[@as PrsStackEntry[] ]]
end

---@alias PrsLineAbove { kind: 'repo'|'rule'|'age'|'blank'|'description', repo: string?, text: string?, count: integer?, gutter: string|false? }

---The virtual lines above each row of a section: an empty line and then the repo header before the
---first PR of a repo (no empty line at the top of the section), the rule between two PRs of one
---repo (none before the child of a stack), and the age step before the first row under a week
---old when rows a week old or more come before it in its repo (on a row that would get a rule, the
---step takes its place). A context row is skipped by the age step.
---@param entries { repo: string, old: boolean, depth: integer?, context: boolean?, folded: boolean? }[] the rows, grouped by repo; a folded one stands for a whole repo and has no header
---@return PrsLineAbove[][] above by row
function M.plan(entries)
	local above, old_before = {}, {}
	for i, entry in ipairs(entries) do
		above[i] = {}
		local new_repo = i == 1 or entries[i - 1].repo ~= entry.repo
		if new_repo then
			if i > 1 then
				table.insert(above[i], { kind = "blank" })
			end
			if not entry.folded then
				table.insert(above[i], { kind = "repo", repo = entry.repo })
			end
		end
		local crossing = not entry.context and old_before[entry.repo] == true and not entry.old
		if crossing then
			table.insert(above[i], { kind = "age" })
		elseif not new_repo and (entry.depth or 0) == 0 then
			table.insert(above[i], { kind = "rule" })
		end
		if not entry.context then
			old_before[entry.repo] = entry.old
		end
	end
	return above
end

return M
