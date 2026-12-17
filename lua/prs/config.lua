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
---@field title string? Same as `name`, kept for older configs: used when there is no `name`
---@field description string? What the section is for: a line under its title, cut to the width; the whole text is in the PR menu
---@field query string A raw GitHub search, used as it is: neither `is:pr` nor the scope is added
---@field column string? `mine`, `others` (default), or the title of a column of your own: sections of one name share it
---@field group 'act'|'wait'|'rest'? default `rest`
---@field folded boolean? folded into one line when the dashboard opens (default false)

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

---@class PrsDashboardColumns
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
---@field disable string[] Ids of built-in sections to leave out (`config.DASHBOARD_BUILTINS`)
---@field keys table<string, string> Buffer-local mappings of the dashboard's actions, by action (`config.DASHBOARD_ACTIONS`); none by default
---@field scope PrsDashboardScope Where the dashboard looks
---@field sections PrsDashboardSectionConfig[] Sections of your own, after the built-in ones of their group
---@field stack_below integer Host width under which the columns become one, My PRs first
---@field columns PrsDashboardColumns Width of the columns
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
		sections = {},
		stack_below = 120,
		columns = { min_width = 50, folded_width = 6 },
		stack = { long_lived = { "main", "master", "develop", "development", "dev", "trunk" }, shared_base = 5 },
		seen = true,
		copy_format = "url",
		refresh = 5,
		focus_refresh = 5,
		icons = {},
		ascii = false,
		disable = {},
		preview = { min_height = 8, hide_when_small = false },
	},
	linked = { sort = "status" },
	limit = 100,
}

M.options = vim.deepcopy(defaults)

local function validate(options)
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

	local function filled(value)
		return type(value) == "string" and vim.trim(value) ~= ""
	end
	local sections = {}
	for i, section in ipairs(type(options.dashboard.sections) == "table" and options.dashboard.sections or {}) do
		local column, group = type(section) == "table" and section.column, type(section) == "table" and section.group
		local problem
		if type(section) ~= "table" then
			problem = "is not a table"
		elseif not filled(section.name) and not filled(section.title) then
			problem = "needs a `name`"
		elseif section.description ~= nil and type(section.description) ~= "string" then
			problem = "`description` must be a string"
		elseif not filled(section.query) then
			problem = "needs a `query`"
		elseif column ~= nil and not filled(column) then
			problem = "`column` must be a non-empty string"
		elseif group ~= nil and not vim.tbl_contains(M.DASHBOARD_GROUPS, group) then
			problem = string.format("group must be one of %s", table.concat(M.DASHBOARD_GROUPS, ", "))
		elseif section.folded ~= nil and type(section.folded) ~= "boolean" then
			problem = "`folded` must be a boolean"
		end
		if problem then
			notify("Config Error", string.format("dashboard.sections[%d] %s", i, problem), vim.log.levels.WARN)
		else
			table.insert(sections, {
				name = filled(section.name) and section.name or section.title,
				description = filled(section.description) and section.description or nil,
				query = section.query,
				column = column or "others",
				group = group or "rest",
				folded = section.folded == true,
			})
		end
	end
	options.dashboard.sections = sections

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
	local disabled = {}
	for _, id in ipairs(type(dashboard.disable) == "table" and dashboard.disable or {}) do
		if vim.tbl_contains(M.DASHBOARD_BUILTINS, id) then
			table.insert(disabled, id)
		else
			notify("Config Error", string.format('dashboard.disable: unknown section "%s"', tostring(id)), vim.log.levels.WARN)
		end
	end
	dashboard.disable = disabled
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

	local widths = type(dashboard.columns) == "table" and dashboard.columns or {}
	if dashboard.columns ~= nil and type(dashboard.columns) ~= "table" then
		notify("Config Error", "dashboard.columns: not a table, using the defaults", vim.log.levels.WARN)
	end
	local function width_of(field, least)
		local value = widths[field]
		local default = defaults.dashboard.columns[field]
		if value == nil then
			return default
		elseif type(value) ~= "number" or value < least or value ~= math.floor(value) then
			notify(
				"Config Error",
				string.format("dashboard.columns.%s: %s is not a width from %d, using %d", field, tostring(value), least, default),
				vim.log.levels.WARN
			)
			return default
		end
		return value
	end
	dashboard.columns = {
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

---@param opts PrsConfig?
function M.setup(opts)
	local options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	-- Lists are replaced, never merged index by index with the defaults.
	if opts and opts.lists then
		options.lists = vim.deepcopy(opts.lists)
	end
	if opts and opts.dashboard and opts.dashboard.sections then
		options.dashboard.sections = vim.deepcopy(opts.dashboard.sections)
	end
	if opts and opts.menu and opts.menu.actions then
		options.menu.actions = vim.deepcopy(opts.menu.actions)
	end
	validate(options)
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
