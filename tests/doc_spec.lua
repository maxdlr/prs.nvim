describe("doc/prs.txt", function()
	local doc

	before_each(function()
		local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
		doc = table.concat(vim.fn.readfile(root .. "/doc/prs.txt"), "\n")
	end)

	it("documents every command and launcher action", function()
		for _, name in ipairs({ "Prs", "PrsView", "PrsList", "PrsDiff" }) do
			assert.is_truthy(doc:find("*:" .. name .. "*", 1, true), "no help tag for :" .. name)
		end
		for _, action in ipairs(require("prs.config").ACTIONS) do
			assert.is_truthy(doc:find("  " .. action, 1, true), "the help does not mention " .. action)
		end
	end)

	it("documents every public function", function()
		for name, value in pairs(require("prs")) do
			if type(value) == "function" then
				assert.is_truthy(doc:find("*prs." .. name .. "()*", 1, true), "no help tag for " .. name)
			end
		end
	end)

	it("documents every default option", function()
		local function walk(prefix, tbl)
			for key, value in pairs(tbl) do
				if type(key) == "string" then
					local path = prefix == "" and key or (prefix .. "." .. key)
					local leaf = doc:find(path, 1, true) or doc:find(key, 1, true)
					assert.is_truthy(leaf, "the help does not mention " .. path)
					if type(value) == "table" and key ~= "lists" and key ~= "actions" then
						walk(path, value)
					end
				end
			end
		end
		walk("", require("prs.config").options)
	end)

	it("keeps lines within 80 columns", function()
		for number, line in ipairs(vim.split(doc, "\n", { plain = true })) do
			assert.is_true(vim.fn.strdisplaywidth(line) <= 80, "line " .. number .. " is wider than 80 columns")
		end
	end)
end)
