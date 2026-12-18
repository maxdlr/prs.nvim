local helpers = require("tests.helpers")

describe("prs.health", function()
	local health, installed, env

	---@param items PrsHealthItem[]
	---@param status string
	---@param fragment string
	---@return boolean
	local function has(items, status, fragment)
		for _, item in ipairs(items) do
			if item.status == status and item.message:find(fragment, 1, true) then
				return true
			end
		end
		return false
	end

	before_each(function()
		health = require("prs.health")
		helpers.setup()
		installed = { snacks = true, legolar = true }
		env = {}
		health.has_module = function(name)
			return installed[name] == true
		end
		health.executable = function()
			return 1
		end
		health.getenv = function(name)
			return env[name]
		end
		health.system = function(cmd)
			return {
				wait = function()
					return { code = 0, stdout = cmd[1] .. " version 1.0\nmore" }
				end,
			}
		end
	end)

	it("reports everything healthy on a good install", function()
		local items = health.collect()
		assert.is_true(has(items, "ok", "Neovim"))
		assert.is_true(has(items, "ok", "snacks.nvim found"))
		assert.is_true(has(items, "ok", "honcho.nvim found"))
		assert.is_true(has(items, "ok", "legolar.nvim found"))
		assert.is_true(has(items, "ok", "gh version 1.0"))
		assert.is_true(has(items, "ok", "git version 1.0"))
		assert.is_true(has(items, "ok", "configuration is valid"))
	end)

	it("warns about the old dashboard config shape, and not about the new one", function()
		local config = require("prs.config")
		config.setup({ dashboard = { disable = { "ready" } } })
		assert.is_true(has(health.collect(), "warn", "old dashboard config shape"))
		config.setup({ dashboard = { columns = { { id = "mine", sections = { "to_act" } } } } })
		assert.is_false(has(health.collect(), "warn", "old dashboard config shape"))
		config.setup({})
	end)

	it("errors when snacks, gh and git are missing", function()
		installed = {}
		health.executable = function()
			return 0
		end
		local items = health.collect()
		assert.is_true(has(items, "error", "snacks.nvim not found"))
		assert.is_true(has(items, "error", "`gh` not found"))
		assert.is_true(has(items, "error", "`git` not found"))
	end)

	it("only says whether a token variable is set, never its value", function()
		env = { GH_TOKEN = "never-printed" }
		local items = health.collect()
		assert.is_true(has(items, "info", "GH_TOKEN is set"))
		for _, item in ipairs(items) do
			assert.is_nil(item.message:find("never-printed", 1, true))
		end
	end)

	it("errors on an invalid configuration", function()
		local _, restore = helpers.capture_notifications()
		require("prs.config").setup({ lists = { { name = "Odd", state = "weird" } }, limit = 0 })
		restore()
		local items = health.collect()
		assert.is_true(has(items, "error", 'list "Odd" has state "weird"'))
		assert.is_true(has(items, "error", "`limit` must be a positive number"))
		assert.is_false(has(items, "ok", "configuration is valid"))
	end)

	it("reports through vim.health", function()
		local started
		local real = vim.health
		vim.health = {
			start = function(name)
				started = name
			end,
			ok = function() end,
			warn = function() end,
			error = function() end,
			info = function() end,
		}
		local ok, err = pcall(health.check)
		vim.health = real
		assert(ok, err)
		assert.equals("prs", started)
	end)
end)
