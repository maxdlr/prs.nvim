local honcho = require("honcho")
local notify = require("prs.notify")

---The bridge to airtable.nvim: every call goes through its public API, and nothing here shows
---when it is not installed.
local M = {}

---@class PrsAirtableApi
---@field parse_record_url fun(url: string): string?
---@field open_record fun(id_or_url: string, opts: { split: boolean? }?)
---@field pick_record fun(opts: table?, on_pick: fun(record_id: string, url: string))

---@class PrsAirtableLink
---@field id string record id
---@field url string
---@field text string what the menu shows: the text of a markdown link, else the record id

---@return PrsAirtableApi? nil without airtable.nvim, or with one too old for this API
function M.api()
	local ok, api = pcall(require, "airtable")
	if
		ok
		and type(api) == "table"
		and type(api.parse_record_url) == "function"
		and type(api.open_record) == "function"
		and type(api.pick_record) == "function"
	then
		return api
	end
end

---@type table<string, PrsAirtableLink[]> by body: a body is parsed once per session
local cache = {}

---Characters that end a URL in markdown or prose.
local URL = "https?://airtable%.com/[^%s%)%]>\"'`<]+"

---The Airtable record links of a text, in order, once per record. airtable.nvim decides what a
---record URL is.
---@param body string?
---@return PrsAirtableLink[]
function M.links(body)
	local api = M.api()
	if not api or type(body) ~= "string" or body == "" then
		return {}
	end
	if cache[body] then
		return cache[body]
	end
	local labels = {}
	for text, url in body:gmatch("%[([^%]]*)%]%((" .. URL .. ")%)") do
		labels[url] = labels[url] or vim.trim(text)
	end
	local links, seen = {}, {}
	for url in body:gmatch(URL) do
		url = url:gsub("[%.,;:!?]+$", "")
		local ok, id = pcall(api.parse_record_url, url)
		if ok and type(id) == "string" and not seen[id] then
			seen[id] = true
			local text = labels[url]
			table.insert(links, { id = id, url = url, text = (text and text ~= "") and text or id })
		end
	end
	cache[body] = links
	return links
end

---The Airtable record URL under the cursor, when airtable.nvim is there and has `fn`
---(`open_record`, `hover_record`). Silent otherwise: an absent or older airtable.nvim leaves
---the PR behavior as it is.
---@param fn 'open_record'|'hover_record'
---@return PrsAirtableApi? api
---@return string? url
local function record_url_at_cursor(fn)
	local ok, api = pcall(require, "airtable")
	if not ok or type(api) ~= "table" or type(api.parse_record_url) ~= "function" or type(api[fn]) ~= "function" then
		return nil
	end
	local url = require("prs.ui").url_under_cursor()
	if not url then
		return nil
	end
	local parsed, id = pcall(api.parse_record_url, url)
	if parsed and type(id) == "string" then
		return api, url
	end
end

---Opens the Airtable record linked under the cursor. Safe in an `expr` mapping.
---@param opts { split: boolean? }?
---@return boolean false when the cursor isn't on a record link, or airtable.nvim can't open it
function M.open_at_cursor(opts)
	local api, url = record_url_at_cursor("open_record")
	if not api then
		return false
	end
	vim.schedule(function()
		api.open_record(url, { split = (opts or {}).split })
	end)
	return true
end

---Shows the Airtable record linked under the cursor in a float. Safe in an `expr` mapping.
---@return boolean false when the cursor isn't on a record link, or airtable.nvim can't show it
function M.hover_at_cursor()
	local api, url = record_url_at_cursor("hover_record")
	if not api then
		return false
	end
	vim.schedule(function()
		api.hover_record(url)
	end)
	return true
end

---@param link PrsAirtableLink
local function open(link)
	local api = M.api()
	if api then
		api.open_record(link.url, { split = true })
	end
end

---One link opens in a split; several are listed in a menu, which gives the focus back when
---dismissed.
---@param links PrsAirtableLink[]
function M.open_links(links)
	if #links == 0 then
		notify.notify("No Airtable Link", "the PR description links no Airtable record", vim.log.levels.INFO)
		return
	end
	if #links == 1 then
		return open(links[1])
	end
	local items = vim.tbl_map(function(link)
		return {
			label = link.text,
			desc = link.text ~= link.id and link.id or nil,
			action = function()
				open(link)
			end,
		}
	end, links)
	honcho.menu("Airtable records", items, { border_color = require("prs.config").options.menu.border_color })
end

---Picks a record in airtable.nvim. Its URL goes to the + register, the PR URL to register `p`,
---and the record opens in a split. Nothing is written anywhere else.
---@param pr_url string
function M.copy_for_airtable(pr_url)
	local api = M.api()
	if not api then
		notify.notify("No airtable.nvim", "install airtable.nvim to pick a record", vim.log.levels.INFO)
		return
	end
	api.pick_record({}, function(record_id, url)
		vim.fn.setreg("+", url)
		vim.fn.setreg("p", pr_url)
		notify.notify("Copied", 'record URL in +, PR URL in "p', vim.log.levels.INFO)
		api.open_record(record_id, { split = true })
	end)
end

---For the `<Plug>(prs-airtable-open)` and `<Plug>(prs-airtable-copy)` mappings: the PR of the
---dashboard row under the cursor, else of the PR buffer.
---@param what 'open'|'copy'
function M.at_cursor(what)
	local dashboard = require("prs.dashboard")
	local _, section = dashboard.pr_at_cursor()
	if section then
		return dashboard.run(what == "open" and "airtable" or "airtable_copy")
	end
	local session = require("prs.view").session()
	if not session then
		notify.notify("No PR", "no PR under the cursor", vim.log.levels.INFO)
		return
	end
	if what == "open" then
		M.open_links(M.links(session.pr.body))
	else
		M.copy_for_airtable(session.pr.url)
	end
end

function M._reset()
	cache = {}
end

return M
