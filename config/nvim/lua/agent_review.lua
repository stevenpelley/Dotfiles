-- Review comments for coding-agent feedback loops.
--
-- Record line-anchored review comments while reading diffs in diffview.nvim
-- (or any file buffer); a coding agent then reads and resolves them with the
-- `address-review` skill (~/Dotfiles/agents/skills/address-review).
--
-- Each comment captures what you would otherwise type by hand: the revision
-- being viewed (full commit SHA, INDEX or WORKTREE), which side of the diff,
-- the repo-relative path, the line range, the code on those lines, the
-- enclosing function/class (treesitter), and the commit(s) that introduced
-- those lines (git blame) — so comments made while reviewing a whole stack
-- still point at the commit that needs fixing.
--
-- Storage: <git-common-dir>/agent-review/comments.jsonl, one JSON object per
-- line. Inside .git it can never be committed, and the common dir is shared
-- by every worktree of the repository. The skill's scripts/review.py reads
-- and updates the same file; keep the two in sync when changing the schema.
--
-- Schema (all optional fields are omitted rather than null):
--   id          "r" + 6 hex chars
--   status      "open" | "resolved" | "wontfix"
--   created     ISO-8601 UTC
--   repo        worktree toplevel the comment was made in; may be another
--               worktree than the agent's, e.g. a :DiffviewStack review
--               worktree. WORKTREE/UNCOMMITTED lines live in this worktree
--   head        branch (or detached SHA) checked out in `repo` at review time
--   head_sha    40-char SHA of `repo`'s HEAD at review time (always set)
--   rev         viewed revision: 40-char SHA | "INDEX" | "WORKTREE"
--   side        "old" | "new" (left / right side of the diff)
--   other_rev   revision on the other side of the diff, if any
--   path        repo-relative path at `rev`; other_path at `other_rev`
--   line_start, line_end   1-based inclusive line numbers in `rev`'s file
--   code        the commented lines, verbatim (re-anchor when lines move)
--   context     enclosing symbols, e.g. "MyClass > my_method"
--   commits     new side: commits that last touched the lines (git blame;
--               "UNCOMMITTED" for working-tree changes). old side: commits
--               between rev and other_rev touching the file.
--   body        the comment text
--   replies     [{ by = "user" | "agent", body, at, commit? }]
--
-- Writers hold <store>.lock (see with_lock) while they load, change and rewrite
-- the file, so nvim and the agent cannot drop each other's changes.
--
-- Signs/virtual text mark commented lines in diff and file buffers. Line
-- numbers are those of the reviewed revision. If a file has changed since, a
-- comment is shown where its `code` is now (see anchor), or at its old line
-- if that code is gone. WORKTREE comments only show in the worktree (`repo`)
-- they were made in.
--
-- The comments panel and :ReviewGo are in agent_review_panel.lua.

local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("agent_review")

local STORE_DIR = "agent-review"
local STORE_FILE = "comments.jsonl"
local SHA_PATTERN = "^(" .. ("%x"):rep(40) .. ") %d+ %d+"
local ZERO_SHA = ("0"):rep(40)

-- git ------------------------------------------------------------------------

---@return string? stdout, string? stderr
local function git(args, opts)
  opts = opts or {}
  local cmd = { "git" }
  if opts.cwd then
    vim.list_extend(cmd, { "-C", opts.cwd })
  end
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { text = true, stdin = opts.stdin }):wait()
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or "")
  end
  return res.stdout or ""
end

local toplevel_cache = {}
local function toplevel_for(dir)
  if toplevel_cache[dir] == nil then
    local out = git({ "rev-parse", "--show-toplevel" }, { cwd = dir })
    toplevel_cache[dir] = out and vim.trim(out) or false
  end
  return toplevel_cache[dir] or nil
end

local store_cache = {}
local function store_for(top)
  if not store_cache[top] then
    local out = git({ "rev-parse", "--path-format=absolute", "--git-common-dir" }, { cwd = top })
    if not out then
      return nil
    end
    store_cache[top] = vim.trim(out) .. "/" .. STORE_DIR .. "/" .. STORE_FILE
  end
  return store_cache[top]
end

local sha_cache = {}
local function full_sha(rev, top)
  if not rev or #rev == 40 then
    return rev
  end
  if not sha_cache[rev] then
    local out = git({ "rev-parse", "--verify", rev .. "^{commit}" }, { cwd = top })
    sha_cache[rev] = out and vim.trim(out) or rev
  end
  return sha_cache[rev]
end

local function short(rev)
  if rev and rev:match("^%x+$") and #rev == 40 then
    return rev:sub(1, 8)
  end
  return rev or "?"
end

-- store ----------------------------------------------------------------------

local function load(path)
  local f = path and io.open(path, "r")
  if not f then
    return {}
  end
  local items = {}
  for line in f:lines() do
    if line:match("%S") then
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if ok and type(obj) == "table" then
        table.insert(items, obj)
      end
    end
  end
  f:close()
  return items
end

-- empty Lua tables are ambiguous in JSON; omit empty lists entirely
local function encode(c)
  for _, k in ipairs({ "replies", "commits", "code" }) do
    if type(c[k]) == "table" and #c[k] == 0 then
      c[k] = nil
    end
  end
  return vim.json.encode(c)
end

local function save(path, items)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local tmp = path .. ".tmp." .. vim.uv.os_getpid()
  local f = assert(io.open(tmp, "w"))
  local ok, err = true, nil
  for _, c in ipairs(items) do
    if ok then
      ok, err = f:write(encode(c), "\n")
    end
  end
  local closed, close_err = f:close() -- a full disk may only show here
  if not (ok and closed) then
    os.remove(tmp)
    error("review: cannot write " .. path .. ": " .. tostring(err or close_err))
  end
  assert(os.rename(tmp, path))
end

-- Runs fn holding <path>.lock, created exclusively and holding a random token.
-- A lock whose token has not changed for LOCK_STALE_MS was left by a crash and
-- is removed. Timed by the waiter, not by the file's mtime: sandboxes sharing
-- the file may disagree about the time. Same protocol as review.py's lock().
local LOCK_STALE_MS = 5000
local LOCK_RETRY_MS = 20

local function read_all(path)
  local f = io.open(path, "r")
  local text = f and f:read("*a")
  if f then
    f:close()
  end
  return text
end

local function with_lock(path, fn)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local lock = path .. ".lock"
  local token = vim.fn.sha256(vim.uv.os_getpid() .. tostring(vim.uv.hrtime()) .. tostring(math.random()))
  local seen, waited = nil, 0
  while true do
    local fd, err, code = vim.uv.fs_open(lock, "wx", 420) -- 0644
    if fd then
      vim.uv.fs_write(fd, token)
      vim.uv.fs_close(fd)
      break
    elseif code ~= "EEXIST" then
      error("review: cannot lock " .. path .. ": " .. tostring(err))
    end
    local holder = read_all(lock)
    if holder ~= seen then
      seen, waited = holder, 0
    elseif waited >= LOCK_STALE_MS then
      os.remove(lock)
      seen, waited = nil, 0
    end
    vim.uv.sleep(LOCK_RETRY_MS)
    waited = waited + LOCK_RETRY_MS
  end
  local ok, res = xpcall(fn, debug.traceback)
  if read_all(lock) == token then
    os.remove(lock)
  end
  if not ok then
    error(res, 0)
  end
  return res
end

local function append(path, c)
  with_lock(path, function()
    local items = load(path)
    table.insert(items, c)
    save(path, items)
  end)
end

-- fn changes the comment in place, or returns false to delete it. Returns the
-- comment as saved (or deleted), or false if it is gone.
local function update(path, id, fn)
  local found = with_lock(path, function()
    local items = load(path)
    for i, c in ipairs(items) do
      if c.id == id then
        if fn(c) == false then
          table.remove(items, i)
        end
        save(path, items)
        return c
      end
    end
    return false
  end)
  if not found then
    vim.notify("review: comment " .. id .. " no longer exists", vim.log.levels.WARN)
  end
  return found
end

local function now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function new_id()
  return "r" .. vim.fn.sha256(tostring(vim.uv.hrtime()) .. tostring(math.random())):sub(1, 6)
end

-- location of a window: which repo/rev/path its buffer shows -----------------

local function rev_id(rev, top)
  local ok, revmod = pcall(require, "diffview.vcs.rev")
  if not ok or not rev then
    return nil
  end
  local RevType = revmod.RevType
  if rev.type == RevType.LOCAL then
    return "WORKTREE"
  elseif rev.type == RevType.STAGE then
    return "INDEX"
  elseif rev.type == RevType.COMMIT then
    return full_sha(rev.commit, top)
  end
end

---@class AgentReviewLoc
---@field buf integer
---@field top string
---@field path string
---@field rev string
---@field side "old"|"new"
---@field other_rev? string
---@field other_path? string

---@return AgentReviewLoc?
local function locate(winid)
  winid = winid or api.nvim_get_current_win()
  local buf = api.nvim_win_get_buf(winid)

  local ok, lib = pcall(require, "diffview.lib")
  local view = ok and lib.get_current_view() or nil
  if view and view.cur_layout and view.adapter then
    local top = view.adapter.ctx.toplevel
    for _, w in ipairs(view.cur_layout.windows) do
      if w.id == winid then
        local file = w.file
        if not file or file.nulled or not file.rev then
          return nil
        end
        local loc = {
          buf = file.bufnr or buf,
          top = top,
          path = file.path,
          rev = rev_id(file.rev, top),
          side = file.symbol == "a" and "old" or "new",
        }
        for _, o in ipairs(view.cur_layout.windows) do
          if o ~= w and o.file and o.file.rev and not o.file.nulled then
            loc.other_rev = rev_id(o.file.rev, top)
            loc.other_path = o.file.path
            break
          end
        end
        return loc.rev and loc or nil
      end
    end
  end

  -- plain file buffer: the working tree version
  if vim.bo[buf].buftype ~= "" then
    return nil
  end
  local name = api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  local real = vim.uv.fs_realpath(name) or name
  local top = toplevel_for(vim.fs.dirname(real))
  if not top then
    return nil
  end
  local rtop = vim.uv.fs_realpath(top) or top
  if real:sub(1, #rtop + 1) ~= rtop .. "/" then
    return nil
  end
  return { buf = buf, top = top, path = real:sub(#rtop + 2), rev = "WORKTREE", side = "new" }
end

-- commits responsible for the commented lines --------------------------------

local function blame_commits(loc, s, e)
  local args = { "blame", "--porcelain", "-L", s .. "," .. e }
  local stdin
  if loc.rev == "WORKTREE" or loc.rev == "INDEX" then
    -- blame the buffer contents as shown (unsaved edits / staged version)
    vim.list_extend(args, { "--contents", "-" })
    stdin = table.concat(api.nvim_buf_get_lines(loc.buf, 0, -1, false), "\n") .. "\n"
  else
    table.insert(args, loc.rev)
  end
  vim.list_extend(args, { "--", loc.path })
  local out = git(args, { cwd = loc.top, stdin = stdin })
  local seen, list = {}, {}
  for line in (out or ""):gmatch("[^\n]+") do
    local sha = line:match(SHA_PATTERN)
    if sha then
      sha = sha == ZERO_SHA and "UNCOMMITTED" or sha
      if not seen[sha] then
        seen[sha] = true
        table.insert(list, sha)
      end
    end
  end
  return list
end

local function commits_for(loc, s, e)
  if loc.side == "new" then
    return blame_commits(loc, s, e)
  end
  -- old side: the change happened somewhere between this rev and the other
  -- side; list the commits in that range that touched the file
  if not loc.other_rev or loc.rev:match("[^%x]") then
    return {}
  end
  local to = loc.other_rev:match("^%x+$") and loc.other_rev or "HEAD"
  local paths = { loc.path }
  if loc.other_path and loc.other_path ~= loc.path then
    table.insert(paths, loc.other_path)
  end
  local args = { "log", "--format=%H", loc.rev .. ".." .. to, "--" }
  vim.list_extend(args, paths)
  local out = git(args, { cwd = loc.top })
  local list = vim.split(vim.trim(out or ""), "\n", { trimempty = true })
  if loc.other_rev == "WORKTREE" or loc.other_rev == "INDEX" then
    table.insert(list, 1, "UNCOMMITTED")
  end
  return list
end

-- enclosing function/class names via treesitter ------------------------------

local CONTAINERS = { "function", "method", "class", "struct", "impl", "interface", "module", "enum", "trait", "namespace" }

local function ts_context(buf, row)
  local ok, parser = pcall(vim.treesitter.get_parser, buf)
  if not ok or not parser then
    return nil
  end
  pcall(function() parser:parse() end)
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local col = math.max((line:find("%S") or 1) - 1, 0)
  local ok2, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { row, col } })
  if not ok2 or not node then
    return nil
  end
  local parts = {}
  while node do
    local t = node:type()
    if not t:find("call", 1, true) then
      for _, k in ipairs(CONTAINERS) do
        if t:find(k, 1, true) then
          local name = node:field("name")[1]
          if name then
            table.insert(parts, 1, (vim.treesitter.get_node_text(name, buf):gsub("\n.*", "")))
          end
          break
        end
      end
    end
    node = node:parent()
  end
  return #parts > 0 and table.concat(parts, " > ") or nil
end

-- UI ---------------------------------------------------------------------------

-- Markdown buffer for multi-line input. <C-s>, :w, :x and ZZ save: they call
-- close() and then on_submit(text). If that raises an error or returns false,
-- the text goes to the unnamed register, so it is never lost. The buffer is
-- "acwrite", so writing it runs BufWriteCmd (the save) instead of touching a
-- file, and :q on unsaved text warns (E37).
local function input_buffer(initial, close, on_submit)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].swapfile = false
  -- acwrite needs a buffer name for :w
  api.nvim_buf_set_name(buf, "agent-review://" .. buf)
  vim.bo[buf].filetype = "markdown"
  api.nvim_buf_set_lines(buf, 0, -1, false, initial or {})
  vim.bo[buf].modified = false

  local done = false
  local function finish(lines)
    vim.cmd("stopinsert")
    close()
    local text = vim.trim(table.concat(lines, "\n"))
    if text == "" then
      vim.notify("review: empty text, nothing saved")
      return
    end
    local ok, res = pcall(on_submit, text)
    if not ok or res == false then
      vim.fn.setreg('"', text)
      vim.notify("review: not saved; your text is in the unnamed register (p pastes it)"
        .. (ok and "" or "\n" .. tostring(res)), vim.log.levels.ERROR)
    end
  end
  -- Take the text now; for :w close later, because :x and ZZ close the window
  -- themselves once the write returns.
  local function submit(run)
    if done then
      return
    end
    done = true
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    vim.bo[buf].modified = false
    run(function() finish(lines) end)
  end
  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function() submit(vim.schedule) end,
  })
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    submit(function(fn) fn() end)
  end, { buffer = buf, desc = "Save" })
  return buf
end

-- input_buffer in a float. q/<Esc> cancel.
local function input(title, initial, on_submit)
  local win
  local function close()
    vim.cmd("stopinsert")
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  local buf = input_buffer(initial, close, on_submit)
  vim.bo[buf].bufhidden = "wipe"
  local width = math.min(100, math.floor(vim.o.columns * 0.7))
  local height = math.min(14, math.floor(vim.o.lines * 0.4))
  win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    style = "minimal",
    title = " " .. title .. " ",
    title_pos = "center",
    footer = " <C-s> / :w / ZZ save · q / <Esc> cancel ",
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.keymap.set("n", "q", close, { buffer = buf, desc = "Cancel" })
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, desc = "Cancel" })
  if not initial or #initial == 0 then
    vim.cmd("startinsert")
  end
end

local function first_line(s)
  return (s or ""):match("[^\n]*")
end

-- Where comment c is in `lines` now: first line, last line (1-based), and how
-- it was found:
--   "same"       the code is on its original lines
--   "moved"      the code is elsewhere, in one place
--   "ambiguous"  the code is in several other places; this is the nearest
--   "gone"       the code is not there; these are the original line numbers
local function anchor(lines, c)
  local s = c.line_start or 1
  local len = (c.line_end or s) - s
  local code = c.code or {}
  local function at(row)
    for i, text in ipairs(code) do
      if lines[row + i - 1] ~= text then
        return false
      end
    end
    return true
  end
  if at(s) then
    return s, s + len, "same"
  end
  local best, hits = nil, 0
  if table.concat(code):match("%S") then
    for row = 1, #lines - #code + 1 do
      if at(row) then
        hits = hits + 1
        if not best or math.abs(row - s) < math.abs(best - s) then
          best = row
        end
      end
    end
  end
  if best then
    return best, best + len, hits == 1 and "moved" or "ambiguous"
  end
  local n = math.max(#lines, 1)
  return math.min(s, n), math.min(s + len, n), "gone"
end

local function place(buf, lines, c)
  local n = api.nvim_buf_line_count(buf)
  local s, e = anchor(lines, c)
  s, e = math.min(s, n) - 1, math.min(e, n) - 1
  local open = c.status == "open"
  local hl = open and "DiagnosticWarn" or "Comment"
  for row = s, e do
    pcall(api.nvim_buf_set_extmark, buf, ns, row, 0, {
      sign_text = row == s and (open and "◆" or "◇") or "│",
      sign_hl_group = hl,
      priority = 20,
    })
  end
  local tag = ""
  local last = c.replies and c.replies[#c.replies]
  if not open then
    tag = "[" .. (c.status or "?") .. "] "
  elseif last and last.by == "agent" then
    tag = "[agent replied] "
  end
  pcall(api.nvim_buf_set_extmark, buf, ns, s, 0, {
    virt_text = { { "  " .. tag .. first_line(c.body), hl } },
    virt_text_pos = "eol",
    hl_mode = "combine",
  })
end

-- Does comment c belong to the revision/file shown at loc? WORKTREE and INDEX
-- are per worktree, so those also need the same worktree.
local function matches(c, loc)
  if c.rev ~= loc.rev or c.path ~= loc.path then
    return false
  end
  if (c.rev == "WORKTREE" or c.rev == "INDEX") and c.repo then
    return c.repo == loc.top
  end
  return true
end

--- Redraw signs for every window in the current tabpage, and the panel.
function M.refresh()
  local loaded = {}
  for _, winid in ipairs(api.nvim_tabpage_list_wins(0)) do
    local ok, loc = pcall(locate, winid)
    if ok and loc and api.nvim_buf_is_valid(loc.buf) then
      api.nvim_buf_clear_namespace(loc.buf, ns, 0, -1)
      local store = store_for(loc.top)
      if store then
        loaded[store] = loaded[store] or load(store)
        local lines
        for _, c in ipairs(loaded[store]) do
          if matches(c, loc) then
            lines = lines or api.nvim_buf_get_lines(loc.buf, 0, -1, false)
            place(loc.buf, lines, c)
          end
        end
      end
    end
  end
  require("agent_review_panel").render()
end

local function current_loc()
  local loc = locate()
  if not loc then
    vim.notify("review: not a diffview diff window or a file inside a git repo", vim.log.levels.WARN)
    return nil
  end
  local store = store_for(loc.top)
  if not store then
    vim.notify("review: cannot resolve the git dir for " .. loc.top, vim.log.levels.ERROR)
    return nil
  end
  return loc, store
end

-- Calls fn(comment, store) for the comment under the cursor (asks if several).
local function with_comment_at_cursor(fn)
  local loc, store = current_loc()
  if not loc then
    return
  end
  local line = api.nvim_win_get_cursor(0)[1]
  local lines = api.nvim_buf_get_lines(loc.buf, 0, -1, false)
  local hits = {}
  for _, c in ipairs(load(store)) do
    if matches(c, loc) then
      local first, last = anchor(lines, c)
      if line >= first and line <= last then
        table.insert(hits, c)
      end
    end
  end
  if #hits == 0 then
    vim.notify("review: no comment on this line")
  elseif #hits == 1 then
    fn(hits[1], store)
  else
    vim.ui.select(hits, {
      prompt = "Comment",
      format_item = function(c)
        return string.format("%s [%s] %s", c.id, c.status, first_line(c.body))
      end,
    }, function(c)
      if c then
        fn(c, store)
      end
    end)
  end
end

-- actions ----------------------------------------------------------------------

--- Add a comment on lines s..e (1-based, inclusive) of the current window.
function M.add(s, e)
  local loc, store = current_loc()
  if not loc then
    return
  end
  s, e = math.min(s, e), math.max(s, e)
  local code = api.nvim_buf_get_lines(loc.buf, s - 1, e, false)
  local context = ts_context(loc.buf, s - 1)
  local commits = commits_for(loc, s, e)
  local head_sha = vim.trim(git({ "rev-parse", "HEAD" }, { cwd = loc.top }) or "")
  local head = git({ "rev-parse", "--abbrev-ref", "HEAD" }, { cwd = loc.top })
  head = head and vim.trim(head)
  if head == "HEAD" then
    head = head_sha
  end
  local title = string.format("%s %s:%d-%d", short(loc.rev), loc.path, s, e)
  input("Review " .. title, nil, function(body)
    local c = {
      id = new_id(),
      status = "open",
      created = now(),
      repo = loc.top,
      head = head,
      head_sha = head_sha ~= "" and head_sha or nil,
      rev = loc.rev,
      side = loc.side,
      other_rev = loc.other_rev,
      path = loc.path,
      other_path = loc.other_path ~= loc.path and loc.other_path or nil,
      line_start = s,
      line_end = e,
      code = code,
      context = context,
      commits = commits,
      body = body,
    }
    append(store, c)
    vim.notify(string.format("review: %s saved (%s)", c.id, title))
    M.refresh()
  end)
end

function M.edit()
  with_comment_at_cursor(function(c, store)
    input("Edit " .. c.id, vim.split(c.body or "", "\n"), function(body)
      local saved = update(store, c.id, function(x) x.body = body end)
      M.refresh()
      return saved
    end)
  end)
end

local function add_reply(c, store, body)
  local saved = update(store, c.id, function(x)
    x.replies = x.replies or {}
    table.insert(x.replies, { by = "user", body = body, at = now() })
    x.status = "open"
  end)
  M.refresh()
  return saved
end

local function reply_to(c, store)
  input("Reply to " .. c.id, nil, function(body) return add_reply(c, store, body) end)
end

local function toggle(c, store)
  update(store, c.id, function(x)
    x.status = x.status == "open" and "resolved" or "open"
  end)
  M.refresh()
end

--- Reply to a comment (e.g. answering an agent's question); reopens it.
function M.reply()
  with_comment_at_cursor(reply_to)
end

function M.toggle_resolved()
  with_comment_at_cursor(toggle)
end

function M.delete()
  with_comment_at_cursor(function(c, store)
    if vim.fn.confirm("Delete review comment " .. c.id .. "?", "&Yes\n&No", 2) == 1 then
      update(store, c.id, function() return false end)
      M.refresh()
    end
  end)
end

-- the whole comment thread as markdown
local function thread_lines(c)
  local lines = {
    string.format("**%s** · %s · %s %s:%d-%d", c.id, c.status, short(c.rev), c.path, c.line_start, c.line_end),
  }
  if c.context then
    table.insert(lines, "in `" .. c.context .. "`")
  end
  if c.commits and #c.commits > 0 then
    table.insert(lines, "commits: " .. table.concat(vim.tbl_map(short, c.commits), ", "))
  end
  table.insert(lines, "")
  vim.list_extend(lines, vim.split(c.body or "", "\n"))
  for _, r in ipairs(c.replies or {}) do
    table.insert(lines, "")
    table.insert(lines, string.format("**%s** (%s)%s:", r.by or "?", r.at or "", r.commit and (" fixed in " .. short(r.commit)) or ""))
    vim.list_extend(lines, vim.split(r.body or "", "\n"))
  end
  return lines
end

function M.show()
  with_comment_at_cursor(function(c)
    vim.lsp.util.open_floating_preview(thread_lines(c), "markdown", { border = "rounded", focus_id = "agent_review", max_width = 100 })
  end)
end

-- for agent_review_panel.lua
M._core = {
  git = git,
  load = load,
  store_for = store_for,
  toplevel_for = toplevel_for,
  locate = locate,
  rev_id = rev_id,
  matches = matches,
  anchor = anchor,
  first_line = first_line,
  thread_lines = thread_lines,
  reply_to = reply_to,
  toggle = toggle,
}

-- setup ------------------------------------------------------------------------

function M.setup()
  local panel = require("agent_review_panel")
  local cmd = api.nvim_create_user_command
  cmd("ReviewComment", function(o) M.add(o.line1, o.line2) end, { range = true, desc = "Add review comment" })
  cmd("ReviewEdit", M.edit, { desc = "Edit review comment under cursor" })
  cmd("ReviewReply", M.reply, { desc = "Reply to review comment under cursor (reopens it)" })
  cmd("ReviewToggle", M.toggle_resolved, { desc = "Toggle resolved on review comment under cursor" })
  cmd("ReviewDelete", M.delete, { desc = "Delete review comment under cursor" })
  cmd("ReviewShow", M.show, { desc = "Show review comment thread under cursor" })
  cmd("ReviewList", function(o) panel.open(o.bang) end, { bang = true, desc = "Panel of open (! = all) review comments" })
  cmd("ReviewGo", function(o) panel.go(o.args) end, {
    nargs = 1,
    complete = panel.complete,
    desc = "Jump to a review comment by id, in its diff",
  })

  local map = vim.keymap.set
  map("n", "<leader>rc", "<Cmd>ReviewComment<CR>", { desc = "Review: comment on line" })
  map("x", "<leader>rc", ":ReviewComment<CR>", { desc = "Review: comment on selection" })
  map("n", "<leader>re", M.edit, { desc = "Review: edit comment" })
  map("n", "<leader>rr", M.reply, { desc = "Review: reply (reopens)" })
  map("n", "<leader>rt", M.toggle_resolved, { desc = "Review: toggle resolved" })
  map("n", "<leader>rd", M.delete, { desc = "Review: delete comment" })
  map("n", "<leader>rs", M.show, { desc = "Review: show thread" })
  map("n", "<leader>rl", function() panel.open(false) end, { desc = "Review: panel of open comments" })
  map("n", "<leader>rL", function() panel.open(true) end, { desc = "Review: panel of all comments" })
  -- discovery next to the other <leader>f pickers: every review keymap
  -- (descs all start with "Review:"); <CR> runs the selected one
  map("n", "<leader>fR", function()
    require("telescope.builtin").keymaps({ modes = { "n", "x" }, default_text = "Review: " })
  end, { desc = "Review keymaps (comments for agents)" })
  local ok, wk = pcall(require, "which-key")
  if ok and wk.add then
    wk.add({ { "<leader>r", group = "review" } })
  end

  local group = api.nvim_create_augroup("agent-review", { clear = true })
  local refresh = function() vim.schedule(function() pcall(M.refresh) end) end
  api.nvim_create_autocmd("User", { group = group, pattern = "DiffviewDiffBufWinEnter", callback = refresh })
  -- FocusGained: pick up comments the agent resolved/replied to meanwhile
  api.nvim_create_autocmd({ "BufWinEnter", "FocusGained" }, { group = group, callback = refresh })
end

return M
