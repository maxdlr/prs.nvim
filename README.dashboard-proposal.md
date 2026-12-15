# README proposal: the dashboard

Proposal only: `README.md` is not touched. Three insertions.

## 1. In "Usage" (after the PR buffer keys table)

### Dashboard

`:Prs dashboard` opens every PR that concerns you, across all of GitHub, in a
new tab. Two columns: yours (To act, Waiting review, Ready to merge, CI
failing, Drafts) and the others' (To review, Waiting author, Back to me,
Mentioned). Empty sections are hidden. A float at the bottom previews the PR
under the cursor.

| Key                       | Action                                     |
| ------------------------- | ------------------------------------------ |
| `<CR>`                    | Menu: open in a PR buffer or a split, browser, copy URL, checkout, re-request review, comments, section description |
| `K`                       | Comments of the PR (float, `<CR>` jumps to a comment) |
| `gb`                      | Open the PR buffer in a split to the right |
| `yy`                      | Copy the PR (`dashboard.copy_format`)      |
| `y` (visual)              | Copy the selected PRs, one a line          |
| `za`                      | Fold the repo group / unfold the section   |
| `go`                      | Open in the browser                        |
| `<C-h>` `<C-j>` `<C-k>` `<C-l>` | Move between sections                |
| `R`                       | Refresh                                    |
| `?`                       | Help                                       |
| `q`                       | Close, back where you were                 |

Rows show the title only (repo in the header, number in the preview), oldest
first, with a `newer than a week` step. A PR based on another open PR's branch
is drawn under it as a stack (`├─ └─`). Custom sections
(`dashboard.sections`, any number) take a `name` and a `description`.

Rows also show a dot when the PR changed since you last saw it, CI and
review icons (configurable, ASCII fallback), the comments waiting on you, the
author of others' PRs, and `2/3` / `blocked by parent` in stacks. A built-in
"Waiting on my reply" section lists the threads where someone else has the
last word. The data refreshes every `dashboard.refresh` minutes (default 5)
while the dashboard shows.

Only `yy`, `gb`, `K` and `za` are default keys. Bind the other actions in the setup:

```lua
require("prs").setup({
  dashboard = { keys = { url = "gy", view = "gv" } },
})
```

Or map `<Plug>(prs-dashboard-{view,split,browser,url,copy_section,checkout,rerequest,comments,description,fold_repo,fold_section,airtable,airtable_copy})`.

### Airtable (optional)

With airtable.nvim installed, the `<CR>` menu of the PR buffer and of the
dashboard gets "Open Airtable record" (the records linked in the PR
description, in a split) and "Copy for Airtable" (pick a record: its URL in
`+`, the PR URL in `"p`). Dashboard rows with a record link show `▦`.
Bind them with `<Plug>(prs-airtable-open)` and `<Plug>(prs-airtable-copy)`.

For a statusline: `require("prs").dashboard_status()` returns
`2 to act · 4 to review` from the last load (it never fetches).

## 2. In the feature table (after "Review diff of the current branch's PR")

| Feature                                   | Command                   | Default key |
| ----------------------------------------- | ------------------------- | ----------- |
| PR dashboard, in a new tab                | `:Prs dashboard`          |             |
| Dashboard counts for a statusline         | `require('prs').dashboard_status()` |   |

## 3. A new table, "Dashboard"

| Feature                                   | Where                     | Default key |
| ----------------------------------------- | ------------------------- | ----------- |
| Actions menu of the PR                    | Dashboard                 | `<CR>`      |
| Comments of the PR                        | Dashboard                 | `K`         |
| Open the PR in a split to the right       | Dashboard                 | `gb`        |
| Copy the PR URL                           | Dashboard                 | `yy`        |
| Open the PR in the browser                | Dashboard                 | `go`        |
| Move between sections                     | Dashboard                 | `<C-h/j/k/l>` |
| Refresh / help / close                    | Dashboard                 | `R` / `?` / `q` |
| Open in a PR buffer, copy URL, checkout, re-request review | Dashboard `<CR>` menu | via `dashboard.keys` |
