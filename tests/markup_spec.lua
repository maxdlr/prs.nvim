local markup = require("prs.markup")

local OVERVIEW = table.concat({
	"<!-- ccr-overview-v2 -->",
	"",
	"### 🟡 Changes recommended",
	"",
	"An active finding remains.",
	"",
	"<details open>",
	"<summary><strong>2 open issues</strong></summary>",
	"",
	'- <picture><source media="(prefers-color-scheme: dark)" srcset="https://x/low-v2-dark.svg"><img src="https://x/low-v2-light.png" alt="Low severity" width="62" height="18" align="texttop"></picture> [Add a test](https://github.com/o/r/pull/1#discussion_r1) · New',
	'- <picture><img src="https://x/high-v2-light.png" alt="High severity"></picture> [Fix the bug](https://github.com/o/r/pull/1#discussion_r2) · New',
	"</details>",
	"",
	"<details>",
	"<summary><strong>What changed in this PR</strong></summary>",
	"",
	"| File | Description |",
	"| ---- | ----------- |",
	"| `src/\226\128\139api/\226\128\139a.ts` | Gates it. |",
	"</details>",
	"",
	"<sub>Review effort: Lite</sub>",
	"",
}, "\n")

describe("markup.clean", function()
	local body, flags = markup.clean(OVERVIEW)
	local lines = vim.split(body, "\n", { plain = true })

	it("turns the overview's HTML into readable markdown", function()
		assert.same({
			"### 🟡 Changes recommended",
			"",
			"An active finding remains.",
			"",
			"**2 open issues**",
			"",
			"- [Add a test](https://github.com/o/r/pull/1#discussion_r1) · New",
			"- [Fix the bug](https://github.com/o/r/pull/1#discussion_r2) · New",
			"",
			"**What changed in this PR**",
			"",
			"| File | Description |",
			"| ---- | ----------- |",
			"| `src/api/a.ts` | Gates it. |",
			"",
			"Review effort: Lite",
		}, lines)
	end)

	it("keeps each severity badge as a flag on its line", function()
		assert.same({ [7] = "low", [8] = "high" }, flags)
	end)

	it("leaves plain markdown, and `<` in prose, untouched", function()
		local plain = "Use `Vec<String>` here, a < b and <T>.\n\n- [link](https://x)\n\n[1]: https://example.com"
		local same, none = markup.clean(plain)
		assert.equals(plain, same)
		assert.is_nil(none)
	end)

	it("reduces a bot's HTML (Vercel) to its text and markdown links", function()
		local cleaned = markup.clean(table.concat({
			"[vc]: #iMnOC61eyJpc01vbm9yZXBvIjp0cnVl",
			"The latest updates on your projects. Learn more about [Vercel for GitHub](https://vercel.link/x).",
			"",
			"| Project | Deployment | Updated |",
			"| :--- | :----- | :----- |",
			'| <a href="https://vercel.com/p"><sup><img src="https://vercel.com/avatar" width="16" alt="" /></sup></a> [demo](https://vercel.com/p) | ![Ready](https://vercel.com/ready.svg) [Ready](https://vercel.com/d) | <relative-time datetime="2026-12-02T09:53:04.828Z">Dec 2, 2026 9:53am UTC</relative-time> |',
			"",
			'<a href="https://vercel.com/request-review"><picture><source media="x" srcset="y"><img src="z" alt="Request Review"></picture></a>',
			"",
		}, "\n"))
		assert.same({
			"The latest updates on your projects. Learn more about [Vercel for GitHub](https://vercel.link/x).",
			"",
			"| Project | Deployment | Updated |",
			"| :--- | :----- | :----- |",
			"| [demo](https://vercel.com/p) | [Ready](https://vercel.com/d) | Dec 2, 2026 9:53am UTC |",
			"",
			"[Request Review](https://vercel.com/request-review)",
		}, vim.split(cleaned, "\n", { plain = true }))
	end)

end)

describe("markup.tables", function()
	local lines = {
		"Intro",
		"| Project | Deployment | Updated |",
		"| :--- | :----- | :----- |",
		"| [demo](https://vercel.com/p) | `src/a.ts` | Dec 2, 2026 |",
		"after",
	}

	local function text(chunks)
		return table.concat(vim.tbl_map(function(c)
			return c[1]
		end, chunks))
	end

	it("lays out pipe tables by displayed width, one line per line", function()
		local tables = markup.tables(lines)
		local rows = vim.tbl_keys(tables)
		table.sort(rows)
		assert.same({ 2, 3, 4 }, rows)
		assert.equals("│ Project │ Deployment │ Updated     │", text(tables[2]))
		assert.equals("├─────────┼────────────┼─────────────┤", text(tables[3]))
		assert.equals("│ demo    │ src/a.ts   │ Dec 2, 2026 │", text(tables[4]))
	end)

	it("keeps each link's URL on its text, and code as code", function()
		local row = markup.tables(lines)[4]
		local demo, code
		for _, chunk in ipairs(row) do
			if chunk[1] == "demo" then
				demo = chunk
			elseif chunk[1] == "src/a.ts" then
				code = chunk
			end
		end
		assert.equals("https://vercel.com/p", demo.url)
		assert.equals("Underlined", demo[2])
		assert.equals("@markup.raw", code[2])
	end)

	it("leaves pipes that aren't a table alone", function()
		assert.same({}, markup.tables({ "| not a table |", "plain text" }))
		assert.same({ "a | b" }, markup.plain_lines("a | b"))
	end)
end)

describe("markup.clean blank lines", function()
	it("shows runs of blank lines as one, like GitHub, but not inside code", function()
		assert.equals("a\n\nb", (markup.clean("a\n\n\n \nb")))
		assert.equals("a\n\n```\nx\n\n\ny\n```", (markup.clean("a\n\n\n```\nx\n\n\ny\n```")))
		assert.equals("a\n\nb", (markup.clean("a\n\nb")))
	end)
end)
