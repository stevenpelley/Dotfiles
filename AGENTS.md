# AGENTS.md

Context for coding agents working in this repository.

## What this repo is

Symlink-based dotfiles (`install.sh`). The symlinks point from `$HOME` into
this repo, so **edits here are live** in the user's shells/editors/zellij as
soon as files exist (new files additionally need `bash install.sh link`).
Environments: macOS host, and Docker sandboxes such as `spelley-mono` (arm64 Linux, PID 1
is `tini`, sudo available, no systemd/logind — background processes survive
ssh disconnects but not VM restarts).

## Layout

- `bashrc`, `bash_profile`, `vimrc`, `sbxenv.yaml` — linked into `$HOME`
- `config/bash/env` — PATH and other exports, sourced by `bash_profile` (every
  login shell, interactive or not: `su -l`, `bash -l -c`) and by
  `config/bash/bashrc`; idempotent. `bashrc` keeps its interactive guard, so
  anything a script or kit hook needs belongs in `env`, not `bashrc`
- `install.sh` — `link` (symlinks; also sets git `worktree.useRelativePaths`), `install` (missing tooling only: gh and gh extensions (`GH_EXTENSIONS`), nvim, tree-sitter, LSPs, Python tools, zellij, lefthook, oh-my-bash, nvim plugins + parsers), `upgrade` (unpinned tools to latest), `all`
- `sbx/dotfiles/dotfiles.yaml` + `dotfiles.dockerfile` — Docker Sandboxes
  **v3** mixin kit, **workload-neutral** (used with sbx/kiro and sbx/claude).
  The image build clones this repo into `/home/agent/Dotfiles` and runs
  `install.sh all` as `agent` on plain `ubuntu:24.04` (glibc 2.39, the
  tree-sitter CLI's minimum); the overlay is `/home/agent` only. Every tool is
  a release binary under `~/.local`, Python tools are uv tools on a private uv
  and uv-managed Python, the LSPs run on a private node (`~/.local/opt`, with
  `libatomic.so.1` and an rpath patched in for arm64), gopls is built with a
  private Go (`~/.local/opt/go`, which it needs at runtime), and the nvim plugins
  and treesitter parsers are prebuilt (workloads have no C compiler). The
  build checks that `install.sh install` is a no-op offline and that the
  tools run without the build-only packages. The install hook sets the login
  shell and runs `install.sh all` (log: `~/.cache/dotfiles-install.log`); a
  startup hook pulls the clone and re-runs `install.sh link` every boot (log:
  `~/.cache/dotfiles-link.log`). After changing a pin in `install.sh`, bump
  the kit `version` so sbx rebuilds. Never make the overlay depend on the
  workload's packages (python3, node, apt state, /usr/local).
  `sbxenv.yaml` is the user-home env file for Docker Sandboxes, linked as
  `~/.sbxenv.yaml` (the sandbox only reads the dot-prefixed name — it is not
  picked up as `~/sbxenv.yaml`); it references the kit as
  `git+https://github.com/stevenpelley/Dotfiles#ref=main&dir=sbx/dotfiles`.
- The kit follows the [v3 spec](https://github.com/docker/sandbox-kit-spec).
  Validate with `docker buildx build sbx/dotfiles -f
  sbx/dotfiles/dotfiles.yaml --output type=cacheonly` (`sbx kit validate`
  does not accept v3 source kits; use `sbx kit inspect ./sbx/dotfiles`
  host-side). Both build from GitHub at `ref`, so test unpushed changes by
  building `dotfiles.dockerfile` with the `ADD` of the repo replaced by
  `COPY --from=dotfiles` and `--build-context dotfiles=.`.
- `config/nvim` — Neovim config for LSP-based code reading; plain `nvim`
  uses it (this used to be the `config/nvim-trial` experiment). See its
  README and the comments in `init.lua`
- `config/nvim/lua/agent_review.lua` — review comments recorded in
  diffview. Only `agents/skills/address-review/scripts/review.py` reads and
  writes them, in `<git-common-dir>/agent-review/changes/`, one append-only
  file per machine. Keep it so: tests with two machines on a shared folder
  lost updates or failed with SQLite, with lock files and with files replaced
  by a rename. It also appends every change to a permanent log, described
  there. The log holds code and comments from private repositories: never
  commit any of it. `agent_review_talk.lua` runs `claude` for the live conversation
  about tags. `agent_review_places.lua` has the places in answers to tangents
  (questions on the side, `kind = "tangent"`): `review.py` must keep hiding
  those from `address-review`. `agent_review_read.lua` shows the reading lists that
  `agents/skills/reading-list/scripts/reading_list.py` writes: change both
  together. That script imports `review.py` from the `address-review` skill next
  to it, and so does `agents/skills/review-pr/scripts/pr.py`, which fetches other
  people's PRs. `post.py` next to it posts comments there: it must never submit a
  review, or delete anything of the user's. Comments on those have `pr`: `review.py list` must keep leaving them
  out by default, or `address-review` would change code that is not the user's
- `config/nvim/lua/diffview_stack.lua` — `:DiffviewStack`, one diffview tab
  per branch of a PR stack, each in its own detached review worktree under
  `~/.cache/nvim/diffview-stack/` (see `config/nvim/README.md`). Comments
  made there carry that worktree as `repo`; the `address-review` skill
  must keep making its changes in the agent's own worktree
- `agents/skills/<name>/` — Agent Skills, symlinked per skill by
  `install.sh link`/`skills` into each detected harness (`agent_targets`)
- `agents/instructions.md` — user-level agent instructions, linked by
  `install.sh link`/`instructions` into the same harnesses
  (`link_agent_instructions`): a file in Kiro's global steering dir and
  Claude's `~/.claude/rules/` and omp's `~/.omp/agent/rules/` (always
  applied via the file's frontmatter), otherwise the harness's single user
  `AGENTS.md`. Never link omp's `~/.omp/agent/AGENTS.md`: in a Docker sandbox
  the runtime writes the kit guidance there
- `agents/skills/sbx-mcp-client/scripts/mcpcli` — MCP client for the sbx MCP
  gateway (python SDK `mcp==2.3.0` pinned in the script's PEP 723 metadata, run with
  `uv run --script`); `aws-mcp` skill holds the AWS MCP / Logs Insights cost
  rules that its `logs` subcommand enforces — keep them in sync. Keep
  account IDs and org-specific profile names out (this repo is public)
- `agents/skills/github-pr-stack/scripts/stack-ci` — `[skip ci]` marker tool
  for GitHub PR stacks; a copy of `ces_common/agent_docs/skills/pr-stack/scripts/stack-ci`
  in WashPost/content-enhancement-service. Keep the two in sync, and keep
  org-specific details out of the skill (this repo is public)
- `bin/<name>` — scripts, copied by `install.sh link`/`scripts` to
  `~/.local/share/dotfiles/bin/` and linked from `~/.local/bin/`
  (`install_scripts`). Copied, not linked into the repo, because programs
  run some of them with the user's credentials; re-run after editing.
  `bin/aws-mcp-proxy` — `mcp-proxy-for-aws-cli` (uv inline-script deps,
  pinned) that still starts when the AWS profile's SSO login has expired:
  with `--skip-auth`, requests go unsigned until `aws sso login`. It patches
  an internal of the proxy, so re-test before bumping the pin (verify with a
  fake SSO profile and an expired token cache: initialize, tools/list)
- `agents/claude/statusline.sh` — Claude Code status line (oh-my-bash
  `vscode` prompt + model, context, rate limits), linked by `install.sh link`
  as `~/.claude/statusline-command.sh` (`link_claude_statusline`); needs `jq`
- `config/zellij` — Zellij config
- `config/ghostty` — Ghostty terminal config
- `config/herdr-app` — the Herdr app's home (`~/.config/herdr-app`). Herdr
  writes most of this folder itself (shipped mods/layouts, `AGENTS.md`,
  `.d.ts`, view/shared state, its socket), so its `.gitignore` is an
  allowlist: `keys.json`, `settings.json`, `programs.json`, own themes,
  `layouts/my-*.json`, `mods/my-*/`. Shipped layouts and mods are read-only
  (replaced on every start); changes go in `my-*` clones (`layout.clone`,
  `mod.clone`). Read the folder's `AGENTS.md` (written by Herdr) before
  editing; run `herdr-app check <mod folder>` after each mod change.
  `install.sh link` carries over the app's untracked state when it replaces
  an existing folder; quit Herdr first

## Commands and verification

- `bash install.sh link` — re-run after adding files; moves pre-existing files
  to `~/Dotfiles_old` / `~/Config_old`
- `bash install.sh install` — tooling; installs only what is missing or off
  its pin, so with everything present it makes no network calls (the kit
  image build asserts this). Keep every new step's "already installed" check
  offline and cheap; network upgrades belong in `upgrade_tools`
- Verify before committing:
  - shells: `bash -n install.sh` (syntax) and `bash -i -c 'echo ok'` (sources cleanly)
  - nvim: `nvim --headless +qa` (config loads)
  - agent_review: script a temp repo + `DiffviewOpen` headless; wait for
    `view.cur_layout:is_files_loaded()` and invoke the input split's `<C-S>`
    buffer-map callback to submit (diffview loads asynchronously). For jumps,
    also restack and re-run `DiffviewStack`, then `:ReviewGo <id>`. Also
    run several `review.py reply` at once. diffview sets a file's `symbol` only
    when it is first opened: test jumps to files not opened yet. Point
    `XDG_STATE_HOME` at a temp dir, or the test comments end up in the real
    log. Put a fake `claude` first on `PATH`, or tags call the model; for a real
    run, check the first message's `cache_read_input_tokens`: removing or adding
    a tool, or another model name, makes the fork miss the author's cache
  - skill/instruction links: run `link_agent_skills` and
    `link_agent_instructions` with `HOME` pointed at a temp dir
  - mcpcli: `uv run --no-project python -m py_compile` on `mcpcli.py`, and
    `mcpcli --help` (no gateway needed)
  - zellij: `zellij setup --check`

## Gotchas (all learned the hard way — see git log)

- `install.sh link` **moves** pre-existing files into the backup dirs; it is
  also killed by SIGPIPE if piped into `head` — capture output to a file.
- The oh-my-bash installer **replaces the `~/.bashrc` symlink** with a real
  file. Always re-run `link` after running `install` (this is why `all` exists).
- The agent's shell often runs **inside the user's zellij session**
  (`ZELLIJ_SESSION_NAME` etc. are set). Unset those vars when launching zellij
  in tests, otherwise CLI invocations route into the user's live session
  (e.g. `zellij --layout X` becomes "add tab to current session").
- Neovim is pinned to one exact release (`NVIM_VERSION` in `install.sh`,
  currently v0.13.0) and installed **identically on macOS and Linux** from the
  official GitHub release tarball into `~/.local/opt/nvim-<version>`, with
  `~/.local/bin/nvim` symlinked to it. brew/apt are deliberately not used:
  brew floats to the newest release (this caused a macOS-only
  `vim.lsp.with() is deprecated` warning while Linux was pinned to 0.11.6) and
  apt ships ancient versions. `remove_other_nvims` uninstalls brew/apt nvim
  automatically and prints manual instructions for anything else (snap,
  AppImage, ...); old `~/.local/opt/nvim*` dirs are reported, not deleted.
- The treesitter languages are listed in `config/nvim/treesitter-languages`,
  read by both `init.lua` and `install.sh` (`install_nvim_plugins`, which
  sets `DOTFILES_TS_INSTALL` for its headless runs).
- `config/nvim` tracks nvim-treesitter's `main` branch (the rewrite), pinned
  by commit in `lazy-lock.json`. It supports only the latest stable nvim, so
  bump `NVIM_VERSION` and that commit **together** (`Lazy! update
  nvim-treesitter`, then `checkhealth nvim-treesitter`). It needs the
  tree-sitter CLI (`TREE_SITTER_VERSION` in `install.sh`, official release
  binary — nvim-treesitter does not support the npm package), curl, tar and a
  C compiler, and downloads parser sources from `codeload.github.com`.
  Machines coming from the old `v0.10.0` pin keep stale parsers in the plugin
  checkout (`lazy/nvim-treesitter/parser{,-info}`) — delete them.
- `config/zellij/config.kdl` references zellij's built-in `unlock-first`
  keybind preset (`keybinds preset="unlock-first" { ... }`, zellij ≥ 0.46;
  print it with `zellij setup --dump-keybinds unlock-first`) and binds only
  the additions on top. The config follows `ZELLIJ_VERSION`: an older zellij
  cannot parse it, so bump the pin and check the config together (there is
  no dump of the effective keybinds; verify by driving keys in a test
  session). `show_setup_screen false` keeps 0.46's setup screen from offering
  to replace `~/.local/bin/zellij` or rewrite this file. Intentional
  customizations: in `normal` mode,
  `Alt+g` → `Write 7` (passes Ctrl+G to the focused pane so coding agents can
  open their prompt editor), deliberately **not** bound in `locked` mode; and
  nested-session navigation — `Alt+u`/`Alt+m` (`FocusHostSession`/
  `FocusGuestSession`) in `normal`+`locked`, plus `nested_session_handling
  "descend"`. Keep Alt chords on the right hand (the user holds Alt with the
  left); `Alt+n` is taken by `NewPane`.
- nvim (since 0.11) sends LSP `settings` via `workspace/didChangeConfiguration` after
  initialize — mutating initialize params in `before_init` is a no-op. To
  affect server settings (e.g. pyright's `pythonPath`), mutate
  `client.config.settings` in `on_init`.
- nvim 0.12's default LSP maps are `grn/gra/grr/gri/grt/grx/gO/Ctrl-S` only;
  `gd`/`gD`/`K`/`gci`/`gco` are mapped buffer-locally on `LspAttach` in
  `config/nvim`. which-key only lists mappings — built-in vim commands never
  appear in its menus.
- `~/.claude/settings.json` is **not** symlinked: Claude Code rewrites it
  (`/config`, theme, permission approvals), so a linked copy would churn and
  leak per-machine settings. `link_claude_statusline` merges only the
  `statusLine` key with `jq`, preserving everything else.
- Every `apt-get` invocation must include `-o DPkg::Lock::Timeout=10` so apt
  waits for the package lock instead of failing.
- Any new download host used by `install.sh` must be added to **both** the
  `install.allow` and `runtime.allow` lists of the `network-policy@1`
  capability in `sbx/dotfiles/dotfiles.yaml` (currently github.com,
  api.github.com, objects.githubusercontent.com, release-assets.githubusercontent.com,
  codeload.github.com, raw.githubusercontent.com, pypi.org, files.pythonhosted.org,
  nodejs.org, registry.npmjs.org, dl.google.com, proxy.golang.org,
  sum.golang.org) or provisioning
  fails on fresh sandboxes. Kit install hooks run as **root** — anything
  that must land in `/home/agent` goes through `su -l agent -c '...'`.

## Conventions

- Commits: short imperative subjects, prefixed by the config when relevant
  (e.g. `nvim: ...`, `zellij: ...`).
- Commit to `main`; push only when the user asks.
- The user reviews diffs and tests interactively — keep changes minimal and
  verifiable, and prefer headless verification over launching UIs.
