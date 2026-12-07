<h1 align="center">prs.nvim</h1>

Manage pull requests from Neovim: a launcher, an editable PR buffer with review
threads, and a review diff picker. Everything goes through the
[GitHub CLI](https://cli.github.com), so there's no token to configure.

## Requirements

- Neovim ≥ 0.10
- [`gh`](https://cli.github.com), logged in (`gh auth login`)
- [snacks.nvim](https://github.com/folke/snacks.nvim) with the picker enabled

## Installation

<details open>
<summary><code>vim.pack</code> (Neovim ≥ 0.12)</summary>

```lua
vim.pack.add({
  'https://github.com/folke/snacks.nvim',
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
  dependencies = { 'folke/snacks.nvim' },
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
