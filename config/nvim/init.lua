-- Neovim configuration optimized for *reading* code with LSP features.
-- Targets exactly the Neovim pinned in install.sh (NVIM_VERSION, 0.13.0):
-- native vim.lsp.config/enable, and nvim-treesitter's main branch, which
-- supports only the latest stable release.

vim.g.mapleader = " "
vim.g.maplocalleader = " "

-- Options -------------------------------------------------------------------
vim.opt.number = true
vim.opt.termguicolors = true
vim.opt.signcolumn = "yes" -- stable gutter; no layout shift from diagnostics
vim.opt.updatetime = 250
vim.opt.scrolloff = 5
vim.opt.undofile = true
vim.opt.breakindent = true
vim.opt.ignorecase = true
vim.opt.smartcase = true
vim.opt.clipboard = "unnamedplus" -- yank/delete sync with the system clipboard
-- colorful variant of the default scheme; keeps the terminal background
vim.cmd.colorscheme("vim")

-- Bootstrap lazy.nvim --------------------------------------------------------
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  vim.system({
    "git", "clone", "--filter=blob:none",
    "https://github.com/folke/lazy.nvim.git",
    "--branch=stable", lazypath,
  }):wait()
end
vim.opt.rtp:prepend(lazypath)

-- Plugins --------------------------------------------------------------------
require("lazy").setup({
  -- Syntax highlighting / structural navigation
  {
    "nvim-treesitter/nvim-treesitter",
    -- main = the rewrite; it only supports the latest stable Neovim, so the
    -- exact commit (lazy-lock.json) is bumped together with NVIM_VERSION in
    -- install.sh. Building parsers needs the tree-sitter CLI, curl, tar and a
    -- C compiler (install.sh provides the CLI).
    branch = "main",
    lazy = false, -- lazy-loading is unsupported
    build = ":TSUpdate",
    config = function()
      -- one language per line; install.sh prebuilds the same list
      local ts_langs = vim.tbl_filter(function(l)
        return l ~= "" and not l:match("^#")
      end, vim.tbl_map(vim.trim, vim.fn.readfile(vim.fn.stdpath("config") .. "/treesitter-languages")))
      -- async, and a no-op for parsers that are already installed.
      -- DOTFILES_TS_INSTALL is set by install.sh's headless runs: "skip" while
      -- it restores plugins, "wait" to install and update parsers synchronously.
      local ts_mode = vim.env.DOTFILES_TS_INSTALL
      if ts_mode ~= "skip" then
        local task = require("nvim-treesitter").install(ts_langs)
        if ts_mode == "wait" then
          task:wait(900000)
          require("nvim-treesitter").update(ts_langs):wait(900000)
        end
      end
      -- highlighting is Neovim's own; the plugin only supplies parsers/queries.
      -- pcall: filetypes without an installed parser just keep regex syntax.
      vim.api.nvim_create_autocmd("FileType", {
        group = vim.api.nvim_create_augroup("treesitter-highlighting", { clear = true }),
        callback = function(args)
          pcall(vim.treesitter.start, args.buf)
        end,
      })
    end,
  },
  { "nvim-treesitter/nvim-treesitter-context", opts = {} },

  -- LSP (server configs; Python servers resolved from the project's uv venv)
  {
    "neovim/nvim-lspconfig",
    config = function()
      -- Resolve an executable inside the project's uv-managed virtualenv.
      --
      -- The venv location is whatever uv itself would use, driven by
      -- UV_PROJECT_ENVIRONMENT (e.g. the Docker Sandbox sets it to
      -- ./.venv.agent); when unset, uv's default is .venv. We do NOT hard-code
      -- a preference between venv names — we read the same source of truth uv
      -- does. An absolute UV_PROJECT_ENVIRONMENT or an active VIRTUAL_ENV is
      -- honored directly.
      --
      -- Returns the absolute path to <venv>/bin/<exe> if it exists, else nil.
      -- Probes both the LSP root and cwd so it works whether nvim was opened at
      -- the project root or in a subdirectory.
      local function venv_bin(exe, root)
        -- An already-activated venv is authoritative.
        if vim.env.VIRTUAL_ENV then
          local p = vim.env.VIRTUAL_ENV .. "/bin/" .. exe
          if vim.uv.fs_stat(p) then
            return p
          end
        end
        local uv_env = vim.env.UV_PROJECT_ENVIRONMENT
        -- Absolute UV_PROJECT_ENVIRONMENT points straight at the venv.
        if uv_env and uv_env:sub(1, 1) == "/" then
          local p = uv_env .. "/bin/" .. exe
          return vim.uv.fs_stat(p) and p or nil
        end
        -- Otherwise it is a project-relative dir name (default ".venv"),
        -- resolved against candidate project roots.
        local venv_dir = (uv_env or ".venv"):gsub("^%./", "")
        for _, base in ipairs({ root, vim.fn.getcwd() }) do
          if base then
            local p = base .. "/" .. venv_dir .. "/bin/" .. exe
            if vim.uv.fs_stat(p) then
              return p
            end
          end
        end
        return nil
      end

      -- pyright: the langserver binary lives in the project venv and may not be
      -- on PATH (e.g. under the sandbox), so launch it from there, falling back
      -- to a PATH-installed one. The venv is the root_dir's, so a file of
      -- another project or worktree (:DiffviewStack) gets its own. Also point
      -- its interpreter at the same venv so third-party imports resolve. Settings must be mutated on the client in
      -- on_init: nvim sends them via didChangeConfiguration *after* initialize,
      -- so mutating the initialize params in before_init has no effect.
      vim.lsp.config("pyright", {
        cmd = function(dispatchers, config)
          local server = venv_bin("pyright-langserver", config.root_dir)
            or "pyright-langserver"
          return vim.lsp.rpc.start({ server, "--stdio" }, dispatchers)
        end,
        on_init = function(client)
          local python = venv_bin("python", client.config.root_dir)
          if python then
            client.config.settings = client.config.settings or {}
            client.config.settings.python = client.config.settings.python or {}
            client.config.settings.python.pythonPath = python
          end
        end,
      })
      -- ruff: same venv resolution, implemented differently — the Rust ruff
      -- server has no interpreter setting, so launch the project's own ruff
      -- binary when the venv has one (falls back to the global ruff). Server
      -- mode stabilized in ruff 0.5.3, so older pinned versions are ignored.
      vim.lsp.config("ruff", {
        cmd = function(dispatchers, config)
          local exe = "ruff"
          local venv_ruff = venv_bin("ruff", config.root_dir)
          if venv_ruff then
            local v = vim.fn.system({ venv_ruff, "--version" }):match("ruff (%S+)")
            local parsed = v and vim.version.parse(v)
            if parsed and vim.version.gt(parsed, vim.version.parse("0.5.2")) then
              exe = venv_ruff
            end
          end
          return vim.lsp.rpc.start({ exe, "server" }, dispatchers)
        end,
      })
      -- gopls and lspconfig's root_dir for it both run `go`. Where PATH has
      -- none, use the private one install.sh keeps; appended, so a go of the
      -- project or machine wins.
      local private_go = vim.env.HOME .. "/.local/opt/go/bin"
      if vim.fn.executable("go") == 0 and vim.uv.fs_stat(private_go .. "/go") then
        vim.env.PATH = vim.env.PATH .. ":" .. private_go
      end
      vim.lsp.enable({ "pyright", "ruff", "vtsls", "gopls" })
    end,
  },

  -- Completion (pure-Lua fuzzy matching; no native build required)
  {
    "saghen/blink.cmp",
    version = "1.*",
    opts = {
      fuzzy = { implementation = "lua" },
      completion = { documentation = { auto_show = true } },
    },
  },

  -- Pickers: files, grep, symbols, references, call hierarchy
  {
    "nvim-telescope/telescope.nvim",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      { "<leader>ff", function() require("telescope.builtin").find_files() end, desc = "Find files" },
      { "<leader>fg", function() require("telescope.builtin").live_grep() end, desc = "Live grep" },
      { "<leader>fs", function() require("telescope.builtin").lsp_document_symbols() end, desc = "Document symbols" },
      { "<leader>fS", function() require("telescope.builtin").lsp_dynamic_workspace_symbols() end, desc = "Workspace symbols" },
      { "<leader>fr", function() require("telescope.builtin").lsp_references() end, desc = "References" },
      { "<leader>fc", function() require("telescope.builtin").lsp_incoming_calls() end, desc = "Incoming calls" },
      { "<leader>fC", function() require("telescope.builtin").lsp_outgoing_calls() end, desc = "Outgoing calls" },
      { "<leader>fd", function() require("telescope.builtin").diagnostics() end, desc = "Diagnostics" },
      { "<leader>fh", function() require("telescope.builtin").help_tags() end, desc = "Search help" },
      { "<leader>fk", function() require("telescope.builtin").keymaps() end, desc = "Search keymaps" },
      { "<leader>ft", function() require("telescope.builtin").commands() end, desc = "Tools (all commands)" },
    },
  },
  -- Git: inline hunk markers + commit/history diff review
  -- Discoverability: popup menus of available keymaps while you wait mid-keypress
  { "folke/which-key.nvim", opts = {} },
  {
    "lewis6991/gitsigns.nvim",
    opts = {
      on_attach = function(bufnr)
        local gs = package.loaded.gitsigns
        local map = function(lhs, rhs, desc)
          vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc })
        end
        map("]h", function() gs.nav_hunk("next") end, "Next hunk")
        map("[h", function() gs.nav_hunk("prev") end, "Prev hunk")
        map("<leader>hp", gs.preview_hunk, "Preview hunk")
        map("<leader>hb", gs.blame_line, "Blame line")
        map("<leader>hs", gs.stage_hunk, "Stage hunk")
        map("<leader>hr", gs.reset_hunk, "Reset hunk")
        map("<leader>hd", gs.diffthis, "Diff file vs index")
        map("<leader>hD", function() gs.diffthis("~") end, "Diff file vs HEAD~")
      end,
    },
  },
  -- NOT lazy-loaded: its doc/ must stay on runtimepath for :help to resolve
  -- its tags (telescope help_tags lists docs from unloaded plugins, but
  -- :help can't open them until the plugin loads -> E661)
  { "sindrets/diffview.nvim" },
  -- File explorer: left sidebar that follows the current file, with git
  -- status and diagnostics. Replaces netrw for directory buffers (`nvim .`).
  {
    "nvim-neo-tree/neo-tree.nvim",
    branch = "v3.x",
    dependencies = {
      "nvim-lua/plenary.nvim",
      "MunifTanjim/nui.nvim",
      "nvim-tree/nvim-web-devicons", -- icons; needs a Nerd Font (Ghostty bundles one)
    },
    lazy = false, -- neo-tree lazy-loads itself; eager so it can hijack netrw
    keys = {
      { "<leader>fe", "<Cmd>Neotree toggle reveal left<CR>", desc = "Toggle file explorer" },
    },
    opts = {
      enable_git_status = true,
      enable_diagnostics = true,
      filesystem = {
        -- `nvim <dir>` / `:e <dir>` open the sidebar instead of netrw
        hijack_netrw_behavior = "open_default",
        -- keep the tree's cursor on the file being edited
        follow_current_file = { enabled = true },
        -- pick up files created/deleted outside nvim (e.g. by coding agents)
        use_libuv_file_watcher = true,
      },
    },
  },
  -- Window picker: letters over each window so neo-tree's `w`
  -- (open_with_window_picker) can target a specific split. Also usable
  -- directly via require("window-picker").pick_window().
  {
    "s1n7ax/nvim-window-picker",
    version = "2.*",
    lazy = true, -- loaded on first require (neo-tree requires it on `w`)
    opts = {
      hint = "floating-big-letter", -- big ASCII-art letter floated over each window
      filter_rules = {
        autoselect_one = true, -- a single candidate window is used without asking
        include_current_win = false,
        bo = {
          -- never offer the tree itself, popups, terminals or quickfix
          filetype = { "neo-tree", "neo-tree-popup", "notify" },
          buftype = { "terminal", "quickfix" },
        },
      },
    },
  },
}, {
  -- everything lives under the nvim data dir; nuke it to reset
  install = { missing = true },
  checker = { enabled = false },
})

-- Review comments for coding agents (<leader>r…, :Review*); recorded in
-- diffview or plain buffers and consumed by the address-review agent skill.
-- See lua/agent_review.lua.
require("agent_review").setup()
-- :DiffviewStack [base] [top]: one diffview tab per PR branch of a stack.
-- See lua/diffview_stack.lua.
require("diffview_stack").setup()

local lsp_augroup = vim.api.nvim_create_augroup("lsp-maps", { clear = true })
-- buffer-locally on LspAttach so non-LSP buffers keep vim's built-in gd/K.
vim.api.nvim_create_autocmd("LspAttach", {
  group = lsp_augroup,
  callback = function(args)
    local map = function(lhs, rhs, desc)
      vim.keymap.set("n", lhs, rhs, { buffer = args.buf, desc = desc })
    end
    map("gd", vim.lsp.buf.definition, "LSP: go to definition")
    map("gD", vim.lsp.buf.declaration, "LSP: go to declaration")
    map("K", function() vim.lsp.buf.hover({ border = "rounded" }) end, "LSP: hover")
    map("gci", vim.lsp.buf.incoming_calls, "LSP: incoming calls")
    map("gco", vim.lsp.buf.outgoing_calls, "LSP: outgoing calls")
  end,
})

-- Floating lazygit -----------------------------------------------------------
local lazygit_win = nil
local function lazygit_toggle()
  if lazygit_win and vim.api.nvim_win_is_valid(lazygit_win) then
    vim.api.nvim_win_close(lazygit_win, true)
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  local width = math.floor(vim.o.columns * 0.9)
  local height = math.floor(vim.o.lines * 0.9)
  lazygit_win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2),
    border = "rounded",
    style = "minimal",
  })
  vim.fn.jobstart({ "lazygit" }, {
    term = true,
    on_exit = function()
      if lazygit_win and vim.api.nvim_win_is_valid(lazygit_win) then
        vim.api.nvim_win_close(lazygit_win, true)
      end
    end,
  })
  vim.cmd("startinsert")
end
vim.keymap.set("n", "<leader>gg", lazygit_toggle, { desc = "Toggle lazygit" })
