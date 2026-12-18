local gh = require("prs.gh")
local notify = require("prs.notify")
local queue = require("prs.queue")
local rows = require("prs.dashboard_rows")

---The stack of the PR of a buffer: the PRs under it (its base branch is their head) and over it (their base
---branch is its head), found in the background, one batched request for each level, kept for the session.
---Nothing here waits: `model` answers from what is known, `ensure` asks for the rest.
local M = {}

---Levels walked each way, at most.
M.MAX_LEVELS = 10
---More lines than this and the section is folded.
M.FOLD_ABOVE = 6
---Per request: asked for every branch of a level; the answers are kept by branch.
---shortcut: 10 PRs a branch, open and merged; upgrade with paging when a branch has more.
M.PER_BRANCH = 10

---@class PrsStackNode
---@field repo string
---@field number integer
---@field title string
---@field state 'open'|'draft'|'merged'|'closed'
---@field head string
---@field base string
---@field url string?
---@field ci PrsInboxCi?
---@field review_decision string?

---@class PrsStackLine
---@field prefix string tree glyphs
---@field repo string
---@field number integer
---@field title string
---@field state 'open'|'draft'|'merged'|'closed'
---@field ci PrsInboxCi? only on an open or a draft PR
---@field review 'approved'|'changes'|'required'|nil only on an open or a draft PR
---@field current boolean the PR of the buffer
---@field position integer? place in the stack
---@field total integer? size of the stack
---@field blocked boolean its parent is still open
---@field warn boolean approved while its parent is not
---@field faint boolean merged or closed

---@class PrsStackModel
---@field status 'loading'|'ready'|'error'
---@field lines PrsStackLine[]
---@field message string? why it failed
---@field folded boolean the section is folded by default

---@type table<string, PrsStackNode[]> `repo\0branch` -> the PRs whose head is that branch, once asked
local by_head = {}
---@type table<string, PrsStackNode[]> `repo\0branch` -> the PRs whose base is that branch, once asked
local by_base = {}
---@type table<string, { status: 'loading'|'ready'|'error', err: PrsError?, at: integer? }> by PR
local states = {}
---@type table<string, PrsSession[]> by PR: the buffers drawn again when its answer is in
local waiting = {}
---@type table<string, (fun(err: PrsError?))[]> by PR: called when its walk is over (update, search)
local listeners = {}
---@type table<string, boolean> `h|b` .. `repo\0branch`: cached answers the next walk asks again
local stale = {}

---An error is asked again after this long (ms), when a buffer is drawn again.
M.RETRY_MS = 30000
---GitHub's own stacks: the REST version that has them.
M.API_VERSION = "2026-03-10"

---Replaced by tests: how a request goes to GitHub.
---@type fun(query: string, variables: table, callback: fun(data: table?, err: PrsError?), opts: table?)
M.fetch = gh.graphql

---Replaced by tests: the stacks GitHub holds for a PR (`GET /repos/{repo}/stacks?pull_request=n`).
---@type fun(repo: string, number: integer, callback: fun(stacks: table[]?, err: PrsError?))
function M.native(repo, number, callback)
	gh.api_json(
		string.format("repos/%s/stacks?pull_request=%d", repo, number),
		{ "X-GitHub-Api-Version: " .. M.API_VERSION },
		callback
	)
end
local native_request = M.native

---@param repo string
---@param number integer
---@return string
local function key(repo, number)
	return string.format("%s#%d", repo:lower(), number)
end

---@param repo string
---@param branch string
---@return string
local function branch_key(repo, branch)
	return repo:lower() .. "\0" .. branch
end

---@param pr { repo: string, number: integer, title: string, state: string?, is_draft: boolean?, head: string?, base: string?, url: string? }
---@return PrsStackNode
local function node_of(pr)
	local state = "open"
	if pr.state == "MERGED" then
		state = "merged"
	elseif pr.state == "CLOSED" then
		state = "closed"
	elseif pr.is_draft then
		state = "draft"
	end
	return {
		repo = pr.repo,
		number = pr.number,
		title = pr.title or "",
		state = state,
		head = pr.head or "",
		base = pr.base or "",
		url = pr.url,
		ci = pr.ci,
		review_decision = pr.review_decision,
	}
end

---The PR the dashboard holds whose head is a branch: no request for it.
---@param repo string
---@param branch string
---@return PrsStackNode?
local function known_head(repo, branch)
	for _, pr in ipairs(require("prs.dashboard").known()) do
		if pr.repo:lower() == repo:lower() and pr.head == branch then
			return node_of(pr)
		end
	end
end

---A merged PR first when none is open: the one a stack still stands on.
---@param list PrsStackNode[]
---@return PrsStackNode?
local function best(list)
	local order = { open = 1, draft = 1, merged = 2, closed = 3 }
	local choice
	for _, node in ipairs(list) do
		if node.state ~= "closed" and (not choice or order[node.state] < order[choice.state]) then
			choice = node
		end
	end
	return choice
end

---@param node PrsStackNode
---@return PrsStackNode? parent the PR it is based on
---@return PrsStackNode[] children the PRs based on it
local function neighbors(node)
	local roots = rows.long_lived()
	local down = not roots[node.base] and by_head[branch_key(node.repo, node.base)] or nil
	local parent = down and best(down) or (not roots[node.base] and known_head(node.repo, node.base) or nil)
	local children = {}
	for _, child in ipairs(not roots[node.head] and by_base[branch_key(node.repo, node.head)] or {}) do
		if child.state ~= "closed" then
			table.insert(children, child)
		end
	end
	return parent, children
end

---The PRs of the stack of `pr` that are known now, each way at most `MAX_LEVELS`.
---@param pr PrsStackNode
---@return PrsStackNode[]
local function members_of(pr)
	local seen, list = { [key(pr.repo, pr.number)] = true }, { pr }
	local function add(node)
		local id = key(node.repo, node.number)
		if not seen[id] then
			seen[id] = true
			table.insert(list, node)
			return true
		end
		return false
	end
	local down, up = { pr }, { pr }
	for _ = 1, M.MAX_LEVELS do
		local next_down, next_up = {}, {}
		for _, node in ipairs(down) do
			local parent = neighbors(node)
			if parent and add(parent) then
				table.insert(next_down, parent)
			end
		end
		for _, node in ipairs(up) do
			local _, children = neighbors(node)
			for _, child in ipairs(children) do
				if add(child) then
					table.insert(next_up, child)
				end
			end
		end
		down, up = next_down, next_up
		if #down == 0 and #up == 0 then
			break
		end
	end
	return list
end

---Whether the PR looks part of a stack before anything is known: the dashboard holds a PR on one side of it, or
---its base is not a root branch.
---@param pr PrsStackNode
---@return boolean
local function likely(pr)
	if not rows.long_lived()[pr.base] then
		return true
	end
	for _, other in ipairs(require("prs.dashboard").known()) do
		if other.repo:lower() == pr.repo:lower() and (other.head == pr.base or other.base == pr.head) then
			return true
		end
	end
	return false
end

---@param node PrsStackNode
---@return 'approved'|'changes'|'required'|nil
local function review_of(node)
	return require("prs.dashboard").review_key({ review_decision = node.review_decision, reviews = {} })
end

---What the section shows, from what is known: nil when the PR is in no stack (and none is likely).
---@param pr { repo: string, number: integer, title: string, state: string?, is_draft: boolean?, head: string?, base: string?, url: string? }
---@return PrsStackModel?
function M.model(pr)
	local own = node_of(pr)
	local members = members_of(own)
	local state = states[key(pr.repo, pr.number)]
	if #members < 2 then
		if state and state.status == "loading" and likely(own) then
			return { status = "loading", lines = {}, folded = false }
		end
		if state and state.status == "error" and likely(own) then
			return { status = "error", lines = {}, folded = false, message = state.err and state.err.message or "failed" }
		end
		return nil
	end
	local entries = rows.stack(members, members)
	local lines = {}
	for _, entry in ipairs(entries) do
		local node = entry.pr --[[@as PrsStackNode]]
		local open = node.state == "open" or node.state == "draft"
		local parent = entry.parent --[[@as PrsStackNode?]]
		local review = open and review_of(node) or nil
		table.insert(lines, {
			prefix = entry.prefix,
			repo = node.repo,
			number = node.number,
			title = node.title,
			state = node.state,
			ci = open and node.ci or nil,
			review = review,
			current = node.number == pr.number and node.repo:lower() == pr.repo:lower(),
			position = entry.position,
			total = entry.total,
			blocked = open and parent ~= nil and (parent.state == "open" or parent.state == "draft"),
			warn = review == "approved" and parent ~= nil and (parent.state == "open" or parent.state == "draft") and review_of(parent) ~= "approved",
			faint = node.state == "merged" or node.state == "closed",
		})
	end
	return { status = "ready", lines = lines, folded = #lines > M.FOLD_ABOVE }
end

---@param node table a PullRequest node of the batched query
---@param repo string
---@return PrsStackNode
local function fetched(node, repo)
	local commit = node.commits and node.commits.nodes and node.commits.nodes[1]
	local rollup = commit and commit.commit and commit.commit.statusCheckRollup
	local state = "open"
	if node.merged == true or node.state == "MERGED" then
		state = "merged"
	elseif node.state == "CLOSED" then
		state = "closed"
	elseif node.isDraft == true then
		state = "draft"
	end
	return {
		repo = repo,
		number = node.number,
		title = node.title or "",
		state = state,
		head = node.headRefName or "",
		base = node.baseRefName or "",
		url = node.url,
		ci = rollup and require("prs.inbox").CI_STATES[rollup.state] or nil,
		review_decision = node.reviewDecision ~= vim.NIL and node.reviewDecision or nil,
	}
end

---What a PR of the batched queries is asked for.
local FIELDS = "number title state isDraft merged headRefName baseRefName url reviewDecision commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }"

---One request for every branch of a level. The branch names and the repo are variables, never part of the text.
---@param wants { side: 'head'|'base', repo: string, branch: string }[]
---@return string query
---@return table<string, string> variables
function M.query(wants)
	local declared, parts, variables = {}, {}, {}
	for i, want in ipairs(wants) do
		local owner, name = gh.split_repo(want.repo)
		vim.list_extend(declared, { ("$o%d: String!"):format(i), ("$r%d: String!"):format(i), ("$b%d: String!"):format(i) })
		parts[#parts + 1] = (
			"a%d: repository(owner: $o%d, name: $r%d) { pullRequests(%sRefName: $b%d, first: %d, states: [OPEN, MERGED], orderBy: {field: CREATED_AT, direction: DESC}) { nodes { %s } } }"
		):format(i, i, i, want.side, i, M.PER_BRANCH, FIELDS)
		variables["o" .. i], variables["r" .. i], variables["b" .. i] = owner, name, want.branch
	end
	return string.format("query(%s) { %s }", table.concat(declared, ", "), table.concat(parts, " ")), variables
end

---@param session PrsSession
local function changed(session)
	vim.schedule(function()
		local view = require("prs.view")
		--- Drawn again only when the answer changes what the buffer shows: a PR in no stack stays as it is.
		if
			not session.closed
			and view.session(session.buf) == session
			and not vim.deep_equal(session.stack_model, M.model(session.pr))
		then
			view.rerender(session, { keep_undo = true })
		end
	end)
end

---The answer for a PR is in: every buffer that waited for it is drawn again, whichever session asked first.
---@param id string
---@param err PrsError?
local function finish(id, err)
	states[id] = { status = err and "error" or "ready", err = err, at = vim.uv.now() }
	local list, called = waiting[id] or {}, listeners[id] or {}
	waiting[id], listeners[id] = nil, nil
	for _, session in ipairs(list) do
		changed(session)
	end
	for _, callback in ipairs(called) do
		callback(err)
	end
end

---Whether a buffer still waits for the answer: when none does, nothing is sent.
---@param id string
---@return boolean
local function alive(id)
	if #(listeners[id] or {}) > 0 then
		return true
	end
	for _, session in ipairs(waiting[id] or {}) do
		if not session.closed then
			return true
		end
	end
	return false
end

---A buffer wiped before its turn: nothing is sent, and a later buffer of this PR asks again.
---@param id string
---@return boolean
local function wanted(id)
	if alive(id) then
		return true
	end
	states[id], waiting[id] = nil, nil
	return false
end

---Asks what the frontier of a level needs, then goes one level on, up to `MAX_LEVELS`.
---@param pr PrsStackNode
---@param id string
---@param down PrsStackNode[]
---@param up PrsStackNode[]
---@param level integer
---@param visited table<string, boolean> the PRs the walk went through
local function advance(pr, id, down, up, level, visited)
	local wants, seen = {}, {}
	local function want(side, node, branch, map)
		local at = branch_key(node.repo, branch)
		if branch ~= "" and (not map[at] or stale[side:sub(1, 1) .. at]) and not seen[at .. side] then
			seen[at .. side] = true
			table.insert(wants, { side = side, repo = node.repo, branch = branch, at = at, map = map })
		end
	end
	for _, node in ipairs(down) do
		if not known_head(node.repo, node.base) then
			want("head", node, node.base, by_head)
		end
	end
	for _, node in ipairs(up) do
		want("base", node, node.head, by_base)
	end

	local function proceed()
		local next_down, next_up = {}, {}
		local function fresh(node)
			local id_of = key(node.repo, node.number)
			if visited[id_of] then
				return false
			end
			visited[id_of] = true
			return true
		end
		for _, node in ipairs(down) do
			local parent = neighbors(node)
			if parent and fresh(parent) then
				table.insert(next_down, parent)
			end
		end
		for _, node in ipairs(up) do
			local _, children = neighbors(node)
			for _, child in ipairs(children) do
				if fresh(child) then
					table.insert(next_up, child)
				end
			end
		end
		if level >= M.MAX_LEVELS or (#next_down == 0 and #next_up == 0) then
			return finish(id)
		end
		advance(pr, id, next_down, next_up, level + 1, visited)
	end

	if #wants == 0 then
		return proceed()
	end
	local query, variables = M.query(wants)
	queue.extra(function(done)
		M.fetch(query, variables, done, { partial = true })
	end, function(data, err)
		if err or not data then
			return finish(id, err or { category = "Stack", message = "no answer" })
		end
		for i, asked in ipairs(wants) do
			local found = data["a" .. i] and data["a" .. i].pullRequests and data["a" .. i].pullRequests.nodes or {}
			local list = {}
			for _, node in ipairs(found) do
				table.insert(list, fetched(node, asked.repo))
			end
			asked.map[asked.at] = list
			stale[asked.side:sub(1, 1) .. asked.at] = nil
			for _, found_node in ipairs(list) do
				local own_head = branch_key(found_node.repo, found_node.head)
				if not by_head[own_head] then
					by_head[own_head] = { found_node }
				end
			end
		end
		proceed()
	end, function()
		return wanted(id)
	end)
end

---Walks the branches of a PR, both ways, then `finish`es.
---@param own PrsStackNode
---@param id string
local function walk(own, id)
	if own.head ~= "" and not by_head[branch_key(own.repo, own.head)] then
		by_head[branch_key(own.repo, own.head)] = { own }
	end
	advance(own, id, { own }, { own }, 1, { [id] = true })
end

---Starts the search for the PR of a session, once: a stack already known (or being looked for) asks nothing,
---and a buffer that comes while it is looked for is drawn again with the others. Only the branches are
---walked: the order of the branches is the stack. A failed search is asked again after `RETRY_MS`. The buffer
---is drawn again when the answer is in.
---@param session PrsSession
---@param pr PrsPullRequest the PR being drawn
function M.ensure(session, pr)
	local id = key(pr.repo, pr.number)
	local state = states[id]
	if state and state.status == "loading" then
		waiting[id] = waiting[id] or {}
		if not vim.tbl_contains(waiting[id], session) then
			table.insert(waiting[id], session)
		end
		return
	end
	if state and not (state.status == "error" and vim.uv.now() - (state.at or 0) >= M.RETRY_MS) then
		return
	end
	states[id] = { status = "loading" }
	waiting[id] = { session }
	walk(node_of(pr), id)
end

---What the cache holds about the branches around a PR is asked again by the next walk. The old answer stays
---drawn until the new one replaces it, so the section does not flicker.
---@param node PrsStackNode
local function forget(node)
	stale["h" .. branch_key(node.repo, node.base)] = true
	stale["b" .. branch_key(node.repo, node.head)] = true
end

---Walks the branches of a PR again, whatever the session knows of its chain. A walk already running is joined.
---@param own PrsStackNode
---@param session PrsSession? drawn again when the walk is over
---@param callback fun(err: PrsError?)
local function refresh(own, session, callback)
	local id = key(own.repo, own.number)
	listeners[id] = listeners[id] or {}
	table.insert(listeners[id], callback)
	waiting[id] = waiting[id] or {}
	if session and not vim.tbl_contains(waiting[id], session) then
		table.insert(waiting[id], session)
	end
	if states[id] and states[id].status == "loading" then
		return
	end
	for _, node in ipairs(members_of(own)) do
		forget(node)
	end
	forget(own)
	states[id] = { status = "loading" }
	walk(own, id)
end

---The open PRs of the chain around `own`, bottom first. nil when the chain forks.
---@param own PrsStackNode
---@return PrsStackNode[]? chain
local function chain_of(own)
	local roots, by_head_of, children = rows.long_lived(), {}, {}
	local nodes = {}
	for _, node in ipairs(members_of(own)) do
		if node.state == "open" or node.state == "draft" then
			by_head_of[node.head] = node
			table.insert(nodes, node)
		end
	end
	for _, node in ipairs(nodes) do
		local parent = by_head_of[node.base]
		if parent and parent ~= node and not roots[node.base] then
			children[parent.number] = children[parent.number] or {}
			table.insert(children[parent.number], node)
		end
	end
	local chain, current = { own }, own
	for _ = 1, 2 * M.MAX_LEVELS do
		local parent = by_head_of[current.base]
		if not parent or parent == current or roots[current.base] then
			break
		end
		table.insert(chain, 1, parent)
		current = parent
	end
	current = own
	for _ = 1, 2 * M.MAX_LEVELS do
		local kids = children[current.number]
		if not kids then
			break
		end
		if #kids > 1 then
			return nil
		end
		table.insert(chain, kids[1])
		current = kids[1]
	end
	return chain
end

---The open PRs of the stack GitHub holds for a PR, bottom first, and its number.
---@param stacks any the answer of `M.native`
---@param number integer
---@return integer[]? numbers nil when GitHub holds no stack with this PR
---@return integer? stack_number
local function native_numbers(stacks, number)
	if type(stacks) ~= "table" then
		return nil
	end
	for _, held in ipairs(stacks) do
		local list, found = {}, false
		for _, member in ipairs(held.pull_requests or {}) do
			found = found or member.number == number
			if not member.merged_at and member.state ~= "closed" then
				table.insert(list, member.number)
			end
		end
		if found then
			return list, held.number
		end
	end
end

---The open PRs a merge of this one also merges: the ones below it in its GitHub stack.
---@param stacks any the answer of `M.native`
---@param number integer
---@return integer[] below bottom first, empty when the PR is in no stack or is at the bottom
function M.downstack(stacks, number)
	local list = native_numbers(stacks, number) or {}
	for index, member in ipairs(list) do
		if member == number then
			return vim.list_slice(list, 1, index - 1)
		end
	end
	return {}
end

---@param numbers integer[]
---@param glue string
---@return string
local function hashes(numbers, glue)
	return table.concat(
		vim.tbl_map(function(number)
			return "#" .. number
		end, numbers),
		glue
	)
end

---"#1", "#1 and #2", "#1, #2 and #3"
---@param numbers integer[]
---@return string
local function enumerate(numbers)
	if #numbers == 1 then
		return "#" .. numbers[1]
	end
	return hashes(vim.list_slice(numbers, 1, #numbers - 1), ", ") .. " and #" .. numbers[#numbers]
end

---Replaced by tests: makes a stack (`stack_number` nil) or adds to one on GitHub.
---@type fun(repo: string, stack_number: integer?, numbers: integer[], callback: fun(decoded: any?, err: PrsError?))
function M.post(repo, stack_number, numbers, callback)
	local path = stack_number and string.format("repos/%s/stacks/%d/add", repo, stack_number)
		or string.format("repos/%s/stacks", repo)
	gh.api_post(path, { "X-GitHub-Api-Version: " .. M.API_VERSION }, { pull_requests = numbers }, callback)
end
local post_request = M.post

---The question before anything goes to GitHub: the cursor starts on the yes, and honcho gives the window,
---the cursor and the mode back.
---@param title string
---@param question string
---@param yes string
---@param on_yes fun()
local function ask(title, question, yes, on_yes)
	local honcho = require("honcho")
	honcho.menu(title, {
		{ label = question, action = false },
		honcho.separator(),
		{ label = "No", color = "muted", action = function() end },
		{ label = yes, color = "success", action = on_yes },
	}, {
		border_color = require("prs.config").options.menu.border_color,
		focus = function(item)
			return item.label == yes
		end,
	})
end

---@param own PrsStackNode
---@param session PrsSession?
---@param chain PrsStackNode[]
---@param held integer[]? what GitHub holds
---@param stack_number integer?
local function propose(own, session, chain, held, stack_number)
	local numbers = vim.tbl_map(function(node)
		return node.number
	end, chain)
	local function send(posted, message)
		queue.extra(function(done)
			M.post(own.repo, stack_number, posted, done)
		end, function(_, err)
			if err then
				return notify.error(err)
			end
			notify.notify("Stack", message, vim.log.levels.INFO)
			local open = session or require("prs.view").session_of(own.repo, own.number)
			if open then
				require("prs.view").rerender(open, { keep_undo = true })
			end
		end)
	end
	if not held or #held == 0 then
		ask("Update stack", "Make stack " .. hashes(numbers, " > ") .. "?", "Yes, make it", function()
			send(numbers, "stack made: " .. hashes(numbers, " > "))
		end)
		return
	end
	local prefix = #held <= #numbers
	for i, number in ipairs(held) do
		prefix = prefix and numbers[i] == number
	end
	if prefix and #held == #numbers then
		notify.notify("Stack", "stack is up to date", vim.log.levels.INFO)
	elseif prefix then
		local missing = vim.list_slice(numbers, #held + 1)
		ask("Update stack", "Found " .. enumerate(missing) .. ". Add?", "Yes, add", function()
			send(missing, "added " .. enumerate(missing))
		end)
	else
		notify.notify("Stack", "GitHub's stack differs from the branches: edit it on GitHub", vim.log.levels.WARN)
	end
end

---Update stack and Search for stack: walks the branches of the PR again, reads the stack GitHub holds and, when
---it can only grow to match, asks before making or extending it. Nothing here waits.
---@param pr { repo: string, number: integer, title: string?, state: string?, is_draft: boolean?, head: string?, base: string?, url: string? }
---@param session PrsSession? drawn again at the end
function M.update(pr, session)
	local own = node_of(pr)
	if own.state ~= "open" and own.state ~= "draft" then
		notify.notify("Stack", "only an open PR can be in a stack", vim.log.levels.INFO)
		return
	end
	refresh(own, session, function(err)
		if err then
			return notify.error(err)
		end
		local chain = chain_of(own)
		if not chain then
			notify.notify("Stack", "the branches fork: edit the stack on GitHub", vim.log.levels.WARN)
			return
		end
		if #chain < 2 then
			notify.notify("Stack", "no stack found", vim.log.levels.INFO)
			return
		end
		queue.extra(function(done)
			M.native(own.repo, own.number, done)
		end, function(stacks, native_err)
			if native_err then
				return notify.error(native_err)
			end
			local held, stack_number = native_numbers(stacks, own.number)
			propose(own, session, chain, held, stack_number)
		end)
	end)
end

---@param session PrsSession
---@return PrsStackLine?
function M.line_at_cursor(session)
	local section = require("prs.view").section_at_cursor(session)
	return section and section.kind == "stack_line" and section.stack_line or nil
end

---@param line PrsStackLine
---@param win integer
local function open_line(line, win)
	if line.current then
		notify.notify("Stack", "this is the PR of this buffer", vim.log.levels.INFO)
		return
	end
	require("prs.linked").open({ repo = line.repo, number = line.number }, win)
end

---`gb` on a line of the stack: that PR in a split to the right.
---@param session PrsSession
---@return boolean found false when the cursor is not on a line of the stack
function M.open_at_cursor(session)
	local line = M.line_at_cursor(session)
	if not line then
		return false
	end
	open_line(line, vim.api.nvim_get_current_win())
	return true
end

---@param line PrsStackLine
---@return string
local function cues(line)
	local dashboard = require("prs.dashboard")
	local parts = {}
	if line.ci then
		table.insert(parts, dashboard.icon("ci", line.ci))
	end
	if line.review then
		table.insert(parts, dashboard.icon("review", line.review))
	end
	if line.position then
		table.insert(parts, string.format("%d/%d", line.position, line.total))
	end
	if line.blocked then
		table.insert(parts, "blocked by parent")
	end
	if line.warn then
		table.insert(parts, dashboard.icon("warn") .. " approved before its parent")
	end
	return table.concat(parts, " ")
end

---The "Open in stack..." menu: the PRs of the stack, from the bottom. It gives the window, the cursor and
---the mode back when dismissed (honcho does).
---@param session PrsSession
function M.open_menu(session)
	local model = M.model(session.pr)
	if not model or #model.lines == 0 then
		notify.notify("Stack", "this PR is in no stack", vim.log.levels.INFO)
		return
	end
	local dashboard = require("prs.dashboard")
	local linked = require("prs.linked")
	local win = vim.api.nvim_get_current_win()
	local items = vim.tbl_map(function(line)
		local desc = cues(line)
		return {
			icon = dashboard.icon("state", line.state),
			color = linked.HIGHLIGHTS[line.state],
			label = string.format("%s#%d  %s", line.prefix, line.number, line.title),
			desc = desc ~= "" and desc or nil,
			disabled = line.current and "this PR" or nil,
			action = function()
				open_line(line, win)
			end,
		}
	end, model.lines)
	require("honcho").menu("Stack", items, { border_color = require("prs.config").options.menu.border_color })
end

---@return boolean whether any session of this Neovim asked already
function M._asked()
	return next(states) ~= nil
end

function M._reset()
	by_head, by_base, states, waiting, listeners, stale = {}, {}, {}, {}, {}, {}
	M.fetch = gh.graphql
	M.native = native_request
	M.post = post_request
end

return M
