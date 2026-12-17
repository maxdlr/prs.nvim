local links = require("prs.links")

---@param body string
---@param repo string?
---@param number integer?
---@return string[] `owner/repo#12`, with a `!` when surely a PR
local function refs(body, repo, number)
	return vim.tbl_map(function(ref)
		return string.format("%s#%d%s", ref.repo, ref.number, ref.certain and "!" or "")
	end, links.refs(body, repo or "acme/api", number))
end

describe("links.refs", function()
	before_each(function()
		links._reset()
	end)

	it("reads the PR URLs, with a path, a query or a fragment after the number", function()
		assert.same({ "acme/api#12!" }, refs("https://github.com/acme/api/pull/12"))
		assert.same({ "acme/api#12!" }, refs("see https://github.com/acme/api/pull/12/files."))
		assert.same({ "acme/web#3!" }, refs("https://github.com/acme/web/pull/3#issuecomment-99"))
		assert.same({ "acme/web#3!" }, refs("https://github.com/acme/web/pull/3?diff=split"))
		assert.same({ "acme/web#3!" }, refs("[the PR](https://github.com/acme/web/pull/3)"))
		assert.same({ "acme/web#3!" }, refs("<https://github.com/acme/web/pull/3>"))
	end)

	it("reads a URL without its scheme, and of another host", function()
		assert.same({ "acme/web#3!" }, refs("github.com/acme/web/pull/3"))
		assert.same({ "acme/web#3!" }, refs("https://ghe.corp.example/acme/web/pull/3"))
		assert.same({}, refs("xgithub.com/acme/web/pull/3"))
	end)

	it("leaves out the URLs that are no PR", function()
		assert.same({}, refs("https://github.com/acme/web/issues/3"))
		assert.same({}, refs("https://github.com/acme/web/pull/3abc"))
		assert.same({}, refs("https://github.com/acme/web/pulls"))
		assert.same({}, refs("https://github.com/acme/web/commit/abc#12"))
	end)

	it("reads owner/repo#12, which may be an issue", function()
		assert.same({ "acme/web#12" }, refs("Depends on acme/web#12"))
		assert.same({ "acme/web.js#12" }, refs("acme/web.js#12"))
		assert.same({ "acme/web#12" }, refs("(acme/web#12)"))
		assert.same({ "acme/web#12" }, refs("acme/web#12, and more"))
	end)

	it("reads #12 as a ref of the repo of the PR", function()
		assert.same({ "acme/api#12" }, refs("Closes #12"))
		assert.same({ "acme/api#12" }, refs("#12"))
		assert.same({ "other/lib#12" }, refs("#12", "other/lib"))
		assert.same({ "acme/api#12", "acme/api#13" }, refs("(#12) and [#13]"))
	end)

	it("does not read what only looks like a reference", function()
		assert.same({}, refs("&#12;"))
		assert.same({}, refs("color: #123456x"))
		assert.same({}, refs("abc#12"))
		assert.same({}, refs("a/b/c#12"))
		assert.same({}, refs("src/foo/bar#12"))
		assert.same({}, refs("# 12"))
		assert.same({}, refs("##12"))
		assert.same({}, refs("#12abc"))
		assert.same({}, refs("#"))
		assert.same({}, refs("https://example.com/page#12"))
		assert.same({}, refs("https://example.com/page/#12"))
		assert.same({}, refs("file.lua#12"))
	end)

	it("leaves out fenced blocks, inline code and HTML comments", function()
		assert.same({}, refs("```\n#12\nacme/web#13\n```"))
		assert.same({}, refs("~~~sh\n#12\n~~~"))
		assert.same({ "acme/api#14" }, refs("```\n#12\n```\nand #14"))
		assert.same({}, refs("run `git log #12` now"))
		assert.same({}, refs("run ``a ` #12`` now"))
		assert.same({}, refs("<!-- Closes #12 -->"))
		assert.same({}, refs("<!--\nmulti\nline #12\n-->"))
		assert.same({ "acme/api#15" }, refs("<!-- #12 -->\n#15"))
		assert.same({}, refs("```\nhttps://github.com/acme/web/pull/3\n```"))
	end)

	it("keeps the refs of text around a closed fence, and ends a fence on its own marker", function()
		assert.same({ "acme/api#1", "acme/api#3" }, refs("#1\n````\n```\n#2\n````\n#3"))
		assert.same({ "acme/api#1" }, refs("#1\n```\n#2"))
	end)

	it("lists each PR once, in order, and says when one is surely a PR", function()
		assert.same(
			{ "acme/api#12!", "acme/api#13", "acme/web#5" },
			refs("#12 then https://github.com/acme/api/pull/12, #13, #13, acme/web#5, acme/web#5")
		)
		assert.same({ "acme/api#12!" }, refs("https://github.com/acme/api/pull/12 and #12"))
		assert.same({ "ACME/API#12!" }, refs("https://github.com/ACME/API/pull/12 and #12"))
	end)

	it("drops the PR itself", function()
		assert.same({ "acme/api#13" }, refs("#7 #13 https://github.com/acme/api/pull/7", "acme/api", 7))
		assert.same({ "acme/api#7" }, refs("acme/api#7", "acme/web", 7))
		assert.same({}, refs("ACME/API#7", "acme/api", 7))
	end)

	it("reads a real description", function()
		local body = table.concat({
			"## Summary",
			"",
			"Part 2 of the split started in #101. Follows https://github.com/acme/api/pull/100.",
			"",
			"Fixes #55 and acme/infra#9.",
			"",
			"```sh",
			"git revert #77",
			"```",
			"",
			"- [ ] Stacked on #102",
			"<!-- reviewers: see #1 -->",
		}, "\n")
		assert.same(
			{ "acme/api#101", "acme/api#100!", "acme/api#55", "acme/infra#9", "acme/api#102" },
			refs(body, "acme/api", 103)
		)
	end)

	it("gives nothing for no text", function()
		assert.same({}, refs(""))
		assert.same({}, links.refs(nil, "acme/api"))
		assert.same({}, links.refs(42, "acme/api"))
	end)

	it("parses a body once per repo", function()
		local first = links.refs("#12", "acme/api")
		assert.same({ "acme/api#12" }, refs("#12", "acme/api"))
		assert.same({ "other/lib#12" }, refs("#12", "other/lib"))
		assert.equals(first[1].number, links.refs("#12", "acme/api")[1].number)
	end)

	it("keeps a long description fast", function()
		local body = string.rep("some words and `code #1` and #2 and text\n", 2000)
		local started = vim.uv.hrtime()
		assert.same({ "acme/api#2" }, refs(body))
		assert.is_true((vim.uv.hrtime() - started) / 1e6 < 500)
	end)
end)

describe("links.parse_ref", function()
	it("reads a URL, owner/repo#12 and #12 with a default repo", function()
		assert.same({ "acme/api", 42, true }, { links.parse_ref("https://github.com/acme/api/pull/42/files#diff-1") })
		assert.same({ "acme/api", 42, false }, { links.parse_ref("acme/api#42") })
		assert.same({ "acme/api", 42, false }, { links.parse_ref("#42", "acme/api") })
		assert.same({ "acme/api", 42, false }, { links.parse_ref("  acme/api#42\n") })
		assert.same({ "acme/api", 42, true }, { links.parse_ref("github.com/acme/api/pull/42") })
	end)

	it("gives nothing for the rest", function()
		assert.is_nil(links.parse_ref("#42"))
		assert.is_nil(links.parse_ref("acme/api#42x"))
		assert.is_nil(links.parse_ref("https://github.com/acme/api/issues/42"))
		assert.is_nil(links.parse_ref("fix #42", "acme/api"))
		assert.is_nil(links.parse_ref(nil))
		assert.is_nil(links.parse_ref(""))
	end)

	it("is the one of require('prs')", function()
		assert.same({ "acme/api", 4, false }, { require("prs").parse_ref("acme/api#4") })
	end)
end)

describe("links.ref_at", function()
	local LINE = "see #12, acme/web#5 and https://github.com/acme/api/pull/9 ok"

	it("finds the reference that covers the column, whatever its form", function()
		assert.same({ "acme/api", 12, false }, { links.ref_at(LINE, 4, "acme/api") })
		assert.same({ "acme/api", 12, false }, { links.ref_at(LINE, 6, "acme/api") })
		assert.same({ "acme/web", 5, false }, { links.ref_at(LINE, 10, "acme/api") })
		assert.same({ "acme/web", 5, false }, { links.ref_at(LINE, 18, "acme/api") })
		assert.same({ "acme/api", 9, true }, { links.ref_at(LINE, 30, "acme/api") })
	end)

	it("finds nothing between them, or a #12 without a default repo", function()
		assert.is_nil(links.ref_at(LINE, 0, "acme/api"))
		assert.is_nil(links.ref_at(LINE, 7, "acme/api"))
		assert.is_nil(links.ref_at(LINE, 4))
		assert.same({ "acme/web", 5, false }, { links.ref_at(LINE, 10) })
	end)
end)

describe("links.of", function()
	---@param number integer
	---@param fields table?
	---@return PrsLinkSource
	local function pr(number, fields)
		return vim.tbl_extend("force", {
			repo = "acme/api",
			number = number,
			title = "PR " .. number,
			body = "",
			head = "b" .. number,
			base = "main",
		}, fields or {})
	end

	---@param list PrsLink[]
	---@return string[]
	local function summary(list)
		return vim.tbl_map(function(link)
			return string.format("%d%s%s", link.number, link.pr and "*" or "", #link.notes > 0 and (" " .. table.concat(link.notes, "+")) or "")
		end, list)
	end

	before_each(function()
		links._reset()
	end)

	it("lists what the description names, known PRs with their title", function()
		local held = { pr(1, { body = "needs #2 and #30 and acme/web#4" }), pr(2) }
		local list = links.of(links.index(held), held[1])
		assert.same({ "2*", "30", "4" }, summary(list))
		assert.equals("PR 2", list[1].title)
		assert.is_true(list[1].certain)
		assert.is_false(list[2].certain)
		assert.is_nil(list[2].title)
		assert.same({ "acme/web", 4 }, { list[3].repo, list[3].number })
	end)

	it("adds the PRs that name this one, marked links here", function()
		local held = { pr(1), pr(2, { body = "after #1" }), pr(3, { body = "https://github.com/acme/api/pull/1" }), pr(4) }
		assert.same({ "2* links here", "3* links here" }, summary(links.of(links.index(held), held[1])))
		assert.same({}, summary(links.of(links.index(held), held[4])))
	end)

	it("marks the PRs the description names as mentioned, and no other", function()
		local held = { pr(1, { body = "needs #2" }), pr(2, { body = "after #1" }), pr(3, { body = "see #1" }) }
		local list = links.of(links.index(held), held[1])
		assert.same({ 2, 3 }, vim.tbl_map(function(link)
			return link.number
		end, list))
		assert.is_true(list[1].mentioned)
		assert.is_nil(list[2].mentioned)
	end)

	it("merges a PR found both ways, and never lists the PR itself", function()
		local held = { pr(1, { body = "#2 and #1" }), pr(2, { body = "back to #1" }) }
		assert.same({ "2* links here" }, summary(links.of(links.index(held), held[1])))
	end)

	it("counts a stack both ways: the parent, and the children", function()
		local held = {
			pr(1, { head = "a", base = "main" }),
			pr(2, { head = "b", base = "a" }),
			pr(3, { head = "c", base = "b" }),
		}
		local index = links.index(held)
		assert.same({ "2* stack child" }, summary(links.of(index, held[1])))
		assert.same({ "1* stack parent", "3* stack child" }, summary(links.of(index, held[2])))
		assert.same({ "2* stack parent" }, summary(links.of(index, held[3])))
	end)

	it("keeps stacks inside one repo, and ignores an empty branch", function()
		local held = {
			pr(1, { head = "a", base = "main" }),
			pr(2, { repo = "acme/web", head = "b", base = "a" }),
			pr(3, { head = "", base = "" }),
			pr(4, { head = "", base = "" }),
		}
		local index = links.index(held)
		assert.same({}, summary(links.of(index, held[1])))
		assert.same({}, summary(links.of(index, held[3])))
	end)

	it("says a PR is sure when it is held or its URL was written", function()
		local held = { pr(1, { body = "#2 #3 https://github.com/acme/api/pull/4" }), pr(2) }
		local list = links.of(links.index(held), held[1])
		assert.same({ true, false, true }, vim.tbl_map(links.is_sure, list))
	end)

	it("serves a PR the index does not hold", function()
		local held = { pr(2, { body = "see #7" }) }
		local outsider = pr(7, { body = "#8" })
		assert.same({ "8", "2* links here" }, summary(links.of(links.index(held), outsider)))
	end)

	it("counts a PR held twice once", function()
		local held = { pr(1), pr(2, { body = "#1" }), pr(2, { body = "#1" }) }
		assert.same({ "2* links here" }, summary(links.of(links.index(held), held[1])))
	end)
end)
