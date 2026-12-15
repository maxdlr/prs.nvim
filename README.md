<h1 align="center">prs.nvim</h1>

Manage pull requests from Neovim: a launcher, an editable PR buffer with review
threads, and a review diff picker. Everything goes through the
[GitHub CLI](https://cli.github.com), so there's no token to configure.

<img width="1910" height="1050" alt="Screenshot 2026-12-07 at 18 46 31" src="https://github.com/user-attachments/assets/bf0999f3-05a9-46ce-a882-4d88401675c3" />
<details><summary>More screenshots</summary>
  <img width="1910" height="1050" alt="Screenshot 2026-12-07 at 18 48 05" src="https://github.com/user-attachments/assets/284789a4-b958-4a66-a666-ea2f8a9cffd6" />
  <img width="1910" height="1050" alt="Screenshot 2026-12-07 at 18 49 51" src="https://github.com/user-attachments/assets/3cf97061-7de3-4712-a0ea-a461a109a791" />
  <img width="1910" height="1050" alt="Screenshot 2026-12-07 at 18 50 53" src="https://github.com/user-attachments/assets/dcae7f63-e226-43d4-a31c-39a34d54835d" />
  <img width="1910" height="1050" alt="Screenshot 2026-12-07 at 18 52 40" src="https://github.com/user-attachments/assets/a691a905-5584-43da-81f0-13e12ae9aeb1" />
</details>


## Requirements

- Neovim ≥ 0.10
- [`gh`](https://cli.github.com), logged in (`gh auth login`)
- [snacks.nvim](https://github.com/folke/snacks.nvim) with the picker enabled
- [honcho.nvim](https://github.com/maxdlr/honcho.nvim) with its `focus` and `float` parts, for menus, confirmations and choices (configure their look through `require('honcho').setup()`)

## Installation

<details open>
<summary><code>vim.pack</code> (Neovim ≥ 0.12)</summary>

```lua
vim.pack.add({
  'https://github.com/folke/snacks.nvim',
  'https://github.com/maxdlr/honcho.nvim',
  'https://github.com/maxdlr/prs.nvim',
})
require('prs').setup()
```

</details>

<details>
<summary><a href="https://github.com/folke/lazy.nvim">lazy.nvim</a></summary>

```lua
{
  'maxdlr/prs.nvim',
  dependencies = { 'folke/snacks.nvim', 'maxdlr/honcho.nvim' },
  opts = {},
}
```

</details>

## Usage

```vim
:Prs                 " launcher
:Prs create          " run a launcher action directly
:PrsView [number]    " open a PR (default: the current branch's)
:PrsList [name]      " open a PR list
:PrsDiff             " review diff picker
```

```lua
vim.keymap.set('n', '<leader>gp', function() require('prs').menu() end, { desc = 'PR commands' })
vim.keymap.set('n', '<leader>gd', function() require('prs').diff() end, { desc = 'PR diff' })
-- statusline component, e.g. "PR #12 ✗2 ●1 · 3 threads"
require('prs').statusline()
```

In the PR buffer, edit the title and description in place (autosaved). Keys:

| Key       | Action                                        |
| --------- | --------------------------------------------- |
| `<CR>`    | Actions for what's under the cursor, then the PR's |
| `]t` `[t` | Next / previous review thread                 |
| `za`      | Expand / collapse a thread                    |
| `gf`      | Open a thread's file at its line              |
| `go`      | Open the URL under the cursor                 |
| `gb` `gB` | Open the linked PR in a split / this window   |
| `K`       | Preview the linked PR                         |
| `:w`      | Save now                                      |

<details>
<summary><b>All features</b></summary>

No global keymaps are set; the default keys below are buffer-local to the PR buffer,
a picker, or a float. `<CR> menu` means the PR buffer's `<CR>` actions menu.

Files opened from the PR buffer (`gf`, the diff picker, an applied suggestion) open
beside it: in a window of the tab already showing a file, else a split to its right.

**Launcher**

| Feature                                   | Command                   | Default key |
| ----------------------------------------- | ------------------------- | ----------- |
| Launcher menu                             | `:Prs`                    |             |
| Create a draft PR from the last commit    | `:Prs create`             |             |
| View the current branch's PR              | `:Prs view` / `:PrsView`  |             |
| Open a PR by number                       | `:Prs find` / `:PrsView N` |            |
| Resume the last viewed PR                 | `:Prs resume`             |             |
| Review diff of the current branch's PR    | `:Prs diff` / `:PrsDiff`  |             |
| List · Open                               | `:Prs list` / `:PrsList Open` |         |
| List · Review requested                   | `:Prs list_review`        |             |
| List · Branch                             | `:Prs list_branch`        |             |
| Open the branch's PR in the browser       | `:Prs open`               |             |
| Copy the branch's PR URL                  | `:Prs url`                |             |
| Open the repo in the browser              | `:Prs repo`               |             |
| Open a PR buffer directly                 | `:e prs://owner/repo/N`   |             |
| Statusline summary                        | `require('prs').statusline()` |         |

**PR buffer**

| Feature                                   | Command                   | Default key |
| ----------------------------------------- | ------------------------- | ----------- |
| Actions menu                              |                           | `<CR>`      |
| Edit title / description (autosaved)      | `<CR> menu`               | type in place |
| Save now                                  | `:w`                      |             |
| Next / previous review thread             |                           | `]t` / `[t` |
| Expand / collapse a thread                | `<CR> menu`               | `za`        |
| Open a thread's file at its line          | `<CR> menu`               | `gf`        |
| Open the URL under the cursor             |                           | `go`        |
| Open a linked PR in a split / this window | `require('prs').open_link()` | `gb` / `gB` |
| Preview a linked PR                       |                           | `K`         |
| Reply to a thread / quote-reply a comment | `<CR> menu`               |             |
| Edit your own comment                     | `<CR> menu`               |             |
| Copy a comment's URL                      | `<CR> menu`               |             |
| Resolve / unresolve a thread              | `<CR> menu`               |             |
| Apply a suggested change locally          | `<CR> menu`               |             |
| Re-request a review (on a reviewer)       | `<CR> menu`               |             |
| Diff, checks, checkout branch             | `<CR> menu`               |             |
| Draft / ready, merge, close               | `<CR> menu`               |             |
| Assignees, reviewers, labels, base branch | `<CR> menu`               |             |
| Open in browser, copy URL, refresh        | `<CR> menu`               |             |

**Pickers and floats**

| Feature                                   | Where                     | Default key |
| ----------------------------------------- | ------------------------- | ----------- |
| Open the file at the hunk                 | Diff picker               | `<CR>`      |
| Open the file in the browser's diff       | Diff picker               | `<C-b>`     |
| Copy the file's path                      | Diff picker               | `<C-y>`     |
| Search inside hunks                       | Diff picker               | type `--query` |
| Toggle / apply a multi-select             | Assignees, reviewers, labels | `<Tab>` / `<CR>` |
| Send / close keeping a draft              | Compose float             | `<C-CR>` / `q` |
| Show log, re-run failed jobs              | Checks menu               | `<CR>`      |
| Close a check log                         | Log split                 | `q`         |

</details>

## Configuration

The defaults; pass only what you want to change.

```lua
require('prs').setup({
  -- Branches where "View" says so instead of looking for a PR; merge/close refuse them as head.
  protected_branches = { 'main', 'master' },

  create = {
    -- Create PRs as drafts.
    draft = true,
    -- Passed to --assignee; false or '' to skip.
    assignee = '@me',
    -- PR body template, relative to the repo root; `--fill` when missing.
    template = '.github/pull_request_template.md',
  },

  -- PR lists; the launcher's three List actions are the first three, in order.
  -- Keys: name, state ('open'|'closed'|'merged'|'all'), search, author, head ('@branch' = current), draft (false hides drafts).
  lists = {
    { name = 'Open', state = 'open' },
    { name = 'Review requested', state = 'open', search = 'review-requested:@me' },
    { name = 'Branch', state = 'all', head = '@branch' },
  },

  menu = {
    -- Border color of the menus and the compose float.
    border_color = '#A1C7FF',
    -- Launcher entries, in order.
    actions = { 'create', 'view', 'find', 'list', 'list_review', 'list_branch', 'resume', 'diff', 'open', 'url', 'repo' },
  },

  autosave = {
    -- false: save on :w only.
    enabled = true,
    -- Delay after leaving insert mode before saving.
    debounce_ms = 1000,
  },

  style = {
    -- Left border of the editable sections.
    section_border_character = '▌ ',
    -- Color of that border.
    editable_border_color = '#FFA500',
    -- Show markdown links as their text and hide `**` and backticks.
    conceal = true,
  },

  threads = {
    -- Fold resolved review threads.
    collapse_resolved = true,
    -- Diff lines shown above each thread.
    hunk_lines = 6,
    -- Faint background of thread boxes by state (hex or false); false: no tint.
    background = { open = '#58A6FF', resolved = '#8B949E' },
  },

  -- Max PRs fetched per list.
  limit = 100,
})
```
