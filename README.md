<h1 align="center">prs.nvim</h1>

Manage pull requests from Neovim, from a developer's point of view.

- **A launcher** with the handful of PR tasks you actually do: create, view, find, list,
  review the diff, copy the URL.
- **A PR buffer** where you edit the title and description in place, like any text,
  autosaved. Metadata (assignees, reviewers, labels, base, draft state) lives in the
  `<CR>` menu. Review threads can be replied to, resolved and unresolved; conversation
  comments can be quote-replied; your own comments can be edited.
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

Lists open into a picker with a preview; `<CR>` opens the PR buffer. A PR buffer opens
in the window the cursor was in when you asked for it, even if you moved while it was
loading.

`gb` / `gB` work in any buffer too, by mapping `open_link` (it returns `false` off a PR
link, so it can fall back to another mapping):

```lua
vim.keymap.set('n', 'gb', function() require('prs').open_link({ split = true }) end)
vim.keymap.set('n', 'gB', function() require('prs').open_link() end)
```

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
| `gb`      | On a PR link: open that PR in a vertical split to the right          |
| `gB`      | On a PR link: open that PR in this window                            |
| `K`       | On a PR link: that PR's state, branches, checks, reviewers, labels and the start of its description, in a float (`K` again to enter it). Elsewhere: the usual `K`. |
| `:w`      | Save pending edits now, in the background                           |

**Editing.** Only the title and the description can be edited. Typing anywhere else
is refused, and an edit that crosses into the read-only text (e.g. `dG`) is
reverted, keeping your field edits. Nothing is saved while you're in insert mode:
changes go out `autosave.debounce_ms` after you leave it, or after a normal-mode edit
(title and description in one `gh pr edit`), on `:w`, when you leave the buffer, and
when Neovim exits. Saves never block the cursor; only closing the buffer or quitting
Neovim waits for one still running. The end of the title line shows the state:
`● unsaved`, `… saving`, `✓ saved`, `✗ not saved`.

**Review threads.** Open threads (orange `○ Open`) are expanded: the end of the diff
they're on, then each comment. Resolved threads (green `✓ Resolved`, location dimmed)
are collapsed to one line with the first comment as a summary; `za` expands one to
read it and collapses it back. Set `threads.collapse_resolved = false` to keep them
expanded.

**Comments** are shown as readable markdown: the HTML bots and GitHub put in them
(badges, avatars, hidden data, `<details>`) is reduced to its text, and links to
markdown links, which show as just their text (`style.conceal`). Code blocks are left
as written.

**Suggested changes** (the ` ```suggestion ` blocks GitHub lets you apply, Copilot's
included) show as a diff labelled *Suggested change*: the lines the comment is on as
`-`, the suggestion as `+`. A suggestion on the base side of the diff shows only its
`+` lines. The diff picker's preview shows them the same way.

*Apply suggestion* (`<CR>` on the comment, or on its thread) applies it to your local
file instead of committing it on GitHub. It's an edit of the file's buffer, left
unsaved: you see it, `u` undoes it, `:w` and your commit keep it. The PR's branch must
be checked out (it offers to). It only edits where it's sure:

- the lines it replaces, and the 3 lines above them, must be exactly as they were
  when the comment was written;
- they're looked for at the thread's line, else anywhere in the file, but only if
  they're in exactly one place (your local edits may have moved them);
- otherwise nothing changes and it says why: the lines changed, they're in several
  places, it's already applied, or the thread is outdated (GitHub refuses those too).

**Copilot reviews.** Copilot's review comments carry its severity flag as a pill
(`Low` blue, `Medium` orange, `High` red, after the Copilot icon): on each of its comments, and on the
thread's header (expanded or collapsed) with the thread's highest one. The diff
picker's preview shows it too.
Copilot's review overview in the conversation ("Changes recommended", its list of
issues, "What changed in this PR") is shown as plain markdown instead of the HTML
GitHub renders, with the same pill on each listed issue.

**`<CR>` menu:** what's under the cursor comes first. On a thread, a comment or a
reviewer's handle, their own actions lead the menu. On the title, the description or a
metadata row, the matching PR action moves to the top: *Reviewers* on the reviewers
row, *Labels* on the labels row, *Base branch*, *Checkout* and *Diff* on the first
row, *Checks* and *Merge…* on the checks row, *Open in browser* and *Copy URL* on the
URL. Everything else stays in its usual place. After an action reloads the buffer, the
cursor stays on what it was on (the same comment, thread or row), even when the text
above it changed. If that's inside a thread that just collapsed, it goes to the
thread's folded line.

- On a thread (collapsed or expanded): *Apply suggestion* (when it has one), *Reply…*, *Edit comment…* (with the cursor in
  one of your comments), *Copy comment URL*, *Resolve thread* / *Unresolve thread*,
  *Expand* / *Collapse thread*, *Open thread file*. Resolving collapses the thread and
  marks it resolved; unresolving expands it again.
- On a conversation comment: *Reply…* (a quote reply), *Edit comment…* (yours),
  *Copy comment URL*.
- On a reviewer's handle, once they've reviewed (approved, commented, requested
  changes): *Re-request review*.
- *Diff*, *Checks*, *Checkout branch*
- *Convert to draft* / *Mark ready for review*, *Merge…*, *Close PR…* (open PRs only)
- *Assignees*, *Reviewers*, *Labels*: multi-select, current values pre-selected.
  `<Tab>` toggles, `<CR>` applies. Users are the repo's assignable users.
- *Base branch*, *Edit title*, *Edit description*
- *Open in browser*, *Copy URL*, *Refresh*

**Replying** opens a floating markdown buffer. On a thread, the reply goes into the
thread itself. A conversation comment has no thread on GitHub, so its reply is a new
PR comment that starts with the original quoted (`> @alice: …`), like GitHub's *Quote
reply*; trim it as you like. `<C-CR>` sends, then the PR buffer reloads to show it;
`q` closes. Text closed unsent is kept as a draft and comes back the next time you
reply to the same thread or comment. `<C-CR>` needs a terminal that sends it
distinctly (kitty, WezTerm, Ghostty, Alacritty, iTerm2 with CSI u).

**Editing a comment** opens the same buffer with the comment as you wrote it (the PR
buffer shows bot HTML reduced to text; the edit keeps the original), and `<C-CR>`
saves it. Any comment you wrote can be edited: conversation comments, review
summaries and review thread comments.

**Checks** lists the last commit's checks, failing first. On a GitHub Actions check,
`<CR>` offers its log (only the failed steps when it failed) in a read-only split
(`q` closes it), *Re-run failed jobs…* when it failed, and *Open in browser*. Other
checks open their page directly.

**Merge…** offers the merge methods the repo allows (merge commit, squash, rebase),
skipping the choice when there's only one. **Close PR…** closes without merging. Both
ask for confirmation, with the cursor starting on *Cancel*, and both refuse a PR whose
head is one of `protected_branches`. Merging happens on GitHub only: the branch, remote
and local, is left as it is.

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

### Statusline

`require('prs').statusline()` returns a short summary of the current branch's PR:
failing (`✗`) and pending (`●`) checks, or `✓` when all pass, then the open review
threads, e.g. `PR #12 ✗2 ●1 · 3 threads`. A PR that isn't open shows its state
(`PR #12 merged`). It never blocks: it returns what's cached (`""` until the first
fetch, or when the branch has no PR) and refreshes in the background, at most once a
minute, or every 5 seconds when Neovim regains focus. Nothing runs until it's first
called.

```lua
-- lualine
sections = { lualine_x = { function() return require('prs').statusline() end } }
```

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
    -- Links show as their text, `**` and backticks hide (the cursor line shows
    -- the raw text). false: everything as typed.
    conceal = true,
  },

  threads = {
    collapse_resolved = true,
    hunk_lines = 6, -- diff lines shown above each thread
    -- Faint background of each thread's box, by state (hex). false: no tint.
    background = { open = '#58A6FF', resolved = '#8B949E' },
  },

  limit = 100, -- max PRs per list
})
```

</details>

## Scope

- Comments can be replied to, and yours edited, but not deleted; reviews can't be
  submitted yet. A conversation reply is a new comment: GitHub has no threads there.
- Suggested changes are the ` ```suggestion ` blocks written in comments. Copilot's
  *Suggested changeset* (its autofix) isn't shown: GitHub's API doesn't expose it.
- Merging never deletes the branch. A closed PR can't be reopened from here.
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
Every write it triggers (`gh pr edit/ready/checkout/create/merge/close/comment`, GraphQL
mutations) is recorded and asserted instead of executed.
