local notify = require("prs.notify").notify

---@class PrsListConfig
---@field name string Shown as the picker title and used by `require("prs").list(name)`
---@field state 'open'|'closed'|'merged'|'all'?
---@field search string? GitHub search query, e.g. "review-requested:@me"
---@field author string? e.g. "@me"
---@field head string? Head branch; "@branch" is the current branch
---@field draft boolean? false hides drafts

---@class PrsCreateConfig
---@field draft boolean
---@field assignee string? Passed to --assignee, e.g. "@me"
---@field template string? Body template path, relative to the repo root

---@class PrsAutosaveConfig
---@field enabled boolean
---@field debounce_ms integer

---@class PrsStyleConfig
---@field section_border_character string
---@field editable_border_color string
---@field conceal boolean Show markdown links as their text (and hide `**`, backticks) in the PR buffer

---@class PrsThreadsConfig
---@field collapse_resolved boolean
---@field hunk_lines integer Lines of diff context shown above a thread
---@field background { open: string|false, resolved: string|false }|false Hex tinting each thread's box, faintly; false: none

---@class PrsDashboardScope
---@field orgs string[] Owners (orgs or users) whose PRs the dashboard shows; with `repos` empty too, all of GitHub
---@field repos string[] `owner/name` repositories, added to the orgs

---@class PrsDashboardSectionConfig
---@field name string? Short title, in the border of the section
---@field title string? Same as `name`: used when there is no `name`
---@field description string? What the section is for: a line under its title, cut to the width; the whole text is in the PR menu
---@field query string A raw GitHub search, used as it is: neither `is:pr` nor the scope is added
---@field folded boolean? folded into one line when the dashboard opens (default false)
---@field column string? Old shape only (`dashboard.sections`): `mine`, `others` (default), or the title of a column of your own
---@field group 'act'|'wait'|'rest'? Old shape only: orders the sections of a column (default `rest`)
---@field index integer? Set by the translation of the old shape: its place in `dashboard.sections`, the number in the id

---@class PrsDashboardColumnConfig
---@field title string? Shown title; `mine` and `others` have one by default
---@field id string? `mine` or `others` for the built-in columns; any name otherwise (default: the title)
---@field collapsed boolean? opens folded, like after `-` (default false)
---@field sections (string|PrsDashboardSectionConfig)[] Built-in section ids (`config.DASHBOARD_BUILTINS`) and sections of your own, top to bottom

---@class PrsDashboardIcons
---@field ci table<'success'|'failure'|'pending', string>? CI state of a row
---@field review table<'approved'|'changes'|'required', string>? review decision of a row
---@field new string? the dot of a PR that changed since it was last seen
---@field badge string? the count of comments waiting on me
---@field warn string? a child PR approved before its parent
---@field airtable string? a PR whose description links an Airtable record
---@field linked string? a PR linked with another PR of the dashboard, or by its description
---@field state table<'open'|'draft'|'merged'|'closed', string>? state of a PR in the linked PRs menu

---@class PrsLinkedConfig
---@field sort 'status'|'none' `status`: open, then draft, then merged and closed; `none`: as found

---@class PrsDashboardPreview
---@field min_height integer Rows the preview shrinks to, before a section is folded into one line
---@field hide_when_small boolean The preview goes when the sections still do not fit with it at `min_height`

---@class PrsDashboardLayout
---@field min_width integer Least width of an open column: under it the columns stack
---@field folded_width integer Least width of a folded column (its strip is as wide as the name when that is more)

---@class PrsDashboardStack
---@field long_lived string[] Branches that are never the parent of a stack (the repo's default branch always is one)
---@field shared_base integer A branch this many PRs of a repo are based on is long-lived too; 0 = off

---@class PrsDashboardConfig
---@field stack PrsDashboardStack What counts as a stack of PRs
---@field seen boolean Mark the PRs that changed since they were last previewed or opened
---@field copy_format 'url'|'markdown'|'title_url' What yy, visual y and the section copy put in the register
---@field refresh integer Minutes between two automatic refreshes while the dashboard shows; 0 = never
---@field focus_refresh integer Minutes of age of the data past which the cursor entering the dashboard refreshes it; 0 = never
---@field icons PrsDashboardIcons Icons of the rows, over the defaults
---@field ascii boolean ASCII default icons instead of the Unicode ones
---@field keys table<string, string> Buffer-local mappings of the dashboard's actions, by action (`config.DASHBOARD_ACTIONS`); none by default
---@field scope PrsDashboardScope Where the dashboard looks
---@field columns PrsDashboardColumnConfig[] The columns, left to right, and the sections in each, top to bottom; a built-in section left out is hidden
---@field stack_below integer Host width under which the columns become one, My PRs first
---@field layout PrsDashboardLayout Width of the columns
---@field preview PrsDashboardPreview The preview under the sections

---@class PrsConfig
---@field protected_branches string[] Branches where "View" won't look for a PR
---@field create PrsCreateConfig
---@field lists PrsListConfig[]
---@field menu { border_color: string?, actions: string[] }
---@field autosave PrsAutosaveConfig
---@field style PrsStyleConfig
---@field threads PrsThreadsConfig
---@field dashboard PrsDashboardConfig
---@field linked PrsLinkedConfig
---@field limit integer Max PRs fetched per list

local M = {}

M.ACTIONS = {
	"create",
	"view",
	"find",
	"list",
	"list_review",
	"list_branch",
	"resume",
	"diff",
	"dashboard",
	"open",
	"url",
	"repo",
}

---The actions of the dashboard's <CR> menu, which `dashboard.keys` and the
---`<Plug>(prs-dashboard-{action})` mappings can run.
M.DASHBOARD_ACTIONS = {
	"split",
	"peek",
	"browser",
	"url",
	"copy_stack",
	"copy_section",
	"checkout",
	"rerequest",
	"approve",
	"comments",
	"description",
	"fold_repo",
	"fold_section",
	"fold_column",
	"raise_column",
	"isolate_column",
	"open_columns",
	"preview",
	"airtable",
	"airtable_copy",
	"linked",
	"goto_linked",
	"update_stack",
	"search_stack",
	"update_branch",
}

---Fewest rows `dashboard.preview.min_height` can be.
M.DASHBOARD_PREVIEW_MIN = 4
M.DASHBOARD_COPY_FORMATS = { "url", "markdown", "title_url" }
M.LINKED_SORTS = { "status", "none" }
M.DASHBOARD_BUILTINS = {
	"to_act",
	"waiting_review",
	"ready",
	"ci_failing",
	"drafts",
	"to_review",
	"back_to_me",
	"waiting_reply",
	"waiting_author",
	"mentioned",
}
M.DASHBOARD_COLUMNS = { "mine", "others" }
---The title of the built-in columns; a column of your own is titled with its `title`.
M.DASHBOARD_COLUMN_TITLES = { mine = "My PRs", others = "Others' PRs" }
M.DASHBOARD_COLUMNS_MIN_WIDTH = 10
M.DASHBOARD_FOLDED_WIDTH_MIN = 3
M.DASHBOARD_GROUPS = { "act", "wait", "rest" }

---@type PrsConfig
local defaults = {
	protected_branches = { "main", "master" },
	create = {
		draft = true,
		assignee = "@me",
		template = ".github/pull_request_template.md",
	},
	lists = {
		{ name = "Open", state = "open" },
		{ name = "Review requested", state = "open", search = "review-requested:@me" },
		{ name = "Branch", state = "all", head = "@branch" },
	},
	menu = {
		border_color = "#A1C7FF",
		actions = vim.deepcopy(M.ACTIONS),
	},
	autosave = { enabled = true, debounce_ms = 1000 },
	style = {
		section_border_character = "▌ ",
		editable_border_color = "#FFA500",
		conceal = true,
	},
	threads = {
		collapse_resolved = true,
		hunk_lines = 6,
		background = { open = "#58A6FF", resolved = "#8B949E" },
	},
	dashboard = {
		keys = {},
		scope = { orgs = {}, repos = {} },
		stack_below = 120,
		layout = { min_width = 50, folded_width = 6 },
		columns = {
			{
				id = "mine",
				title = "My PRs",
				sections = { "to_act", "waiting_review", "ready", "ci_failing", "drafts" },
			},
			{
				id = "others",
				title = "Others' PRs",
				sections = { "to_review", "back_to_me", "waiting_reply", "waiting_author", "mentioned" },
			},
		},
		stack = { long_lived = { "main", "master", "develop", "development", "dev", "trunk" }, shared_base = 5 },
		seen = true,
		copy_format = "url",
		refresh = 5,
		focus_refresh = 5,
		icons = {},
		ascii = false,
		preview = { min_height = 8, hide_when_small = false },
	},
	linked = { sort = "status" },
	limit = 100,
}

M.options = vim.deepcopy(defaults)

local function filled(value)
	return type(value) == "string" and vim.trim(value) ~= ""
end

---One section of your own, as the config has it.
---@param section any
---@param legacy boolean? the old shape, which also has `column` and `group`
---@return PrsDashboardSectionConfig? section nil when invalid
---@return string? problem
local function parse_custom(section, legacy)
	if type(section) ~= "table" then
		return nil, "is not a table"
	elseif not filled(section.name) and not filled(section.title) then
		return nil, "needs a `name`"
	elseif section.description ~= nil and type(section.description) ~= "string" then
		return nil, "`description` must be a string"
	elseif not filled(section.query) then
		return nil, "needs a `query`"
	end
	local column, group = section.column, section.group
	if legacy and column ~= nil and not filled(column) then
		return nil, "`column` must be a non-empty string"
	elseif legacy and group ~= nil and not vim.tbl_contains(M.DASHBOARD_GROUPS, group) then
		return nil, string.format("group must be one of %s", table.concat(M.DASHBOARD_GROUPS, ", "))
	elseif section.folded ~= nil and type(section.folded) ~= "boolean" then
		return nil, "`folded` must be a boolean"
	end
	return {
		name = filled(section.name) and section.name or section.title,
		description = filled(section.description) and section.description or nil,
		query = section.query,
		folded = section.folded == true,
		column = legacy and (column or "others") or nil,
		group = legacy and (group or "rest") or nil,
	}
end

local function warn(message)
	notify("Config Error", message, vim.log.levels.WARN)
end

---The old shape (`dashboard.sections` with `column` and `group`, `dashboard.disable`) as the list of
---columns: the sections go where the old rules put them, the built-in ones in their order.
---@param raw_sections any
---@param raw_disable any
---@return PrsDashboardColumnConfig[]
local function translate_legacy(raw_sections, raw_disable)
	local disabled = {}
	for _, id in ipairs(type(raw_disable) == "table" and raw_disable or {}) do
		if vim.tbl_contains(M.DASHBOARD_BUILTINS, id) then
			disabled[id] = true
		else
			warn(string.format('dashboard.disable: unknown section "%s"', tostring(id)))
		end
	end
	local flat = {}
	for _, section in ipairs(require("prs.inbox").SECTIONS) do
		if not disabled[section.id] then
			table.insert(flat, { column = section.column, group = section.group, entry = section.id })
		end
	end
	local rank = { act = 1, wait = 2, rest = 3 }
	for i, raw in ipairs(type(raw_sections) == "table" and raw_sections or {}) do
		local custom, problem = parse_custom(raw, true)
		if custom then
			local at, first = 0, nil
			for index, item in ipairs(flat) do
				if item.column == custom.column then
					first = first or index
					if rank[item.group] <= rank[custom.group] then
						at = index
					end
				end
			end
			---A group before the first one of its column, or a column that is new: at the end.
			local place = at > 0 and at + 1 or (first or #flat + 1)
			table.insert(flat, place, { column = custom.column, group = custom.group, entry = custom })
			custom.column, custom.group, custom.index = nil, nil, i
		else
			warn(string.format("dashboard.sections[%d] %s", i, problem))
		end
	end
	local by_id, order = {}, {}
	for _, item in ipairs(flat) do
		if not by_id[item.column] then
			by_id[item.column] = { id = item.column, title = M.DASHBOARD_COLUMN_TITLES[item.column] or item.column, collapsed = false, sections = {} }
			table.insert(order, item.column)
		end
		table.insert(by_id[item.column].sections, item.entry)
	end
	local columns = {}
	for _, id in ipairs(M.DASHBOARD_COLUMNS) do
		if by_id[id] then
			table.insert(columns, by_id[id])
			by_id[id] = nil
		end
	end
	for _, id in ipairs(order) do
		if by_id[id] then
			table.insert(columns, by_id[id])
		end
	end
	return columns
end

---`dashboard.columns` of the new shape, every entry checked: what is invalid is reported and dropped.
---@param raw any
---@return PrsDashboardColumnConfig[]
local function validate_columns(raw)
	local columns, ids, placed = {}, {}, {}
	if type(raw) ~= "table" or not vim.islist(raw) then
		warn("dashboard.columns: not a list of columns, using the defaults")
		return vim.deepcopy(defaults.dashboard.columns)
	end
	for i, column in ipairs(raw) do
		local where = string.format("dashboard.columns[%d]", i)
		local id, title = type(column) == "table" and column.id, type(column) == "table" and column.title
		local problem
		if type(column) ~= "table" then
			problem = "is not a table"
		elseif title ~= nil and not filled(title) then
			problem = "`title` must be a non-empty string"
		elseif id ~= nil and not filled(id) then
			problem = "`id` must be a non-empty string"
		elseif not filled(title) and not filled(id) then
			problem = "needs a `title`"
		elseif column.collapsed ~= nil and type(column.collapsed) ~= "boolean" then
			problem = "`collapsed` must be a boolean"
		elseif type(column.sections) ~= "table" or not vim.islist(column.sections) or #column.sections == 0 then
			problem = "needs a `sections` list"
		end
		if not problem then
			id = id or title
			if ids[id] then
				problem = string.format("`id` %q is already used by an earlier column", id)
			end
		end
		if problem then
			warn(string.format("%s %s", where, problem))
		else
			ids[id] = true
			local entries = {}
			for j, entry in ipairs(column.sections) do
				local at = string.format("%s.sections[%d]", where, j)
				if type(entry) == "string" then
					if not vim.tbl_contains(M.DASHBOARD_BUILTINS, entry) then
						warn(string.format('%s: unknown built-in section "%s"', at, entry))
					elseif placed[entry] then
						warn(string.format('%s: "%s" is already placed, the first one is kept', at, entry))
					else
						placed[entry] = true
						table.insert(entries, entry)
					end
				else
					local custom, why = parse_custom(entry)
					if custom then
						table.insert(entries, custom)
					else
						warn(string.format("%s %s", at, why))
					end
				end
			end
			if #entries > 0 then
				table.insert(columns, {
					id = id,
					title = filled(title) and title or M.DASHBOARD_COLUMN_TITLES[id] or id,
					collapsed = column.collapsed == true,
					sections = entries,
				})
			else
				warn(where .. " has no valid section")
			end
		end
	end
	if #columns == 0 then
		warn("dashboard.columns: no valid column, using the defaults")
		return vim.deepcopy(defaults.dashboard.columns)
	end
	return columns
end

local function validate(options, legacy)
	local known = {}
	for _, action in ipairs(M.ACTIONS) do
		known[action] = true
	end
	local actions = {}
	for _, action in ipairs(options.menu.actions or {}) do
		if known[action] then
			table.insert(actions, action)
		else
			notify("Config Error", string.format('unknown menu action "%s"', tostring(action)), vim.log.levels.WARN)
		end
	end
	options.menu.actions = actions

	local lists = {}
	for _, list in ipairs(options.lists or {}) do
		if type(list) == "table" and type(list.name) == "string" and list.name ~= "" then
			table.insert(lists, list)
		else
			notify("Config Error", "every `lists` entry needs a `name`", vim.log.levels.WARN)
		end
	end
	options.lists = lists

	local keys = {}
	for action, lhs in pairs(options.dashboard.keys or {}) do
		if vim.tbl_contains(M.DASHBOARD_ACTIONS, action) and type(lhs) == "string" then
			keys[action] = lhs
		else
			notify(
				"Config Error",
				string.format('unknown dashboard action "%s"', tostring(action)),
				vim.log.levels.WARN
			)
		end
	end
	options.dashboard.keys = keys

	local scope = options.dashboard.scope or {}
	local function names(field, pattern)
		local valid = {}
		for _, name in ipairs(type(scope[field]) == "table" and scope[field] or {}) do
			if type(name) == "string" and name:match(pattern) then
				table.insert(valid, name)
			else
				notify(
					"Config Error",
					string.format("dashboard.scope.%s: %q is not a GitHub name", field, tostring(name)),
					vim.log.levels.WARN
				)
			end
		end
		return valid
	end
	options.dashboard.scope = {
		orgs = names("orgs", "^[%w][%w%-]*$"),
		repos = names("repos", "^[%w][%w%-]*/[%w%-%._]+$"),
	}

	if legacy then
		options.dashboard.columns = translate_legacy(legacy.sections, legacy.disable)
	else
		options.dashboard.columns = validate_columns(options.dashboard.columns)
	end

	local dashboard = options.dashboard
	if not vim.tbl_contains(M.DASHBOARD_COPY_FORMATS, dashboard.copy_format) then
		notify(
			"Config Error",
			string.format("dashboard.copy_format: %s is not one of %s, using url", tostring(dashboard.copy_format), table.concat(M.DASHBOARD_COPY_FORMATS, ", ")),
			vim.log.levels.WARN
		)
		dashboard.copy_format = "url"
	end
	if type(dashboard.refresh) ~= "number" or dashboard.refresh < 0 then
		notify("Config Error", string.format("dashboard.refresh: %s is not a number of minutes, using 5", tostring(dashboard.refresh)), vim.log.levels.WARN)
		dashboard.refresh = 5
	end
	if type(dashboard.focus_refresh) ~= "number" or dashboard.focus_refresh < 0 then
		notify("Config Error", string.format("dashboard.focus_refresh: %s is not a number of minutes, using 5", tostring(dashboard.focus_refresh)), vim.log.levels.WARN)
		dashboard.focus_refresh = 5
	end
	if type(dashboard.icons) ~= "table" then
		dashboard.icons = {}
	end
	local stack = type(dashboard.stack) == "table" and dashboard.stack or {}
	if dashboard.stack ~= nil and type(dashboard.stack) ~= "table" then
		notify("Config Error", "dashboard.stack: not a table, using the defaults", vim.log.levels.WARN)
	end
	local long_lived = stack.long_lived
	if long_lived == nil then
		long_lived = defaults.dashboard.stack.long_lived
	elseif not vim.islist(long_lived) or vim.iter(long_lived):any(function(name)
		return type(name) ~= "string" or name == ""
	end) then
		notify("Config Error", "dashboard.stack.long_lived: not a list of branch names, using the defaults", vim.log.levels.WARN)
		long_lived = defaults.dashboard.stack.long_lived
	end
	local shared_base = stack.shared_base
	if shared_base == nil then
		shared_base = defaults.dashboard.stack.shared_base
	elseif type(shared_base) ~= "number" or shared_base < 0 or shared_base ~= math.floor(shared_base) then
		notify("Config Error", string.format("dashboard.stack.shared_base: %s is not a whole number from 0, using 5", tostring(shared_base)), vim.log.levels.WARN)
		shared_base = defaults.dashboard.stack.shared_base
	end
	dashboard.stack = { long_lived = long_lived, shared_base = shared_base }
	dashboard.seen = dashboard.seen ~= false
	dashboard.ascii = dashboard.ascii == true

	local preview = type(dashboard.preview) == "table" and dashboard.preview or {}
	if type(dashboard.preview) ~= "table" then
		notify("Config Error", "dashboard.preview: not a table, using the defaults", vim.log.levels.WARN)
	end
	local min_height = preview.min_height
	if min_height == nil then
		min_height = defaults.dashboard.preview.min_height
	elseif type(min_height) ~= "number" or min_height < M.DASHBOARD_PREVIEW_MIN or min_height ~= math.floor(min_height) then
		notify(
			"Config Error",
			string.format(
				"dashboard.preview.min_height: %s is not a number of rows from %d, using 8",
				tostring(min_height),
				M.DASHBOARD_PREVIEW_MIN
			),
			vim.log.levels.WARN
		)
		min_height = defaults.dashboard.preview.min_height
	end
	local hide = preview.hide_when_small
	if hide ~= nil and type(hide) ~= "boolean" then
		notify(
			"Config Error",
			string.format("dashboard.preview.hide_when_small: %s is not a boolean, using false", tostring(hide)),
			vim.log.levels.WARN
		)
	end
	dashboard.preview = { min_height = min_height, hide_when_small = hide == true }

	local stack_below = options.dashboard.stack_below
	if type(stack_below) ~= "number" or stack_below < 1 or stack_below ~= math.floor(stack_below) then
		notify(
			"Config Error",
			string.format("dashboard.stack_below: %s is not a width, using 120", tostring(stack_below)),
			vim.log.levels.WARN
		)
		options.dashboard.stack_below = 120
	end

	local label = legacy and legacy.widths and "dashboard.columns" or "dashboard.layout"
	local widths = type(dashboard.layout) == "table" and dashboard.layout or {}
	if dashboard.layout ~= nil and type(dashboard.layout) ~= "table" then
		notify("Config Error", label .. ": not a table, using the defaults", vim.log.levels.WARN)
	end
	local function width_of(field, least)
		local value = widths[field]
		local default = defaults.dashboard.layout[field]
		if value == nil then
			return default
		elseif type(value) ~= "number" or value < least or value ~= math.floor(value) then
			notify(
				"Config Error",
				string.format("%s.%s: %s is not a width from %d, using %d", label, field, tostring(value), least, default),
				vim.log.levels.WARN
			)
			return default
		end
		return value
	end
	dashboard.layout = {
		min_width = width_of("min_width", M.DASHBOARD_COLUMNS_MIN_WIDTH),
		folded_width = width_of("folded_width", M.DASHBOARD_FOLDED_WIDTH_MIN),
	}

	local sort = type(options.linked) == "table" and options.linked.sort or nil
	if options.linked ~= nil and type(options.linked) ~= "table" then
		notify("Config Error", "linked: not a table, using the defaults", vim.log.levels.WARN)
	elseif sort ~= nil and not vim.tbl_contains(M.LINKED_SORTS, sort) then
		notify(
			"Config Error",
			string.format("linked.sort: %s is not one of %s, using status", tostring(sort), table.concat(M.LINKED_SORTS, ", ")),
			vim.log.levels.WARN
		)
	end
	options.linked = { sort = vim.tbl_contains(M.LINKED_SORTS, sort) and sort or "status" }
end

---The old shape of the dashboard: `sections`, `disable`, or widths in `columns`.
---@param raw table the `dashboard` option as given
---@return boolean
local function is_legacy(raw)
	if raw.sections ~= nil or raw.disable ~= nil then
		return true
	end
	return type(raw.columns) == "table" and next(raw.columns) ~= nil and not vim.islist(raw.columns)
end

---True while the config given to `setup` has the old dashboard shape: `:checkhealth prs` says so.
M.legacy_dashboard = false

---@param opts PrsConfig?
function M.setup(opts)
	local options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	-- Lists are replaced, never merged index by index with the defaults.
	if opts and opts.lists then
		options.lists = vim.deepcopy(opts.lists)
	end
	if opts and opts.menu and opts.menu.actions then
		options.menu.actions = vim.deepcopy(opts.menu.actions)
	end
	local raw = opts and type(opts.dashboard) == "table" and opts.dashboard or {}
	local legacy
	options.dashboard.columns = vim.deepcopy(defaults.dashboard.columns)
	if raw.columns ~= nil then
		options.dashboard.columns = vim.deepcopy(raw.columns)
	end
	if is_legacy(raw) then
		legacy = { sections = vim.deepcopy(raw.sections), disable = vim.deepcopy(raw.disable) }
		if raw.layout == nil and type(raw.columns) == "table" and next(raw.columns) ~= nil then
			legacy.widths = true
			options.dashboard.layout = vim.deepcopy(raw.columns)
		end
	end
	if raw.layout ~= nil then
		options.dashboard.layout = vim.deepcopy(raw.layout)
	end
	options.dashboard.sections, options.dashboard.disable = nil, nil
	validate(options, legacy)
	M.legacy_dashboard = legacy ~= nil
	M.options = options
end

---@param name string?
---@return PrsListConfig?
function M.get_list(name)
	if not name then
		return M.options.lists[1]
	end
	for _, list in ipairs(M.options.lists) do
		if list.name == name then
			return list
		end
	end
	notify("Config Error", string.format('no list named "%s"', name), vim.log.levels.ERROR)
	return nil
end

---@return string[]
function M.list_names()
	return vim.tbl_map(function(list)
		return list.name
	end, M.options.lists)
end

---@param branch string
---@return boolean
function M.is_protected(branch)
	return vim.tbl_contains(M.options.protected_branches, branch)
end

return M
