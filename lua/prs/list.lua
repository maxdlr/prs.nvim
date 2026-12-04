local config = require("prs.config")
local context = require("prs.context")
local menu = require("prs.menu")
local notify = require("prs.notify")
local pr_api = require("prs.pr")
local render = require("prs.render")
local repo_api = require("prs.repo")
local style = require("prs.style")
local ui = require("prs.ui")

local M = {}

local PREVIEW_NS = vim.api.nvim_create_namespace("prs_list_preview")

---@param item PrsListItem
---@return snacks.picker.Highlight[]
function M.format(item)
	local state = style.pr_state_style(item)
	local chunks = {
		{ state.icon .. " ", ui.fg(state.color) },
		{ string.format("#%-5d ", item.number), "Number" },
	}
	local decision = item.review_decision and style.REVIEWS[item.review_decision]
	table.insert(chunks, decision and { decision.icon .. " ", decision.hl } or { "  " })
	table.insert(chunks, { item.title, "Normal" })
	table.insert(chunks, { "  @" .. item.author, "Special" })
	table.insert(chunks, { "  " .. item.head, "Comment" })
	table.insert(chunks, { "  " .. ui.ago(item.updated_at), "Comment" })
	return chunks
end

-- Full PRs are fetched on hover, cached for the picker's lifetime.
local function make_previewer()
	local cache, pending = {}, {}
	return function(ctx)
		local item = ctx.item
		local key = item.repo .. "#" .. item.pr.number
		local function show(pr)
			ctx.preview:reset()
			local layout = render.layout(pr, { preview = true })
			ctx.preview:set_lines(layout.lines)
			ctx.preview:set_title(string.format("#%d", pr.number))
			vim.bo[ctx.buf].filetype = "markdown"
			vim.api.nvim_buf_clear_namespace(ctx.buf, PREVIEW_NS, 0, -1)
			render.apply_extmarks(ctx.buf, PREVIEW_NS, layout.extmarks)
		end
		if cache[key] then
			show(cache[key])
			return
		end
		ctx.preview:reset()
		ctx.preview:set_lines({ "Loading…" })
		if pending[key] then
			return
		end
		pending[key] = true
		pr_api.fetch(item.repo, item.pr.number, function(pr)
			pending[key] = nil
			if not pr then
				return
			end
			cache[key] = pr
			local picker = ctx.picker
			local current = picker and not picker.closed and picker:current()
			if current and current.pr.number == item.pr.number then
				picker.preview:show(picker, { force = true })
			end
		end)
	end
end

---@param name string?
function M.open(name)
	local list = config.get_list(name)
	if not list then
		return
	end
	context.repo(function(repo, err)
		if err then
			notify.error(err)
			return
		end
		context.branch(function(branch)
			notify.notify("Loading", string.format("listing %s…", list.name), vim.log.levels.INFO, { id = "prs_loading" })
			repo_api.list(list, { repo = repo.name, branch = branch, limit = config.options.limit }, function(prs, list_err)
				if list_err then
					notify.error(list_err)
					return
				end
				if #prs == 0 then
					notify.notify(list.name, "no pull requests", vim.log.levels.INFO)
					return
				end
				local items = {}
				for i, pr in ipairs(prs) do
					table.insert(items, {
						idx = i,
						text = string.format("#%d %s %s %s", pr.number, pr.title, pr.author, pr.head),
						pr = pr,
						repo = repo.name,
					})
				end
				Snacks.picker.pick({
					source = "prs_list",
					main = menu.MAIN,
					title = string.format("%s · %s", list.name, repo.name),
					items = items,
					sort = { fields = { "score:desc", "idx" } },
					format = function(item)
						return M.format(item.pr)
					end,
					preview = make_previewer(),
					confirm = function(picker, item)
						if not item then
							return
						end
						picker:close()
						vim.schedule(function()
							require("prs.view").open(item.repo, item.pr.number)
						end)
					end,
				})
			end)
		end)
	end)
end

return M
