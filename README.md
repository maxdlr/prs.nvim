<h1 align="center">prs.nvim</h1>

Manage pull requests from Neovim, from a developer's point of view.

- **A launcher** with the handful of PR tasks you actually do: create, view, find, list,
  review the diff, copy the URL.
- **A PR buffer** where you edit the title and description in place, like any text,
  autosaved. Metadata (assignees, reviewers, labels, base, draft state) lives in the
  `<CR>` menu. Review threads can be resolved and unresolved; their comments and the
  conversation are read-only.
- **A review diff picker**: one entry per hunk, with its review threads in the
  preview. `<CR>` opens the real file in Neovim at that hunk.

Everything goes through the [GitHub CLI](https://cli.github.com), so there's no
token to configure.

## Requirements

- Neovim ≥ 0.10
- [`gh`](https://cli.github.com), logged in (`gh auth login`)
- [snacks.nvim](https://github.com/folke/snacks.nvim) with the picker enabled

## Installation

<details open>
<summary><code>vim.pack</code> (built-in, Neovim ≥ 0.12)</summary>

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

```lua
vim.keymap.set('n', '<leader>gp', function() require('prs').menu() end, { desc = 'PR commands' })
vim.keymap.set('n', '<leader>gd', function() require('prs').diff() end, { desc = 'PR diff' })
```

```vim
:Prs                 " the launcher
:Prs create          " run one launcher action directly (completes)
:PrsView [number]    " open a PR (default: the current branch's)
:PrsList [name]      " open a PR list (completes)
:PrsDiff             " review diff of this buffer's PR, or the current branch's
:e prs://owner/repo/123
```

### Launcher

| Action                      | What it does                                                                                                                                                             |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Create**                  | `gh pr create` as a draft, assigned to `@me`, titled from the last commit, with the repo's PR template as body (or `--fill`). If the branch already has a PR, opens it. |
| **View**                    | The current branch's PR in the PR buffer.                                                                                                                                |
| **Find PR**                 | Asks for a number, opens it.                                                                                                                                             |
| **Resume**                  | The last PR you viewed.                                                                                                                                                  |
| **Diff**                    | The review diff picker for the current branch's PR.                                                                                                                      |
| **List · Open**             | Open PRs (drafts included).                                                                                                                                              |
| **List · Review requested** | Open PRs waiting on your review.                                                                                                                                         |
| **List · Branch**           | The current branch's PRs, in any state.                                                                                                                                  |
| **Open** / **Url**          | The current branch's PR in the browser / its URL to the clipboard.                                                                                                       |
| **Open repo**               | The repo in the browser.                                                                                                                                                 |

Lists open into a picker with a preview; `<CR>` opens the PR buffer.

### PR buffer

~~~
# Fix the login redirect                      ← edit in place, autosaved
 DRAFT  #42  main ← fix-login  @max  +12 −3  4 files
Assignees  @max
Reviewers  ✓ @alice  ○ @bob
Labels      bug   ui
Checks     ✓ 12  ✗ 1   ✓ no conflicts   ○ review required
https://github.com/owner/repo/pull/42

## Description                                ← edit in place, autosaved
…

## Review threads  2 open · 1 resolved
### ▾ src/auth.lua:42         ○ Open   2 comments  za collapse
```diff (hunk excerpt)
@alice · 2d ago
…
### ▸ src/session.lua:10      ✓ Resolved   1 comment  @bob: Done  za expand

## Conversation  3
~~~

| Key       | Action                                                              |
| --------- | ------------------------------------------------------------------- |
| `<CR>`    | Actions menu (below)                                                |
| `]t` `[t` | Next / previous review thread                                       |
| `gf`      | On a thread: open its file at its line. Elsewhere: the usual `gf`. |
| `za`      | On a thread (header or anywhere in it): expand / collapse it        |
| `go`      | Open the URL under the cursor                                       |
| `:w`      | Save pending edits now                                              |

**Editing.** Only the title and the description can be edited. Typing anywhere else
is refused, and an edit that crosses into the read-only text (e.g. `dG`) is
reverted, keeping your field edits. Changes are saved `autosave.debounce_ms` after
you stop typing (title and description in one `gh pr edit`), on `:w`, when you
leave the buffer, and when Neovim exits. The end of the title line shows the state:
`● unsaved`, `… saving`, `✓ saved`, `✗ not saved`.

**Review threads.** Open threads (orange `○ Open`) are expanded: the end of the diff
they're on, then each comment. Resolved threads (green `✓ Resolved`, location dimmed)
are collapsed to one line with the first comment as a summary; `za` expands one to
read it and collapses it back. Set `threads.collapse_resolved = false` to keep them
expanded.

**`<CR>` menu:**

- On a thread (collapsed or expanded): *Resolve thread* / *Unresolve thread*,
  *Expand* / *Collapse thread*, *Open thread file*. Resolving collapses the thread
  and marks it resolved; unresolving expands it again.
- *Diff*, *Checks* (failing first, `<CR>` opens the run), *Checkout branch*
- *Convert to draft* / *Mark ready for review*
- *Assignees*, *Reviewers*, *Labels*: multi-select, current values pre-selected.
  `<Tab>` toggles, `<CR>` applies. Users are the repo's assignable users.
- *Base branch*, *Edit title*, *Edit description*
- *Open in browser*, *Copy URL*, *Refresh*

The buffer has its own filetype, `prs`, highlighted with the markdown treesitter
parser. Your markdown linters, LSPs and formatters don't attach to it.

### Review diff

One entry per hunk: status, path, line, `+adds −dels`, and `💬 n` when it has review
threads. The preview shows the hunk and its threads. Type to filter by path, or
start with `--` to search inside the hunks' contents.

| Key     | Action                                       |
| ------- | -------------------------------------------- |
| `<CR>`  | Open the file in Neovim at the hunk         |
| `<C-b>` | Open the file in the browser's diff view    |
| `<C-y>` | Copy the file's path                         |

When the PR's branch isn't checked out, `<CR>` asks: check it out (`gh pr checkout`)
and open the file, open a read-only snapshot of the file at the PR's head commit
(fetched from GitHub, your working tree is untouched), or open the local file
anyway. Deleted files open as a snapshot from the base branch.

## Configuration

<details>
<summary><b>Defaults</b></summary>

```lua
require('prs').setup({
  -- "View" on these branches says so instead of looking for a PR.
  protected_branches = { 'main', 'master' },

  create = {
    draft = true,
    assignee = '@me',                                  -- false / '' to skip
    template = '.github/pull_request_template.md',     -- relative to the repo root
  },

  -- PR lists. The launcher's List actions are the first three, in order.
  lists = {
    { name = 'Open', state = 'open' },
    { name = 'Review requested', state = 'open', search = 'review-requested:@me' },
    { name = 'Branch', state = 'all', head = '@branch' }, -- @branch: the current branch
    -- other keys: author = '@me', draft = false (hide drafts)
  },

  menu = {
    border_color = '#A1C7FF',
    -- Launcher entries, in order. Remove any you don't want.
    actions = {
      'create', 'view', 'find', 'list', 'list_review', 'list_branch',
      'resume', 'diff', 'open', 'url', 'repo',
    },
  },

  autosave = { enabled = true, debounce_ms = 1000 }, -- false: save on :w only

  style = {
    section_border_character = '▌ ',
    editable_border_color = '#FFA500',
  },

  threads = {
    collapse_resolved = true,
    hunk_lines = 6, -- diff lines shown above each thread
  },

  limit = 100, -- max PRs per list
})
```

</details>

## Scope

- Review comments are **read-only**: threads can be resolved and unresolved, but not
  replied to, and reviews can't be submitted yet.
- No merging or closing.
- Up to 100 review threads, comments and checks are loaded per PR.
- Assignable users and labels are cached for the session; PRs are always re-fetched.

## Development

```sh
make test   # headless Neovim + plenary.nvim (PLENARY_DIR / SNACKS_DIR to override)
make e2e    # live run against real GitHub data; writes are intercepted, never sent
```

`make test` runs isolated from your config and installed plugins. `make e2e` reads
neovim/neovim#42378 (a public PR with review threads) and `../airtable.nvim`
(override with `PRS_E2E_THREADS=owner/repo#N` and `PRS_E2E_REPO=/path/to/clone`).
Every `gh pr edit/ready/checkout/create` it triggers is recorded and asserted
instead of executed.
