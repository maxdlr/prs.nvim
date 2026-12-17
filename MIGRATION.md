# prs.nvim v3: dashboard on legolar.nvim

Step A: mapping and gaps. No code changed in either repo.
Read on 2026-12-16: prs `v3` (clean), legolar `main` (uncommitted).
`D` = `lua/prs/dashboard.lua` (3165 lines), `L` = `lua/prs/dashboard_layout.lua` (820 lines).
Not run: `make test` of either repo (read only turn). The 864 / 464 counts are the ones given.

Verdicts: **replace** (legolar does it), **keep** (prs domain logic), **GAP** (legolar must gain it first, see section 2).

## 1. Behavior map

| # | Behavior | prs code | legolar equivalent | Verdict |
| - | -------- | -------- | ------------------ | ------- |
| 1 | Host buffer `prs://dashboard`, nofile, own filetype | D:3070 `create_model`, D:22 | `legolar.open{ name, filetype }`, `own = true` (H-01) | replace |
| 2 | Reopen after session restore (`BufReadCmd prs://*`) | plugin/prs.lua:63 | not covered (SPEC open point 3) | keep |
| 3 | One view per window showing the host | D:2680 `create_view`, D:2659 `destroy_view`, D:453 `view_of_win`, D:470 `current_view` | `Host.views`, `host.find(win)` (H-04, H-05) | replace |
| 4 | Section floats (open, move, close, no-op skip) | D:876 `place_section`, D:931 `remove_section`, D:846 `float_config` | pane nodes, `pane.place`, `zindex = 20` (H-11..H-13) | replace; content = GAP 1 |
| 5 | Label floats (column, group, empty, collapsed, hidden) | D:992 `place_labels`, D:977 `remove_label` | `pane.labels`, `titles = "label"`, node `column_title` `group_title` `empty` `collapsed_text` `collapsed_note` | replace |
| 6 | Strips (folded column, cues, width) | D:1048 `place_strips`, D:1284 `strip_lines`, D:1314 `strip_width`, D:1257 `column_stats` | `col{ folded, strip_lines, strip_width }` | replace; `column_stats` keep; GAP 2, 3, 10 |
| 7 | Accordion (focused open, others one line) | L:145..320 `stack`, D:1226 `collapsed_line` | `overflow = "accordion"`, `fold = "line"` (L-14..L-22) | replace; text fn keep |
| 8 | `+N more` footer, `+N hidden` line | L:737 `overflow`, D:587 area in `paint` | `cut_marker = "line"`, `Ac-03`, `Ac-04` | replace; `shown` = GAP 1 |
| 9 | Preview float (size, hide, `P`) | D:947 `place_preview`, D:968, D:2061 `toggle_preview`, L:87, L:500..515 | pane with `shrink`, `min`, `drop_below`, `hide_when_small`, `force`; `host:toggle(id)` (Pv-01..05) | replace |
| 10 | Preview content: follow cursor, 150 ms debounce, fetch, cache | D:863 `schedule_preview`, D:1099 `set_preview`, D:1120 `update_preview` | none (app level, SPEC X-04) | keep; hook = GAP 4 |
| 11 | Stacking, hysteresis, `columns.min_width`, `folded_width`, `stack_below` | L:349 `stack_threshold`, L:363 `is_stacked`, view.stacked | options `stack_below=120`, `hysteresis=2`; row `min_width`; column `folded_width` (Bp-01..03) | replace |
| 12 | Custom columns (name, order, titles) | D:1325 `column_order`, D:46 `COLUMN_TITLES`, D:48 `GROUP_TITLES`, D:1440..1470 | tree: one `col{ id, title }` per column in a `row` | keep order and titles; replace `compute` |
| 13 | `=` fold column, last column refuses, focus on first section | D:1956 `fold_column`, `folds.columns` | `host:fold_column`, `<Plug>(legolar-fold-column)` (St-01, St-06, St-07) | replace; `=` map and action stay |
| 14 | `za` folds (section, repo group), `+` content | D:1946 `fold_section`, D:1993 `fold_repo`, D:1929 `redraw_fold`, D:670 `repo_fold_key` | none: a folded section is a pane with `height = 1` and one text line | keep |
| 15 | `<C-hjkl>` between sections, strips, past the edge | D:1709 `M.move`, D:1696 `window_move`, L:774 `neighbor`, D:2564..2657 | `nav.move`, `nav.neighbor` (geometric), `keys.left/down/up/right`, smart-splits (N-01..N-11) | replace |
| 16 | `gp` reveal a PR | D:2012 `reveal`, D:2052 `go_to` | `host:focus(id, line)` (opens a line, scrolls) | keep lookup, unfold of folds; replace focus |
| 17 | Focus restore (origin window and Insert, on open and close) | D:3105 `open`, D:2879 `leave`, D:2911 `close`, model.origin | `Host:show`, `Host:close`, `legolar.focus` (Fc-14, Fc-15) | replace |
| 18 | Menu, prompt focus return (honcho) | D:2455 `menu`, D:1841 `open_float` | n/a | keep (honcho) |
| 19 | `in_host`: splits, `:e`, pickers, `<C-w>x` from a float | D:1671 `in_host`, D:2756 `reclaim`, D:2779 `sync`, D:51 `WINCMD_KEYS`, D:2582..2650, D:2930 | H-14..H-19, `Host:in_host`, `map_window_commands` | replace |
| 20 | `WinNew` redirect, `WinClosed`, `BufDelete` | D:3012..3065 | `Host:on_win_new`, `on_win_closed`, H-15, H-20, H-23 | replace |
| 21 | `topfill` / `show_top` (header above the first PR) | D:829 `show_top` | `pane.show_top(win, node.above, rect.cut)` | replace; needs `above` = GAP 1 |
| 22 | Painting: virtual lines (repo, age, blank, rule, description), spans | D:555 `virt_line`, D:585 `paint`, D:681 `section_plan`, D:743 `section_content` | node `spans`, `above` (static props, `pane.paint`) | content keep; **GAP 1** |
| 23 | Strip virtual lines to fit (`description`, `age`, `blank`, `rule`, `repo`), screen rows | L:690 `screen_rows`, L:707 `strip`, L:737 `overflow` | `legolar.fit.screen_rows`, `fit.strip`, `fit.overflow` (F-01..F-04) | replace (same rules) |
| 24 | Repo headers, PR tree, age step | L:542 `group_by_repo`, L:608 `stack`, L:662 `plan`, D:42 `AGE_STEP` | none | keep (move to `lua/prs/dashboard_rows.lua`) |
| 25 | Header row (`R refresh · ? help`, age of data) | D:1180 `render_header`, D:41 `HINT` | `spec.top` reserves rows; nothing writes them | keep text; **GAP 6** |
| 26 | Refresh on enter (data older than `focus_refresh`) | D:2946 `in_dashboard`, D:2957 `refresh_if_stale`, D:2968 `on_win_enter`, `FocusGained` | `Host:on_win_enter` has no public hook | keep logic; **GAP 4** |
| 27 | Last section, accordion relayout on focus change | D:2983..2998 | `view.last`, `relayout_on_focus = "auto"` (N-16, Ac-06) | replace |
| 28 | Sync scheduling (coalesced), events | D:2824 `schedule_sync`, D:3006 `set_autocmds` | `sync.request`, `sync.attach`, `sync_events` (X-01) | replace |
| 29 | Timer only while a view exists | D:2717 `stop_timer`, D:2726 `_tick`, D:2738 `sync_timer` | none (legolar has no timer, H-27) | keep; **GAP 5** |
| 30 | Highlights: border and active border | D:526 `define_highlights`, D:807..825 `highlight_borders` | `LegolarBorder`, `LegolarBorderActive`, `pane.highlight_borders` (R-07) | replace; **GAP 7** (title) |
| 31 | Content highlights (`PrsDashboard*`, icons, review, CI) | D:157..205, D:526 | none | keep |
| 32 | Cursor per section kept across folds and views | `view.cursors`, `model.memory`, D:906 `CursorMoved` | `host.memory.cursors` (P-04) | replace; preview schedule stays (GAP 4) |
| 33 | `view.focus`: `focus_of`, `nearest_open_section`, `want_focus` | D:1350, D:1385, D:1210 `focus_section` | `nav.focus_pane`, `nav.nearest`, `host.want` (N-14, N-19, N-20) | replace |
| 34 | Read-only buffers, `stopinsert` | D:385 `read_only` | `read_only_insert` (H-02) | replace |
| 35 | Window options of the host and panes | D:410 `window_options` | `WINDOW_OPTIONS`, node `wo`, `restore_win_options` (H-06) | replace |
| 36 | Keys: `<CR>` menu, `K`, `gb`, `go`, `gp`, `yy`, `za`, `=`, `P`, `R`, `q`, `?`, `dashboard.keys`, visual `y` | D:2586 `set_section_keymaps`, D:2564 `set_strip_keymaps`, D:2498 `run` | none for actions; `<C-hjkl>` come from legolar | keep (maps set on own buffers); strips = GAP 3 |
| 37 | `<Plug>(prs-dashboard-{action})` | plugin/prs.lua:39 | n/a | keep |
| 38 | `<Plug>(legolar-*)` | none | `plugin/legolar.lua` (global, unmapped) | new: document in prs help |
| 39 | Data: refresh, requests, version, restore row | D:1620 `refresh`, D:1585 `on_request`, D:1563 `restore_row` | `host:update(id, props)` bumps the version | keep |
| 40 | Per-section rows -> PRs map (`view.shown`) | D:743, `view.shown` | none | keep, per pane (see GAP 8) |
| 41 | `pr_at_cursor`, `known`, `strip_items`, `copy_selection` | D:510, D:649, D:2431, D:2475 | n/a | keep (read the pane by `host.floats`) |
| 42 | Help float | D:2529 `HELP`, D:2552 | n/a | keep, add the legolar keys |

## 2. Gaps: what legolar must gain first

| # | Gap | Why prs needs it | Proposed API | Size (legolar) |
| - | --- | ---------------- | ------------ | -------------- |
| 1 | Pane content from the final size | prs rows depend on the inner width (`format_row(pr, inner)`), and the virtual lines are stripped to the inner height. Both are known only after the layout. `node.lines` / `above` / `spans` are static; `rect.shown` counts buffer rows, not rows with virtual lines | node `render = function(ctx) -> { lines, spans, above, shown }` with `ctx = { id, width, height, win, view }`. Called by `sync` after the layout, memoized on `(version, width, height)`. `shown` overrides `rect.shown` so `+N more` sits on the right row. No call when the key is unchanged (X-02) | M: about 120 lines + 10 tests |
| 2 | Strip cues with highlights | `strip_lines` returns `string[]`; prs colors each cue (new, CI, review) | accept `{ text, hl }` entries next to strings; paint with extmarks | S: about 30 lines |
| 3 | Buffer hook for strips (and labels) | legolar owns the strip buffer; prs maps `<CR>`, `=`, `P`, `R`, `q`, `?` there. Panes are fine: prs passes its own `buf` | `on_buffer = function(id, buf, kind)` in the spec, called once per new buffer | S: about 20 lines |
| 4 | Enter hook | refresh-on-enter and preview follow need "the cursor entered a pane" and "from outside the host" | `on_enter = function(host, ev)` with `ev = { id, prev_win, from_outside }`; `Host.left` already exists | S: about 25 lines |
| 5 | View lifecycle hook | the 30 s timer runs only while a window shows the host | `on_show(host)` when the first view appears, `on_hide(host)` when the last goes (plus `host:is_shown()`) | S: about 20 lines |
| 6 | Header rows | `spec.top` reserves rows but nothing fills them | `host:set_header(lines, spans)` writes rows 1..top of the host buffer (modifiable toggled inside) | XS: about 20 lines |
| 7 | Title color and border groups | prs `winhighlight` also maps `FloatTitle`; prs has its own group names | add `FloatTitle` to the `winhighlight` of a pane; prs links `LegolarBorder*` to its groups (no API) | XS: 3 lines |
| 8 | Content per window | prs keeps one buffer per window (two windows, two widths). legolar shares one buffer per pane: the last `render` width wins | Decision needed. Option A (recommended): accept it, document, test "two windows draw without error". Option B: `render` per view with a buffer per view | A: 0. B: L, about 200 lines |
| 9 | Pane window by id | tests and `pr_at_cursor` read `view.wins[id]` (184 uses in `dashboard_spec`) | `host:win(id, win?)`, `host:strip_win(id)`: read only | XS: about 15 lines |
| 10 | Strip look | legolar strips have a border (wider by 2, SPEC phase 5 decision 7); prs strips have none | Decision needed. Option A: take the legolar look. Option B: option `strip_border = false` | A: 0. B: S |

Checked, no gap: `reveal` (`host:focus(id, line)` opens a line or hidden pane and scrolls), preview as pane (`shrink`, `force`, `toggle`), custom columns (a `col` per column), cursor memory, `folded` panes, `empty` label, `collapsed_note`.
To verify in step 1 (parity test, same fixture in both engines): preview `min` is outer or inner rows, the `+N more` text, `strip_width`, `min_width` meaning for `columns.min_width`.

## 3. Step plan (smallest risk first, `make test` green after each)

Order: legolar gaps 1 to 9 first (in legolar, not here), then prs steps. Estimates are lines of production code; tests apart.

| # | Step | What changes | prs lines removed / added | Tests that move or change |
| - | ---- | ------------ | ------------------------- | ------------------------- |
| 0 | legolar as a test dependency | `tests/minimal_init.lua`: `find(vim.env.LEGOLAR_DIR or ../legolar.nvim, "legolar.nvim", url)` and add to `rtp`, like honcho. A smoke test `require("legolar")` | 0 / 0 (tests: +12) | none |
| 1 | Layout math | An adapter turns the slots of `render_view` into a legolar tree and `layout.compute` result into the prs geometry. `L` `allocate`, `compute`, `stack_threshold`, `is_stacked` go. Parity test first. Windows unchanged | L: -480 / +90 | `dashboard_layout_spec`: allocate, compute, titles, stacking, accordion, preview, columns, focused (about 700 lines) move to legolar (already L-xx cases); `rows`, `stack`, `strip` stay |
| 2 | Windows and sync | `legolar.open{ name, tree, filetype, top, options }`; panes get prs buffers (`buf`); `render` (gap 1); `on_buffer` (gap 3); host keys on `host.buf`. Delete `place_*`, `remove_*`, `create_view`, `destroy_view`, `sync`, `reclaim`, `leave`, `close_host`, `destroy_model` windows part, WinNew/WinClosed/BufDelete, `window_options`, `read_only` | D: -1050 / +260 | `dashboard_spec`: "one buffer" rules 1, 2, 3, 4, 7, "closing", "layout", "stacks" (about 900 lines). A helper in `tests/helpers.lua` gives `wins[id]`, `labels`, `bufs` from `host.floats` (gap 9); 184 `.wins` uses stay |
| 3 | Nav and focus | Delete `M.move`, `window_move`, `focus_section`, `focus_of`, `nearest_open_section`, `point_previous_at_host`, the `<C-hjkl>` maps and the `WinEnter` focus part. Keep `refresh_if_stale` on `on_enter` (gap 4) and preview schedule | D: -330 / +50 | "navigation", "rule 5", "rule 6", "focus" tests: assertions stay, the setup changes; `neighbor` tests go to legolar |
| 4 | Fit rules | `section_content` calls `legolar.fit.strip` / `overflow` / `screen_rows`; remove the copies; preview and `P` through `host:toggle` | L: -70 / +0; D: -60 / +20 | `dashboard_layout_spec` `strip` tests go to legolar; "preview" tests: assertions via `host:rects()` |
| 5 | Timer, header, strips | Gaps 2, 5, 6: `on_show`/`on_hide` drive the timer, `set_header`, strip cues with highlights | D: -40 / +40 | "auto refresh", "strip_lines": small edits |
| 6 | Delete the dead code | Remove the adapter of step 1, unused locals, `_view` internals the tests no longer read. Rename `L` to `dashboard_rows.lua` (domain functions only). `init.lua`: check legolar like honcho (clear message). README, `doc/prs.txt`, help | L: -90 / +0; D: -150 / +0 | `doc_spec`: tags for the new keys |

Result (estimate): `D` 3165 to about 2000, `L` 820 to about 170. About 2000 lines removed, about 460 added.
Each step ends with `make test` and a manual look at the live dashboard (resize, `=`, `P`, `gp`, `:e`, `<C-w>v`, zen) before the next.

## 4. Risks

| # | Risk | Detail | Mitigation |
| - | ---- | ------ | ---------- |
| 1 | Behavior only prs tests cover | Refresh-on-enter from another window (spec:4040), `gp` with folds (spec:3359), repo header `topfill`, rate limit debounce, seen dots, `K` comments float | Keep these tests untouched; they run in step 2 and 3 as the safety net |
| 2 | Look changes | Strips with border (gap 10), strip width +1 vs +2, title color, `Preview` title | Decide A/B for gap 10 before step 1; screenshot compare |
| 3 | Test internals | 184 `.wins`, 32 `.labels`, 31 `_state()`, 12 `_view()` in `dashboard_spec` | Test helper (gap 9), not a prod shim |
| 4 | Performance | `render` called per pane on every layout | Memoize on `(version, width, height)` in legolar; `host:update` only for changed sections; keep the `stamp` skip; all fetches stay async (no new blocking call) |
| 5 | Two windows (gap 8) | Same buffer, two widths | Decision before step 2 |
| 6 | Buffer name | `unique_name` adds ` [2]` when `prs://dashboard` is taken by a stale buffer: the name must stay exact | Test: reopen after `:bwipeout`; use `host.name` check |
| 7 | Focus rules | `own = true` goes to a pane on enter (N-15); prs did the same. Insert restore in headless is counted, not real | Focus-restore tests (Esc and confirm) stay; add one for `on_enter` |
| 8 | snacks zen | legolar tests the zen case only with `SNACKS_DIR` | Run `make test` with `SNACKS_DIR` for steps 2 and 3 |
| 9 | legolar is unreleased | Uncommitted, not on GitHub; API may still move | Freeze the gaps API in legolar before step 2; pin a legolar tag when released |
| 10 | Not verified here | `make test` of both repos not run this turn; parity of engine results is read from the spec, not measured | Step 1 parity test |

## 5. User-facing config (`~/.config/nvim/lua/plugins/prs.lua`, read only)

| # | Item | Change |
| - | ---- | ------ |
| 1 | `pr.setup{ dashboard = { ... } }` | None. `scope`, `refresh`, `focus_refresh`, `disable`, `preview`, `columns.min_width`, `columns.folded_width`, `sections`, `column`, `group`, `query` keep their meaning. prs maps them to legolar options |
| 2 | `{ src = Gh 'maxdlr/prs.nvim', version = 'v2' }` | `version = 'v3'` when v3 is released |
| 3 | Dependency | Add `{ src = Gh 'maxdlr/legolar.nvim', version = 'main' }` (like honcho, in `plugins/honcho.lua` style: a line in `prs.lua` or a new `plugins/legolar.lua`) |
| 4 | Order | **legolar must be on GitHub first**: `vim.pack.add` fails to clone otherwise and v3 would not load. Sequence: push legolar, tag it, then tag prs v3 |
| 5 | Missing legolar | `prs.init` checks it like honcho (`pcall(require, "legolar")`, one clear message) |
| 6 | Keys | `<leader>gp`, `<leader>gd` unchanged. New optional `<Plug>(legolar-fold-column)`, `<Plug>(legolar-toggle)`: unmapped by default |

Decided: gap 8 = `buffer_per_view = true`, gap 10 = `strip_border = false`, `dashboard_rows.lua` is the name of the kept domain file.

## Progress (resume point)

Step 0: done, make test 865/0. legolar is a sibling test dependency (`LEGOLAR_DIR`), checked in `init.lua` and `health.lua`, `doc/prs.txt` updated, `tests/legolar_spec.lua` added.
Step 1: done, make test 860/0. `lua/prs/dashboard_adapter.lua` maps slots and options onto `legolar.layout`; the 5 `allocate` tests were removed (legolar L-01, L-02), two `stack_threshold` asserts too (L-06).
Step 2+3 (merged: the old view code cannot coexist with legolar nav): done, make test 860/0. `dashboard.lua` is on `legolar.open` (panes with `render`, `on_buffer`, `on_enter`, `on_show/on_hide`, `host:redraw`); timer and strips (`strip_lines`, `strip_border=false`) moved here too. `tests/helpers.lua` `dashboard_state` gives `wins/bufs/labels/rects` from `host.views`.
Step 4: done, make test 860/0. Fit rules come from `legolar.fit` (strip, overflow, screen_rows); the copies in `dashboard_layout.lua` are gone. `P` keeps `model.preview_force` (tests read it) applied through `host:update("preview", {force})`.
Step 5: done (no new code beyond step 2). Timer: `on_show`/`on_hide`. Strip cues: `strip_lines` chunks. Header NOT moved to `host:set_header`: it needs a right-aligned `virt_text`, which set_header cannot draw, so `render_header` still writes row 1 (look unchanged).
Step 6: see below.

Decisions: gap 8 = `buffer_per_view = true`, gap 10 = `strip_border = false`; `dashboard_rows.lua` is the name of the kept domain file.

legolar changes (uncommitted, generic, tested in `tests/apps_spec.lua` Ap-35..38 and `nav_spec.lua` N-19): option `label_hl`; render result `cut`; `host:redraw()`; `nav.nearest` skips strips and prefers the earlier pane when stacked; focus moves to the nearest pane before a pane window closes (`sync.keep_focus`); label extmark clamp; `host:in_host` keeps the focus in another normal window `fn` went to. legolar suite 504/0 with SNACKS_DIR.

Step 6: done, make test 796/0. `dashboard_layout.lua` renamed `dashboard_rows.lua` (domain only: stack, plan, group_by_repo; 153 lines); `neighbor` and `adapter.compute` removed; adapter 118 lines (options + tree); `doc/prs.txt` mentions the legolar moves. 64 layout tests removed with `tests/dashboard_layout_spec.lua` renamed `tests/dashboard_rows_spec.lua`: compute/titles/stacking/accordion/preview/columns/focused section map to legolar L-01..L-58 (layout_spec), neighbor to N-01..N-05, N-12, N-19 (nav_spec); `dashboard_spec` keeps the behavior tests.
Final: dashboard.lua 2398 lines (from 3165), dashboard_rows.lua 153 (from 820). legolar 504/0 with SNACKS_DIR.
Next: the Stack section in the PR buffer (see the task message).

Stack section (PR buffer): done, make test 820/0 (785 counted in the log + `threads_spec` 35, whose summary line the runner drops). New: `lua/prs/stack.lua`, `tests/stack_spec.lua` (24 tests), render `add_stack`, view folds (`stack` fold, `za`), `gb` on a line, `Open in stack...` menu item, `<Plug>(prs-stack)` and `<Plug>(prs-stack-open)`, `doc/prs.txt` section 15. `tests/helpers.lua` `setup` stubs `stack.fetch` so no test asks GitHub.

## Look fixes (after review): prs 823/0 twice, legolar 507/0 with SNACKS_DIR

Fixed with generic legolar options set by `dashboard_adapter.lua`: `pane_normal = false` (section windows keep the float background again), `label_normal = true` (labels map NormalFloat to Normal as before), `hidden_text = " +%d hidden"` (leading space back), pane prop `border_default` (the preview keeps the default float border), strip lines wider than their strip end with an ellipsis (`pane.fit_strip`). Tests: legolar Ap-39 to Ap-41; prs `look, as before the move to legolar` (3 tests: window highlights, preview highlight, header unchanged), and the `+N hidden` test checks the exact text. The runner sometimes drops the log lines of the last spec file (`threads_spec`); its tests are 35/0 alone.

## What the user can still see, compared with before the move

- All windows that show the dashboard share one preview buffer (it followed one buffer per window).
- Changing `dashboard.sections` while the dashboard is open needs a reopen: the section tree is built when it opens.
- The Stack section shows its loading line only for a PR that looks stacked.
- A narrow strip ends with `…` one cell further right than before (the ellipsis takes the last cell).
- The header is still written by prs (row 1, right-aligned totals); unchanged, and a test pins it.
- Keys: `<C-hjkl>` and the `<C-w>` commands now come from legolar (`<Plug>(legolar-*)` also work); `<C-o>` and `<C-i>` stay prs maps.
