# nvim

Neovim configuration optimized for **reading and reviewing code** with full LSP
features — the "VSCode inspection" surface (go-to-definition, references, call
hierarchy, diffs) without the IDE. Plain `nvim` uses this config.

## Requirements

- Neovim **0.13.0**, exactly. `install.sh` pins it (`NVIM_VERSION`) and installs
  the official GitHub release tarball the same way on macOS and Linux —
  `~/.local/opt/nvim-<version>`, symlinked as `~/.local/bin/nvim`. brew/apt
  are not used (brew floats to the newest release, apt lags far behind), and
  any brew/apt nvim is uninstalled so only the pinned one remains.
- `tree-sitter` CLI (pinned `TREE_SITTER_VERSION`, installed by `install.sh`
  into `~/.local/bin`), `curl`, `tar` and a C compiler — nvim-treesitter's
  main branch uses them to build parsers. `install.sh` builds the parsers
  listed in `treesitter-languages` (and restores the plugins from
  `lazy-lock.json`), so the sandbox kit image ships them prebuilt.
- `pyright` + `ruff` (Python), `vtsls` (TypeScript/JS), `gopls` (Go) on PATH —
  installed automatically by `install.sh` (brew on macOS; on Linux a private
  node for pyright and vtsls, a private Go that builds gopls, and uv tools for
  ruff).
- `git` (lazy.nvim clones plugins)
- `lazygit` (optional, for `<leader>gg`)

## Upgrading Neovim

nvim-treesitter's main branch only supports the latest stable Neovim, so bump
both together:

1. Set `NVIM_VERSION` in `install.sh`, run `bash install.sh install`.
2. `nvim --headless "+Lazy! update nvim-treesitter" +qa` (updates
   `lazy-lock.json`; the `:TSUpdate` build hook rebuilds parsers).
3. Verify: `nvim --headless "+checkhealth nvim-treesitter" +qa` shows no
   errors; commit `install.sh` + `lazy-lock.json` together.

The installer leaves the previous `~/.local/opt/nvim-*` directory in place and
prints the `rm -r` command to delete it.

Moving an existing machine off the old pinned `v0.10.0` nvim-treesitter (the
pre-rewrite `master` codebase) leaves its compiled parsers in the plugin
checkout; delete them so only the main-branch parsers in
`~/.local/share/nvim/site/parser` are on the runtimepath:

```bash
rm -r ~/.local/share/nvim/lazy/nvim-treesitter/parser ~/.local/share/nvim/lazy/nvim-treesitter/parser-info
```

## Data paths

| Path | Contents |
|---|---|
| `~/.config/nvim` | this config (symlinked from `~/Dotfiles/config/nvim`) |
| `~/.local/share/nvim` | plugins (`lazy/`), treesitter parsers + queries (`site/`) |
| `~/.local/opt/nvim-<version>` | the pinned Neovim itself (`~/.local/bin/nvim` links here) |
| `~/.local/state/nvim` | shada, undo, logs |

Full reset (config survives, it lives in Dotfiles):

```bash
rm -rf ~/.local/share/nvim ~/.local/state/nvim ~/.cache/nvim
```

## Python, TypeScript and Go environments

- **pyright** prefers the project's own interpreter: `<project root>/.venv/bin/python`
  if present (or `$VIRTUAL_ENV`), so imports resolve against the venv's
  dependencies. The project root is pyright's root for the file (nearest
  `pyproject.toml`, ...), not nvim's cwd, so files of other worktrees get
  their own venv. Without either, pyright falls back to its default python.
- **vtsls** is the TypeScript analogue and needs no configuration: tsserver
  automatically loads the workspace's own `node_modules/typescript` when
  present, falling back to the globally installed one.
- **ruff** uses the project's own binary when the venv has one
  (`<project root>/.venv/bin/ruff`, version >= 0.5.3), falling back to the
  globally installed ruff. Note the Rust ruff server has no interpreter
  setting — the venv preference is implemented by launching the venv's ruff.
  Ruff itself doesn't resolve imports (that's pyright's job), so this only
  controls which ruff version and configuration engine runs.
- **gopls** runs the `go` on nvim's PATH, falling back to the private one in
  `~/.local/opt/go`. It downloads modules the project needs that are not in the
  module cache yet.

## Plugins

| Plugin | Role |
|---|---|
| lazy.nvim | plugin manager; plugins declared in `init.lua`, pinned by `lazy-lock.json` |
| nvim-treesitter (`main` branch, commit pinned in `lazy-lock.json`) | installs parsers/queries; highlighting itself is Neovim's (`vim.treesitter.start` on `FileType`). Supports only the latest stable nvim — bump with `NVIM_VERSION` |
| nvim-lspconfig | server configs; enables `pyright`, `ruff`, `vtsls`, `gopls` |
| blink.cmp | completion (pure-Lua fuzzy, no native build) |
| telescope.nvim | pickers: files, grep, symbols, references, calls, help, keymaps, commands |
| gitsigns.nvim | gutter marks + hunk staging |
| diffview.nvim | commit/history/change-set diff review (`:DiffviewOpen`, `:DiffviewFileHistory`) |
| neo-tree.nvim (`v3.x`) | file-explorer sidebar with git status + diagnostics; follows the current file, watches the filesystem, and replaces netrw for directories (`nvim .`). Deps: nui.nvim, nvim-web-devicons (icons need a Nerd Font — Ghostty's default font includes the glyphs) |
| nvim-window-picker (`2.*`) | in neo-tree, `w` opens the file in a window you pick: each candidate window shows a big floating letter (`F`, `J`, `D`, ...); press it, or `Esc` to cancel. With only one candidate it is used without asking |
| treesitter-context | sticky function/class header |
| which-key.nvim | press `<leader>` (or `g`, `[`, `]`, `<C-w>`) and wait — popup of available bindings |

## Keybindings

`<leader>` is space; press it and pause for the which-key menu.

| Keys | Action |
|---|---|
| `<leader>ff` / `fg` | find files / live grep |
| `<leader>fs` / `fS` | document / workspace symbols |
| `<leader>fr` | references (under cursor) |
| `<leader>fc` / `fC` | incoming / outgoing calls (call hierarchy) |
| `<leader>fd` | diagnostics |
| `<leader>fh` / `fk` / `ft` | search help / keymaps / all commands ("tools") |
| `<leader>fe` | toggle file-explorer sidebar (neo-tree), revealing the current file; `?` inside it lists its keys |
| `<leader>fR` | list the review-comment keymaps (see [below](#review-comments-for-coding-agents)) |
| `<leader>gg` | floating lazygit |
| `<leader>hp` / `hb` | preview hunk / blame line |
| `<leader>hs` / `hr` / `hd` / `hD` | stage / reset hunk, diff file vs index / vs `HEAD~` |
| `]h` / `[h` | next / previous hunk |
| `gd` / `gD` / `K` | definition / declaration / hover (buffer-local, on LSP attach) |
| `gci` / `gco` | incoming / outgoing calls (buffer-local, on LSP attach) |
| `grr` `gri` `grt` `grn` `gra` `grx` `gO` `Ctrl-S` | nvim built-in LSP defaults (references, implementation, type definition, rename, code action, run codelens, document symbols, signature help) |

## Review comments for coding agents

`lua/agent_review.lua` (not a plugin; loaded from `init.lua`) records
line-anchored review comments while you read a diff in diffview (either side,
any revision: `:DiffviewOpen main..HEAD`, `:DiffviewFileHistory`, working
tree) or a plain file buffer. Each comment stores the full commit SHA being
viewed, side, path, line range, the code itself, the enclosing
function/class (treesitter) and the commits that introduced those lines (git
blame), so a whole PR stack can be reviewed in one diff. Then tell the agent
"I've reviewed, address the comments" — the `address-review` skill
(`~/Dotfiles/agents/skills`) reads them. For each approved comment it adds a fix
commit to the PR branch it belongs to (unless the comment says otherwise),
restacks the branches above it, and replies in the comment's thread.

Every open comment is either **approved** or **live**. The bar above its thread says
which, and `L` switches: at once in the list and the thread, and in the split where
you write (in normal mode) when you send the text.

- Approved: `address-review` makes the change without asking first. Ordinary
  comments start like this. Your replies are saved as notes for it, so to approve
  something with details, press `L` and then reply. If something is unclear, it
  asks in the thread and switches the comment to live.
- Live: you are discussing it, and nothing is changed for it yet. Tags start like
  this. An agent answers within seconds (see below). Each answer ends with a
  proposal, which is what you approve.

A tag you can write in a comment or reply:

| Tag | Meaning |
|---|---|
| `@workflow-feedback` | the text after it is feedback on the review workflow itself; the agent does not act on it. Collect it with `review.py log --feedback` |

| Keys / command | Action |
|---|---|
| `<leader>rc` (normal / visual) · `:ReviewComment` | comment on line / selection, written in the panel at the bottom: `<C-s>`, `:w` or `ZZ` saves, `q` leaves it |
| `<leader>rt` (normal / visual) · `:ReviewTag [name]` | tag the line / selection from a menu, one key: `c` too complex, `i` too indirect, `x` needs explanation, `w` why this way?, `p` wrong place. Saved at once, then answered in the panel (see below) |
| `<leader>ra` · `:ReviewAbout [branch\|stack\|id]` | comment on something else than the code at the cursor, from a menu: this PR, the whole stack, another PR, or a reply in any open thread |
| `<leader>rq` (normal / visual) · `:ReviewAsk [question]` | ask the agent something on the side, such as where a thing is defined (see [below](#questions-on-the-side)) |
| `<leader>rb` · `:ReviewBack` | go back to where you were before jumping to a place in an answer |
| `<leader>rs` · `:ReviewShow` | show the thread (incl. agent replies) |
| `<leader>rr` · `:ReviewReply` | reply (reopens the comment), in a split under its thread in the panel |
| `<leader>re` / `rx` / `rd` | edit / toggle resolved / delete, also for the comment shown when the cursor is in the panel |
| `<leader>rl` / `rL` · `:ReviewList[!]` | comments panel: open / all comments, and the thread of the selected one |
| `:ReviewGo <id>` | jump to a comment's code in its diff, and show its thread; the agent prints this command with each comment. Type `:`, then paste |
| `<leader>ro` · `:ReviewRead` | reading lists: what to read, in the agent's order (see [below](#reading-lists)) |
| `]s` / `[s` | jump to the next / previous stop of the reading list |
| `<leader>fR` | discover: telescope list of all review keymaps (`<CR>` runs one); also `<leader>r` + pause for the which-key menu, `<leader>ft` → "Review" for the commands |

A comment on a PR or the stack is listed before those on code, and otherwise works
like any other. It is on the branches as they are called now, not on a commit. The
menu offers the PRs that have an open diff tab, else the branches below `HEAD`.
Feedback that you type in a message to the agent when you ask it to address your
review is recorded in the same way.

Commented lines get a `◆` sign (`◇` once resolved) and the first line of the
comment as virtual text; `[agent replied]` marks open comments the agent
answered with a question. Comments live in `<git-common-dir>/agent-review/`
— never committed, shared by all worktrees — and are read and written only by
the skill's `review.py`, so this needs `python3`. Several machines can use one
clone at once, such as two sandboxes and their host: each adds to its own file. Signs appear when the reviewed
revision is shown again.

A tag is an ordinary comment that says no more than its label, for when stopping
to write would break your reading. The panel opens, your cursor stays in the
code, and within some seconds an agent says in the thread what it thinks you
mean and what it would change (`lua/agent_review_talk.lua`). Go on reading, tag
more, or reply with `r` in the panel. Once you agree with its proposal, press `L`
to approve it. You can also leave a tag undiscussed: `address-review` brings it up.

The same agent answers in every live thread:

- The agent is Claude Code, run by nvim in the background. It is a fork of the
  session that wrote the code, so it knows the reasons behind it. nvim finds
  that session by searching `~/.claude/projects` for the commits. If none is
  found, or it is large and its prompt cache has expired (idle for 55 minutes
  and over 100k tokens), a new session reads the code instead.
- It can read but not edit: the file tools are denied, and of git it only gets
  commands that read. Commands that your own Claude Code settings allow without
  asking are allowed here too. Your own session is not touched, and the fork is
  not saved.
- If you edit a live comment, the agent answers the new text. If you switch one to
  live, it answers unless it had the last word. An answer that arrives after you
  approved is dropped.
- Each tag, and each reply in a live thread, is a model call. `require("agent_review").setup({ live =
  false })` turns this off; without `claude` on the PATH it is off too. Live
  comments then wait for `address-review` to answer them.

Every change to a comment, yours or the agent's, is also appended to a log in
`~/.local/state/agent-review/` (`$XDG_STATE_HOME` is respected), with the code and
the whole thread. It survives `review.py prune`, deleting the comment and
deleting the clone. In a sandbox, mount that directory from the host, or the log
goes away with the sandbox; several sandboxes can share it, because each writes
its own file. Where only paths under `/mnt` can be mounted (mono-jig), mount it at
`/mnt/agent-review`: the log is used there if that directory exists. In
`~/.mono-jig/jig.yaml`, after `mkdir -p ~/.local/state/agent-review` on the host:

```yaml
volumes:
  - ~/.local/state/agent-review:/mnt/agent-review:rw
```

Search the log from anywhere:

```bash
review=~/Dotfiles/agents/skills/address-review/scripts/review.py
python3 $review log "retry"                      # comments, threads, code and paths
python3 $review log --tag complex --since 2026-01-01
python3 $review log --feedback                   # everything after @workflow-feedback
python3 $review log --import                     # add a repository's older comments
```

The panel (`lua/agent_review_panel.lua`) lists the comments of every
repository with an open diffview tab in groups: waiting for you (the agent replied
last), being answered, for the next agent session to answer, found by an agent,
approved, your questions, and closed. Each
is in the order of the tabs and files. In it, `<CR>` jumps, `r` replies, `L`
switches between approved and live, `x` toggles resolved, `a` shows
closed comments, `A` hides what an agent found, `+` / `-` enlarge or shrink the panel and `q` closes it. It moves along when
you go to another diff tab, by a jump or with `gt`, and the agent's replies
appear within a second or two.

Comments, edits and replies are written in a normal split under the thread, so it
never covers code: leave it halfway with `<C-w>` commands, look around, and come
back. A live thread always has this box: press `r`, or go there and type, and after
sending you get an empty one. `<C-s>` or `:w` sends (Cmd-S and Alt-S do too, if the
terminal passes them on). `q` goes back to where you were and keeps the text, as does
closing the panel; the key that began it brings the text back (`<leader>rc` on any of
the same lines, for a new comment), and `:bw!` discards it. Unsent text stops `:qa`
like any unsaved buffer.

A jump prefers a tab that shows the reviewed revision, then another revision of
the same file, then the file itself. It finds the code by its text, because
line numbers change when the agent edits and restacks, and warns when that
exact code is gone or is in several places. After a restack, re-run
`:DiffviewStack` before going through the threads.

Workflows worth knowing: run the agent (omp/kiro) in a tmux/zellij pane beside
nvim, then review its changes with `:DiffviewOpen` (or `<leader>gg` in
lazygit). `:Inspect` with the cursor on a token shows exactly what is coloring
it and why. `:h index` lists every built-in key; plugins document themselves
under `:h <plugin>`.

### Questions on the side

`<leader>rq` asks the agent something that is not a comment on the change, usually
where a mechanism is defined or how it works. The line or selection goes along, so
"where is this defined?" is enough; in the panel or another window without code, the
question goes alone. The answer comes in a thread, with the places it is about:

```
Every allowed name resolves to one address, where a helper in the guest listens.
1. guest/helper.py:48  guest side
2. jig/brokerhost.go:53  host side
```

- In the panel, `1` to `9` go to a place of the newest answer, and `<CR>` to the one
  on the cursor's line. It opens in the diff that shows that code, if there is one,
  else as a file in a tab that all such places share.
- `<leader>rb` goes back to the code you were reading, also after several places. Use
  it rather than `<C-o>`, which in a diff can put another file in one half.
- nvim finds a place by the text of its first line, not by the agent's line number. If
  the file doesn't have that line, the list says so.
- `r` asks on, `x` closes the question, and `c` starts a review comment on the code
  where you asked it.
- Questions have a group of their own in the panel and a `?` sign. `address-review`
  never sees them. They are in the log.
- They need the live agent (above). For the definition of a name, `gd` is faster.

### Someone else's PR

Ask the agent to fetch a PR or MR by number or URL (the `review-pr` skill, or
`python3 ~/Dotfiles/agents/skills/review-pr/scripts/pr.py fetch 123`). It gets the PR
and the open ones below it in its stack as local branches `review/<number>-<branch>`,
and prints the `:DiffviewStack` command that opens them. Comments, tags, live threads,
questions and reading lists work as on your own changes, except:

- Approving a comment (`L`) means that it may be posted on the PR. Nobody changes the
  code: `address-review` leaves these comments out.
- Ask the agent to post the approved comments. It posts them as an **unsubmitted
  review** from the GitHub or GitLab account that is logged in there: only you see it,
  and you submit it on the site. Text that an agent wrote begins with `[Agent]`. Posted
  comments move to a group of their own in the panel. If you change and approve one
  again before you submit, ask again, and it is updated.
- The live agent ends its answers with the text to post, after "To post:", not with a
  proposal for a change. If there is none in the thread, your comment itself is the
  text.
- The agent can review the PR too, when you ask it. What it finds is listed under
  "Found by an agent", with `[agent found]` in the code. `L` approves a finding, `x`
  closes it and `r` discusses it. `A` in the panel hides all those you have not
  reacted to, here and in the code, so that you can read for yourself first.

Fetch again to get newer commits, then re-run `:DiffviewStack`. `pr.py remove 123`
deletes the branch. Avoid `--create-envs` here: it runs the PR's install scripts.

### Reading lists

Ask the agent to "write a reading list" for a branch or stack (the `reading-list`
skill), then open the diffs with `:DiffviewStack` and press `<leader>ro`. The left
side of the panel then shows, for each PR, the places to look at in the order the
agent suggests, and the right side its summary of the PR or its note on the
selected stop:

```
feat-orders  1 of 3 read
✓  1 TYPES order.py:12  Order has a status and a cancelled flag, which can disagree
   2 DATA  order_repo.py:8  save() overwrites the row without checking its version  ← 1
   3 SKIM  old_orders.py:1  deleted; nothing imports it any more
  Left out by the agent
     config.py:40  line 40
```

`]s` / `[s` work from the code and go on to the next PR after the last stop. `<CR>`
in the panel jumps to any stop, or on a PR's name to where you were in it.
`← 1` means that it relates to stop 1. If you tag or reply while reading, the
thread takes the right side and the list stays; `<leader>rl` switches back to the
comments.

- **"Left out by the agent" is computed from the diff**, not written by the agent:
  one row for each file with changed lines that no stop covers.
- A list is for one commit. After the branch changes, its stops are found by their
  code, like comments, but newer changes are not in it; the panel says so. A new
  list replaces it, and shows up by itself.
- Lists are only shown for diffs between commits, such as `:DiffviewStack` or
  `:DiffviewOpen main...feature`, not for uncommitted changes.
- Every jump to a stop goes into the log. `reading_list.py log` (in
  `~/Dotfiles/agents/skills/reading-list/scripts`) shows how much of each list
  you read, in which order, and what you skipped. For a note about a list, write
  a comment with `@workflow-feedback`.
- With `spell` on and no list for the open diffs, `]s` / `[s` keep their usual
  meaning.

## Reviewing a PR stack

`:DiffviewStack [--create-envs] [base] [top]` (`lua/diffview_stack.lua`)
opens one diffview tab per branch of a stack, each diffing the branch against
the branch below it (`parent...branch`, against their merge-base). Each tab
shows the same collapsed diff as that branch's GitHub PR. `gt` / `gT` move
between PRs; `<Tab>` / `<S-Tab>` move between files inside one. `base`
defaults to `main` (or `master`), `top` to `HEAD`. The stack is every local
branch whose tip is on `base..top`, bottom first. If several branches point
at one commit, the checked-out one wins, else the first alphabetically (a
warning lists them). Commits above the last branch get a final tab of their
own.

LSP (`gd`, `K`, `grr`, ...) only works in working-tree buffers: Neovim's LSP
never attaches to diffview's revision buffers (`buftype=nowrite`). So every
PR gets a working tree and its tab is opened with `--imply-local`, making the
right side real files with full LSP:

- the PR checked out in your current worktree uses that worktree;
- every other PR gets a **review worktree** at a detached HEAD in
  `~/.cache/nvim/diffview-stack/<repo>-<hash>/<branch>`. Detached, so the
  branches can still be checked out anywhere and `git rebase --update-refs`
  (the `address-review` restack) still moves them. Each worktree runs its own
  language servers, but only the 2 review worktrees you visited last have
  them running (a TypeScript server for a large project takes about 1 GB).
  Opening the stack starts only the tab it lands on; entering another PR's
  tab starts its servers (a few seconds to load the project) and stops those
  of the least recently visited. Your current worktree is never limited.
  Change the number with `require("diffview_stack").setup({ lsp_worktrees = n })`.

Re-run `:DiffviewStack` after the stack changes (e.g. the agent added fix
commits): each review worktree moves to its branch's new tip. A review
worktree with uncommitted changes to tracked files is left where it is, with
a warning, and its tab opens without LSP.

Dependencies: by default each project's venv (`$UV_PROJECT_ENVIRONMENT`, else
`.venv`) and `node_modules` in your current worktree is linked into the same
directory of each review worktree. A project is any directory with a tracked
`pyproject.toml` (venv) or `package.json` (`node_modules`), so monorepos with
`apps/x/.venv` or per-package pnpm `node_modules` work too. A venv is one
symlink. A `node_modules` is a directory of per-package symlinks, so pnpm's
links to the workspace's own packages (`../../packages/x`) point at the review
worktree's copy, not yours. That is instant, but a PR that adds, removes or
upgrades dependencies resolves against your current worktree's versions, so
intermediate PRs can show wrong errors or unresolved imports. With
`--create-envs` each review worktree instead installs its own from that PR's
lockfiles (`uv sync --frozen`; `npm ci`, `pnpm`/`yarn install
--frozen-lockfile`), replacing the links: every project with a lockfile is
installed, projects below it without one (workspace members) are left to that
install, and the rest are linked. Installs block nvim while they run and are
repeated only when the lockfile changed. Without the installer, it falls back
to the links. An absolute `UV_PROJECT_ENVIRONMENT` is one shared venv, so it
is never linked or created.

`:DiffviewStackClean` closes the review worktrees' tabs and buffers, stops
their language servers and removes all of the repository's review
worktrees. It asks first if one has uncommitted changes; `!` skips the
question.

Review comments made in a review worktree record that worktree (`repo`) and
its HEAD commit (`head_sha`); the `address-review` skill reads the code there
but makes its fix commits in the agent's own worktree. For a single diff
without worktrees, `:DiffviewOpen main...HEAD --imply-local` gives LSP on the
checked-out side.

## Deliberate decisions

- `colorscheme vim` — colorful but keeps the terminal's background.
- `diffview.nvim` is eager-loaded so its `:help` tags resolve (telescope lists
  docs from lazy-loaded plugins, but `:help` can't open them until load).
- Absolute line numbers (no `relativenumber`).
- File explorer is a neo-tree **sidebar**, not a float (preference). netrw
  stays installed but is hijacked for directory buffers; `:Ex` still works as
  a fallback during the neo-tree trial.
- LSP `gd/gD/K` are mapped on `LspAttach`, so buffers without a language
  server keep vim's built-in `gd`/`K` behavior.

The `init.lua` comments explain each section; `lazy-lock.json` pins exact
plugin versions for reproducibility.
