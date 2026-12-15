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
| `<CR>`                    | Menu: open in a PR buffer, browser, copy URL, checkout, re-request review |
| `K`                       | The PR in full                             |
| `go`                      | Open in the browser                        |
| `<C-h>` `<C-j>` `<C-k>` `<C-l>` | Move between sections                |
| `R`                       | Refresh                                    |
| `?`                       | Help                                       |
| `q`                       | Close, back where you were                 |

The menu's actions have no key by default. Bind them in the setup:

```lua
require("prs").setup({
  dashboard = { keys = { url = "gy", view = "gv" } },
})
```

Or map `<Plug>(prs-dashboard-{view,browser,url,checkout,rerequest})`.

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
| Preview the PR in full                    | Dashboard                 | `K`         |
| Open the PR in the browser                | Dashboard                 | `go`        |
| Move between sections                     | Dashboard                 | `<C-h/j/k/l>` |
| Refresh / help / close                    | Dashboard                 | `R` / `?` / `q` |
| Open in a PR buffer, copy URL, checkout, re-request review | Dashboard `<CR>` menu | via `dashboard.keys` |
