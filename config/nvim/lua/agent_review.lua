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
-- Storage: only the skill's scripts/review.py reads and writes the comments; it
-- describes the files, in <git-common-dir>/agent-review/changes/. Inside .git
-- they can never be committed, and the common dir is shared by every worktree
-- of the repository. Fields that are new here need no change there. It also
-- keeps a permanent log of every change, outside the repository.
--
-- Schema (all optional fields are omitted rather than null):
--   id          "r" + 6 hex chars; "t" + 6 for a tangent
--   kind        "tangent" for a question on the side, which is not a comment on the
--               change: address-review never sees it, and it has no state to
--               approve. Without path, lines and so on if asked away from code
--   status      "open" | "resolved" | "wontfix"
--   state       of an open comment: "approved": address-review makes the change,
--               and replies are notes for it; "live": still being discussed, and
--               nothing is changed yet. Comments older than this have none, and
--               count as live
--   created     ISO-8601 UTC
--   repo        worktree toplevel the comment was made in; may be another
--               worktree than the agent's, e.g. a :DiffviewStack review
--               worktree. WORKTREE/UNCOMMITTED lines live in this worktree
--   head        branch (or detached SHA) checked out in `repo` at review time
--   branch      a branch at that commit if `head` is a detached SHA, as in a
--               :DiffviewStack review worktree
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
--   scope       for a comment that is not on code: "branch", on the PR of `branch`,
--               or "stack", on all PRs in `branches` (names, bottom first). These have
--               no rev, path, lines or other fields about code; head_sha is the tip
--   body        the comment text
--   replies     [{ by = "user" | "agent", body, at, commit?, live? }]; live: from
--               the conversation in agent_review_talk.lua, not address-review.
--               An answer to a tangent may have `places`: agent_review_places.lua
--   from        id of the tangent that a comment was made from
--   author      "agent" for a finding of an agent that reviewed the code, with `agent`
--               {model, run, session?}; missing for the user's own comments
--   pr          {number, url, title, author, branch} of the PR, if it is someone else's:
--               approving the comment then means that it may be posted there, and
--               address-review leaves it alone. See prs_of
--   posted      what the review-pr skill posted there, if anything; see its post.py
--   tag         what was chosen in the tag menu, e.g. "complex" (see TAGS)
--   stage       "tagged": only the tag was chosen, and `body` is its label. Gone
--               once the user edits the comment or replies in their own words
--
-- Signs/virtual text mark commented lines in diff and file buffers. Line
-- numbers are those of the reviewed revision. If a file has changed since, a
-- comment is shown where its `code` is now (see anchor), or at its old line
-- if that code is gone. WORKTREE comments only show in the worktree (`repo`)
-- they were made in.
--
-- The comments panel and :ReviewGo are in agent_review_panel.lua, which also shows
-- the reading lists of agent_review_read.lua.

local M = {}

local talk = require("agent_review_talk")
local places = require("agent_review_places")

local api = vim.api
local ns = api.nvim_create_namespace("agent_review")

-- this file is <dotfiles>/config/nvim/lua/agent_review.lua, perhaps behind a symlink
local DOTFILES = vim.fs.normalize(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2)) .. "/../../../..")
local REVIEW_PY = DOTFILES .. "/agents/skills/address-review/scripts/review.py"
local SHA_PATTERN = "^(" .. ("%x"):rep(40) .. ") %d+ %d+"
local ZERO_SHA = ("0"):rep(40)

-- the tag menu, in order; `body` is what the comment says until it is discussed
local TAGS = {
  { key = "c", name = "complex", body = "Too complex: simplify this" },
  { key = "i", name = "indirect", body = "Too indirect: too many layers or abstractions" },
  { key = "x", name = "explain", body = "Needs explanation: missing context or comments" },
  { key = "w", name = "why", body = "Why this way?" },
  { key = "p", name = "place", body = "Wrong place: organize it differently" },
}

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
    store_cache[top] = vim.trim(out) .. "/agent-review/changes" -- as in review.py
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

-- Runs review.py on the store. Raises its message if it fails.
local function review_py(store, args, input)
  local cmd = { "python3", REVIEW_PY, "--store", store }
  local ran, proc = pcall(vim.system, vim.list_extend(cmd, args), { text = true, stdin = input })
  if not ran then
    error("review: cannot run python3, which stores the comments: " .. tostring(proc), 0)
  end
  local res = proc:wait()
  if res.code ~= 0 then
    error("review: " .. vim.trim(res.stderr or ""), 0)
  elseif vim.trim(res.stderr or "") ~= "" then
    vim.notify(vim.trim(res.stderr), vim.log.levels.WARN) -- saved, but not logged
  end
  return vim.json.decode(res.stdout, { luanil = { object = true, array = true } })
end

-- Changes when a file in dir does, also if another machine wrote it.
local function fingerprint(dir)
  local out = {}
  for name in vim.fs.dir(dir) do
    local stat = vim.uv.fs_stat(dir .. "/" .. name)
    if stat then
      table.insert(out, table.concat({ name, stat.size, stat.mtime.sec, stat.mtime.nsec }, ":"))
    end
  end
  table.sort(out)
  return table.concat(out, "\n")
end

local loaded = {} ---@type table<string, { mark?: string, comments: table[] }> by store
local retrying = false

-- The comments in the store. Don't change them: they are kept until a file changes.
local function load(store)
  local last = loaded[store]
  local mark = fingerprint(store)
  if mark == "" and not vim.uv.fs_stat(vim.fs.dirname(store) .. "/comments.jsonl") then -- the old format
    return {}
  elseif last and last.mark == mark then
    return last.comments
  end
  local ok, res = pcall(review_py, store, { "dump" })
  if not ok then
    vim.notify_once(res, vim.log.levels.ERROR)
    return last and last.comments or {}
  end
  local complete = true
  for _, problem in ipairs(res.problems) do
    vim.notify_once("review: " .. problem, vim.log.levels.WARN)
    complete = complete and not vim.startswith(problem, "cannot ")
  end
  if not complete and not retrying then
    -- another machine's new file, which can take a moment to become readable
    retrying = true
    vim.defer_fn(function()
      retrying = false
      M.refresh()
    end, 1000)
  end
  loaded[store] = { mark = complete and mark or nil, comments = res.comments }
  return res.comments
end

-- Saves one change to a comment. what: { comment } for a new one, else { set } to
-- change fields (vim.NIL removes one) and { reply } to add to the thread; and by,
-- if it is not the user's. event is one of those in review.py. Raises an error if it cannot be saved. Returns
-- the comment as it is now (or was, if deleted), or false if it is gone.
local function change(store, event, id, what)
  local input = vim.tbl_extend("force", { event = event, id = id, by = "user" }, what or {})
  local saved = review_py(store, { "change" }, vim.json.encode(input))
  if not saved then
    vim.notify("review: comment " .. id .. " no longer exists", vim.log.levels.WARN)
  end
  return saved or false
end

-- Other people's PRs that were fetched for review (review-pr skill), as recorded in
-- <git-common-dir>/agent-review/prs/; review.py describes the fields.
local function prs_of(store)
  local dir, out = vim.fs.dirname(store) .. "/prs", {}
  for name, kind in vim.fs.dir(dir) do
    if kind == "file" and name:match("^[^.].*%.json$") then
      local f = io.open(dir .. "/" .. name, "r")
      local ok, data = pcall(vim.json.decode, f and f:read("*a") or "", { luanil = { object = true, array = true } })
      if f then
        f:close()
      end
      if ok and type(data) == "table" and data.v == 1 then
        table.insert(out, data)
      end
    end
  end
  return out
end

-- What a comment says about the fetched PR that it is on, or nil. It is found by its
-- branch, or else by a commit that the PR is or was at: the first of shas that is one.
local function pr_for(store, branch, shas)
  local prs, found = prs_of(store), nil
  for _, pr in ipairs(prs) do
    found = pr.branch == branch and pr or found
  end
  for _, sha in ipairs(shas or {}) do
    for _, pr in ipairs(prs) do
      found = found or vim.tbl_contains(pr.heads, sha) and pr or nil
    end
  end
  return found and { number = found.number, url = found.url, title = found.title, author = found.author,
    branch = found.branch }
end

local function now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function new_id(prefix)
  return (prefix or "r") .. vim.fn.sha256(tostring(vim.uv.hrtime()) .. tostring(math.random())):sub(1, 6)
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
-- file, and :q on unsaved text warns (E37). Writing it from another window, with
-- :wa or :wqa, does not send it: it may be half-written.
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
  -- tracked here, because :wa makes each buffer current while it writes it (but
  -- without these events)
  local focused = false
  api.nvim_create_autocmd({ "BufEnter", "BufLeave" }, {
    buffer = buf,
    callback = function(ev) focused = ev.event == "BufEnter" end,
  })
  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      if focused then
        submit(vim.schedule)
      else
        vim.notify("review: text you have not sent stays unsent", vim.log.levels.WARN)
      end
    end,
  })
  -- Cmd-S and Alt-S too: unmapped, nvim takes them for a plain s, which deletes a
  -- character
  for _, lhs in ipairs({ "<C-s>", "<D-s>", "<M-s>" }) do
    vim.keymap.set({ "n", "i", "v" }, lhs, function()
      submit(function(fn) fn() end)
    end, { buffer = buf, desc = "Save" })
  end
  return buf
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
  local tangent = c.kind == "tangent"
  local hl = not open and "Comment" or tangent and "DiagnosticInfo" or "DiagnosticWarn"
  for row = s, e do
    pcall(api.nvim_buf_set_extmark, buf, ns, row, 0, {
      sign_text = row == s and (tangent and "?" or open and "◆" or "◇") or "│",
      sign_hl_group = hl,
      priority = 20,
    })
  end
  local tag = ""
  local last = c.replies and c.replies[#c.replies]
  if not open then
    tag = "[" .. (c.status or "?") .. "] "
  elseif M.is_finding(c) then
    tag = "[agent found] "
  elseif last and last.by == "agent" then
    tag = "[agent replied] "
  end
  pcall(api.nvim_buf_set_extmark, buf, ns, s, 0, {
    virt_text = { { "  " .. tag .. first_line(c.body), hl } },
    virt_text_pos = "eol",
    hl_mode = "combine",
  })
end

local heads = {} ---@type table<string, { at: integer, sha?: string }> by worktree

-- The commit checked out in a worktree. Kept for a moment: a redraw asks often.
local function head_of(top)
  local last = heads[top]
  if not last or vim.uv.now() - last.at > 500 then
    local out = git({ "rev-parse", "HEAD" }, { cwd = top })
    last = { at = vim.uv.now(), sha = out and vim.trim(out) }
    heads[top] = last
  end
  return last.sha
end

-- Does comment c belong to the revision/file shown at loc? WORKTREE and INDEX
-- are per worktree, so those also need the same worktree. An agent's finding is on a
-- commit, and belongs to the files of a worktree that is at that commit too.
local function matches(c, loc)
  if c.path ~= loc.path then
    return false
  elseif c.rev ~= loc.rev then
    return c.author == "agent" and c.side == "new" and loc.rev == "WORKTREE" and head_of(loc.top) == c.rev
  end
  if (c.rev == "WORKTREE" or c.rev == "INDEX") and c.repo then
    return c.repo == loc.top
  end
  return true
end

--- An agent's finding that the user has neither approved, answered nor closed.
function M.is_finding(c)
  return c.author == "agent" and c.status == "open" and c.state ~= "approved"
    and not vim.iter(c.replies or {}):any(function(r) return r.by == "user" end)
end

--- Posted on the PR, and nothing was said or edited since (review.py has the same).
function M.is_posted(c)
  local p = c.posted
  return p ~= nil and p.body == c.body and p.replies == #(c.replies or {})
end

--- Findings are not shown while this is set.
M.hide_findings = false

local function is_hidden(c)
  return M.hide_findings and M.is_finding(c)
end

--- Redraw signs for every window in the current tabpage, and the panel.
function M.refresh()
  for _, winid in ipairs(api.nvim_tabpage_list_wins(0)) do
    local ok, loc = pcall(locate, winid)
    if ok and loc and api.nvim_buf_is_valid(loc.buf) then
      api.nvim_buf_clear_namespace(loc.buf, ns, 0, -1)
      local store = store_for(loc.top)
      if store then
        local lines
        for _, c in ipairs(load(store)) do
          if not is_hidden(c) and matches(c, loc) then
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

-- Calls fn(comment, store, top) for the comment under the cursor (asks if several),
-- or in the panel for the one that it shows.
local function with_comment_at_cursor(fn)
  local item = require("agent_review_panel").focused()
  if item then
    fn(item.c, item.store, item.top)
    return
  end
  local loc, store = current_loc()
  if not loc then
    return
  end
  local line = api.nvim_win_get_cursor(0)[1]
  local lines = api.nvim_buf_get_lines(loc.buf, 0, -1, false)
  local hits = {}
  for _, c in ipairs(load(store)) do
    if not is_hidden(c) and matches(c, loc) then
      local first, last = anchor(lines, c)
      if line >= first and line <= last then
        table.insert(hits, c)
      end
    end
  end
  if #hits == 0 then
    vim.notify("review: no comment on this line")
  elseif #hits == 1 then
    fn(hits[1], store, loc.top)
  else
    vim.ui.select(hits, {
      prompt = "Comment",
      format_item = function(c)
        return string.format("%s [%s] %s", c.id, c.status, first_line(c.body))
      end,
    }, function(c)
      if c then
        fn(c, store, loc.top)
      end
    end)
  end
end

-- actions ----------------------------------------------------------------------

local function is_approved(c)
  return c.state == "approved"
end

local function is_tangent(c)
  return c.kind == "tangent"
end

-- What a comment is on, for people.
local function where(c)
  if c.scope then
    return c.scope == "stack" and "the whole stack" or "PR " .. c.branch
  elseif not c.path then
    return "no code" -- a tangent
  end
  return string.format("%s:%d", c.path, c.line_start or 1)
end

local function save_new(store, c, title)
  change(store, "add", c.id, { comment = c })
  vim.notify(string.format("review: %s saved (%s)", c.id, title))
  M.refresh()
  return c, store
end

-- Captures lines s..e of the current window now. Returns save(body, extra),
-- which stores a comment on them, and a title.
local function capture(s, e)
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
  local branch
  if head == "HEAD" then
    head = head_sha
    local out = git({ "for-each-ref", "--points-at", "HEAD", "--format=%(refname:short)", "refs/heads" }, { cwd = loc.top })
    branch = out and out:match("[^\n]+")
  end
  -- the old side of a stacked PR is the commit of the PR below, so that comes last
  local shown = loc.side == "old" and { loc.other_rev, head_sha, loc.rev } or { loc.rev, head_sha }
  local pr = pr_for(store, nil, shown)
  branch = pr and pr.branch or branch
  local title = string.format("%s %s:%d-%d", short(loc.rev), loc.path, s, e)
  return function(body, extra)
    local c = vim.tbl_extend("error", {
      id = new_id(extra and extra.kind == "tangent" and "t" or "r"),
      status = "open",
      created = now(),
      repo = loc.top,
      head = head,
      branch = branch,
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
      commits = #commits > 0 and commits or nil, -- an empty Lua table would be {} in JSON
      body = body,
      pr = pr,
    }, extra or {})
    return save_new(store, c, title)
  end, title
end

--- Write a comment on lines s..e (1-based, inclusive) of the current window, in
--- the panel. It is approved unless the user switches it to live there.
function M.add(s, e)
  local panel = require("agent_review_panel")
  local loc = locate()
  if loc and panel.resume_comment(loc, s, e) then
    return
  end
  local save_comment, title = capture(s, e)
  if loc and save_comment then
    panel.comment(vim.tbl_extend("force", loc, { line_start = s, line_end = e }), title, function(body, state)
      local c, store = save_comment(body, { state = state })
      if talk.is_live(c) then
        talk.send(c, store)
      end
      return c, store
    end)
  end
end

-- The PRs that a comment can be on: those with an open diff, in the order of the
-- tabs, else the stack below HEAD. Also the repository. `top` is the PR's worktree.
---@return { name: string, sha: string, top: string, here?: boolean }[] branches, string? top
local function pr_branches()
  local tab, lists = api.nvim_get_current_tabpage(), {}
  for _, l in ipairs(require("agent_review_read").lists(require("agent_review_diff").views())) do
    table.insert(lists, l)
  end
  local current = vim.iter(lists):find(function(l) return l.view.tabpage == tab end) or lists[1]
  if current then
    local out = {}
    for _, l in ipairs(lists) do
      if l.store == current.store then
        table.insert(out, { name = l.name, sha = l.head, top = l.top, here = l.view.tabpage == tab })
      end
    end
    return out, current.top
  end
  local loc = locate()
  local top = loc and loc.top or toplevel_for(vim.fn.getcwd())
  local stack = require("diffview_stack")
  local base = top and stack.default_base(top)
  local branches = base and stack.branches(top, base, "HEAD") or {}
  for _, b in ipairs(branches) do
    b.top = top
  end
  return branches, top
end

-- Write a comment on one PR (branches has one) or on the stack, in the panel.
local function add_general(scope, branches)
  local tip = branches[#branches]
  local top = tip.top
  local names = vim.tbl_map(function(b) return b.name end, branches)
  local fields = {
    scope = scope,
    branch = tip.name,
    branches = scope == "stack" and names or nil,
    repo = top,
    head_sha = full_sha(tip.sha, top),
    pr = pr_for(store_for(top), tip.name),
  }
  local title = where(fields)
  require("agent_review_panel").comment({ top = top, side = scope }, title, function(body, state)
    local c, store = save_new(store_for(top),
      vim.tbl_extend("error", fields, { id = new_id(), status = "open", state = state, created = now(), body = body }), title)
    if talk.is_live(c) then
      talk.send(c, store)
    end
    return c, store
  end)
end

--- Comment on something else than the code at the cursor: a PR, the whole stack, or
--- an open thread, to which it adds a reply. `what` is "stack", a branch or a
--- comment's id; without it, asks.
function M.about(what)
  local branches, top = pr_branches()
  local store = top and store_for(top)
  if not store then
    vim.notify("review: not in a git repository", vim.log.levels.WARN)
    return
  end
  local choices = {}
  for _, b in ipairs(branches) do
    table.insert(choices, b.here and 1 or #choices + 1, {
      name = b.name,
      text = (b.here and "This PR: " or "PR: ") .. b.name,
      run = function() add_general("branch", { b }) end,
    })
  end
  if #branches > 0 then
    table.insert(choices, math.min(2, #choices + 1), {
      name = "stack",
      text = string.format("The whole stack (%d PR%s)", #branches, #branches == 1 and "" or "s"),
      run = function() add_general("stack", branches) end,
    })
  end
  for _, c in ipairs(load(store)) do
    if c.status == "open" and not is_hidden(c) then
      table.insert(choices, {
        name = c.id,
        text = string.format("Thread %s, %s: %s", c.id, where(c), first_line(c.body)),
        run = function() require("agent_review_panel").reply({ c = c, store = store, top = top }) end,
      })
    end
  end
  if what and what ~= "" then
    local choice = vim.iter(choices):find(function(c) return c.name == what end)
    if choice then
      choice.run()
    else
      vim.notify("review: no PR or open comment " .. what, vim.log.levels.WARN)
    end
    return
  elseif #choices == 0 then
    vim.notify("review: no PR branches or open comments here", vim.log.levels.WARN)
    return
  end
  vim.ui.select(choices, { prompt = "Comment on", format_item = function(c) return c.text end }, function(choice)
    if choice then
      choice.run()
    end
  end)
end

-- Returns save(body, extra) and a title, as capture does, for a tangent that is not
-- on code.
local function capture_nothing()
  local _, top = pr_branches()
  local store = top and store_for(top)
  if not store then
    vim.notify("review: not in a git repository", vim.log.levels.WARN)
    return
  end
  local head_sha = full_sha("HEAD", top)
  return function(body, extra)
    return save_new(store, vim.tbl_extend("error", {
      id = new_id("t"), status = "open", created = now(), repo = top, head_sha = head_sha, body = body,
    }, extra), "no code")
  end, "no code", top
end

--- Ask the live agent something on the side, such as where a thing is defined. Lines
--- s..e of the current window go along, if it shows code of a repository. Without a
--- question, opens the writing split for it.
function M.ask(s, e, question)
  if not talk.is_available() then
    vim.notify("review: questions are answered by the live agent, which is off or has no `claude` to run",
      vim.log.levels.WARN)
    return
  end
  local panel = require("agent_review_panel")
  local written = question and vim.trim(question) ~= ""
  local loc = locate()
  if loc and not written and panel.resume_comment(loc, s, e, true) then
    return
  end
  local save_tangent, title, top
  if loc then
    save_tangent, title = capture(s, e)
  else
    save_tangent, title, top = capture_nothing()
  end
  if not save_tangent then
    return
  end
  local function save(body)
    local c, store = save_tangent(body, { kind = "tangent", state = "live" })
    talk.send(c, store)
    return c, store
  end
  if written then
    local c, store = save(vim.trim(question))
    panel.show_comment({ c = c, store = store, top = c.repo })
    return
  end
  local at = loc and vim.tbl_extend("force", loc, { line_start = s, line_end = e }) or { top = top, side = "none" }
  panel.comment(at, title, save, true)
end

-- What the record of a tangent says about the code it was asked at.
local CODE_FIELDS = { "repo", "head", "branch", "head_sha", "rev", "side", "other_rev", "path", "other_path",
  "line_start", "line_end", "code", "context", "commits", "pr" }

--- Write a review comment on the code where a tangent was asked.
---@param item AgentReviewItem
local function comment_from(item)
  local t = item.c
  if not t.path then
    vim.notify("review: " .. t.id .. " was not asked at code; :ReviewAbout comments on a PR or the stack")
    return
  end
  local at = { top = t.repo, path = t.path, rev = t.rev, side = t.side, line_start = t.line_start, line_end = t.line_end }
  local title = where(t) .. ", from " .. t.id
  require("agent_review_panel").comment(at, title, function(body, state)
    local c = { id = new_id(), status = "open", state = state, created = now(), body = body, from = t.id }
    for _, name in ipairs(CODE_FIELDS) do
      c[name] = t[name]
    end
    local _, store = save_new(item.store, c, title)
    if talk.is_live(c) then
      talk.send(c, store)
    end
    return c, store
  end)
end

-- Menu of TAGS at the cursor; one key picks. Calls fn(tag) once it is closed.
local function pick_tag(fn)
  local lines, width = {}, 0
  for _, t in ipairs(TAGS) do
    table.insert(lines, string.format(" %s  %s ", t.key, t.body))
    width = math.max(width, #lines[#lines])
  end
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local win = api.nvim_open_win(buf, true, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = #lines,
    border = "rounded",
    style = "minimal",
    title = " Tag ",
    footer = " q cancel ",
  })
  vim.wo[win].cursorline = true
  local function close()
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  local function map(lhs, desc, tag)
    vim.keymap.set("n", lhs, function()
      local t = tag and tag()
      close()
      if t then
        fn(t)
      end
    end, { buffer = buf, nowait = true, desc = desc })
  end
  for i, t in ipairs(TAGS) do
    api.nvim_buf_set_extmark(buf, ns, i - 1, 1, { end_col = 2, hl_group = "Special" })
    map(t.key, t.body, function() return t end)
  end
  map("<CR>", "Choose", function() return TAGS[api.nvim_win_get_cursor(win)[1]] end)
  map("q", "Cancel")
  map("<Esc>", "Cancel")
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = function() vim.schedule(close) end })
end

--- Tag lines s..e: saved at once, then answered in the panel by the live agent,
--- if there is one. The cursor stays in the code. Without a name, asks.
function M.tag(s, e, name)
  local save_comment = capture(s, e)
  if not save_comment then
    return
  end
  local function save_tag(t)
    local c, store = save_comment(t.body, { tag = t.name, stage = "tagged", state = "live" })
    if talk.is_live(c) then
      talk.send(c, store)
      require("agent_review_panel").show_comment({ c = c, store = store, top = c.repo })
    end
  end
  if not name or name == "" then
    pick_tag(save_tag)
    return
  end
  for _, t in ipairs(TAGS) do
    if t.name == name then
      save_tag(t)
      return
    end
  end
  vim.notify("review: no tag " .. name, vim.log.levels.WARN)
end

function M.edit()
  with_comment_at_cursor(function(c, store, top)
    require("agent_review_panel").edit({ c = c, store = store, top = top }, function(body, state)
      local saved = change(store, "edit", c.id, { set = { body = body, stage = vim.NIL, state = state } })
      if saved and talk.is_live(saved) and (body ~= vim.trim(c.body or "") or is_approved(c)) then
        talk.send(saved, store)
      end
      M.refresh()
      return saved
    end)
  end)
end

-- state: as chosen while writing the reply
local function add_reply(c, store, body, state)
  local saved = change(store, "reply", c.id, {
    reply = { by = "user", body = body, at = now() },
    set = { status = "open", stage = vim.NIL, state = state },
  })
  if saved and talk.is_live(saved) then
    talk.send(saved, store)
  end
  M.refresh()
  return saved
end

-- from the live conversation
local function add_agent_reply(c, store, body)
  for _, current in ipairs(load(store)) do
    if current.id == c.id and is_approved(current) then
      return -- while the agent was answering: what was approved is the thread without this
    end
  end
  local found
  if is_tangent(c) then
    body, found = places.from_answer(body, c)
  end
  change(store, "reply", c.id,
    { by = "agent", reply = { by = "agent", body = body, at = now(), live = true, places = found } })
  M.refresh()
end

local function toggle(c, store)
  -- what the user saw decides, even if the agent has changed it since
  local closing = c.status == "open"
  change(store, closing and "resolve" or "reopen", c.id, { set = { status = closing and "resolved" or "open" } })
  M.refresh()
end

-- Switch an open comment between approved and live.
local function toggle_approved(c, store)
  if is_tangent(c) then
    vim.notify("review: " .. c.id .. " is a question, so there is nothing to approve; c makes a comment of it")
    return
  end
  if c.status ~= "open" then
    vim.notify("review: " .. c.id .. " is closed; reply to it to reopen it")
    return
  end
  local approve = not is_approved(c)
  local saved = change(store, approve and "approve" or "discuss", c.id,
    { set = { state = approve and "approved" or "live", stage = approve and vim.NIL or nil } })
  if approve then
    talk.cancel(c.id)
  elseif saved and talk.is_live(saved) then
    local last = saved.replies and saved.replies[#saved.replies]
    if last and last.by == "user" or not last and saved.author ~= "agent" then
      talk.send(saved, store)
    end
  end
  M.refresh()
end

--- Reply to a comment (e.g. answering an agent's question), in the panel;
--- reopens it.
function M.reply()
  with_comment_at_cursor(function(c, store, top)
    require("agent_review_panel").reply({ c = c, store = store, top = top })
  end)
end

function M.toggle_resolved()
  with_comment_at_cursor(toggle)
end

function M.delete()
  with_comment_at_cursor(function(c, store)
    if vim.fn.confirm("Delete review comment " .. c.id .. "?", "&Yes\n&No", 2) == 1 then
      change(store, "delete", c.id)
      M.refresh()
    end
  end)
end

-- The whole comment thread as markdown, the line its last reply starts on, and the
-- place that each line is about, if any.
---@return string[], integer?, table<integer, table>
local function thread_lines(c)
  local state = c.status ~= "open" and c.status or is_tangent(c) and "question" or is_approved(c) and "approved" or "live"
  local on = (c.scope or not c.path) and where(c) or string.format("%s %s:%d-%d", short(c.rev), c.path, c.line_start, c.line_end)
  local lines = { string.format("**%s** · %s · %s", c.id, state, on) .. (c.author == "agent" and " · found by an agent" or "") }
  if c.pr then
    table.insert(lines, string.format("on #%s of %s: %s", c.pr.number, c.pr.author, c.pr.title))
  end
  if c.branches then
    table.insert(lines, "PRs: " .. table.concat(c.branches, ", "))
  end
  if c.tag then
    table.insert(lines, "tag: " .. c.tag .. (c.stage == "tagged" and " (not discussed yet)" or ""))
  end
  if c.context then
    table.insert(lines, "in `" .. c.context .. "`")
  end
  if c.commits and #c.commits > 0 then
    table.insert(lines, "commits: " .. table.concat(vim.tbl_map(short, c.commits), ", "))
  end
  table.insert(lines, "")
  vim.list_extend(lines, vim.split(c.body or "", "\n"))
  local last, place_at, numbered = nil, {}, places.latest(c)
  for _, r in ipairs(c.replies or {}) do
    table.insert(lines, "")
    last = #lines + 1
    table.insert(lines, string.format("**%s** (%s)%s:", r.by or "?", r.at or "", r.commit and (" fixed in " .. short(r.commit)) or ""))
    vim.list_extend(lines, vim.split(r.body or "", "\n"))
    for i, p in ipairs(r.places or {}) do
      table.insert(lines, (r.places == numbered and i <= 9 and i .. ". " or "-  ") .. places.describe(p))
      place_at[#lines] = p
    end
  end
  return lines, last, place_at
end

function M.show()
  with_comment_at_cursor(function(c)
    vim.lsp.util.open_floating_preview((thread_lines(c)), "markdown", { border = "rounded", focus_id = "agent_review", max_width = 100 })
  end)
end

-- for agent_review_panel.lua
M._core = {
  dotfiles = DOTFILES,
  git = git,
  load = load,
  fingerprint = fingerprint,
  store_for = store_for,
  toplevel_for = toplevel_for,
  locate = locate,
  rev_id = rev_id,
  matches = matches,
  anchor = anchor,
  first_line = first_line,
  where = where,
  thread_lines = thread_lines,
  add_reply = add_reply,
  add_agent_reply = add_agent_reply,
  input_buffer = input_buffer,
  toggle = toggle,
  is_approved = is_approved,
  toggle_approved = toggle_approved,
  is_tangent = is_tangent,
  is_hidden = is_hidden,
  comment_from = comment_from,
}

-- setup ------------------------------------------------------------------------

---@param opts? { live?: boolean } live = false: tags are saved without a conversation
function M.setup(opts)
  talk.setup(opts or {})
  local panel = require("agent_review_panel")
  local cmd = api.nvim_create_user_command
  cmd("ReviewComment", function(o) M.add(o.line1, o.line2) end, { range = true, desc = "Add review comment" })
  cmd("ReviewTag", function(o) M.tag(o.line1, o.line2, o.args) end, {
    range = true,
    nargs = "?",
    complete = function(lead)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, vim.tbl_map(function(t) return t.name end, TAGS))
    end,
    desc = "Tag lines, e.g. as too complex (menu without an argument)",
  })
  cmd("ReviewAsk", function(o) M.ask(o.line1, o.line2, o.args) end, {
    range = true,
    nargs = "*",
    desc = "Ask the agent a question on the side, e.g. where something is defined",
  })
  cmd("ReviewBack", panel.back, { desc = "Go back to where you were before jumping to a place in an answer" })
  cmd("ReviewAbout", function(o) M.about(o.args) end, {
    nargs = "?",
    complete = function(lead)
      local names = vim.tbl_map(function(b) return b.name end, (pr_branches()))
      vim.list_extend(names, { "stack" })
      vim.list_extend(names, panel.complete(""))
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, names)
    end,
    desc = "Comment on a PR, the whole stack or a thread (menu without an argument)",
  })
  cmd("ReviewEdit", M.edit, { desc = "Edit review comment under cursor" })
  cmd("ReviewReply", M.reply, { desc = "Reply to review comment under cursor (reopens it)" })
  cmd("ReviewToggle", M.toggle_resolved, { desc = "Toggle resolved on review comment under cursor" })
  cmd("ReviewDelete", M.delete, { desc = "Delete review comment under cursor" })
  cmd("ReviewShow", M.show, { desc = "Show review comment thread under cursor" })
  cmd("ReviewList", function(o) panel.open(o.bang) end, { bang = true, desc = "Panel of open (! = all) review comments" })
  cmd("ReviewRead", panel.open_stops, { desc = "Panel of what to read, in the agent's order" })
  cmd("ReviewGo", function(o) panel.go(o.args) end, {
    nargs = 1,
    complete = panel.complete,
    desc = "Jump to a review comment by id, in its diff",
  })

  local map = vim.keymap.set
  map("n", "<leader>rc", "<Cmd>ReviewComment<CR>", { desc = "Review: comment on line" })
  map("x", "<leader>rc", ":ReviewComment<CR>", { desc = "Review: comment on selection" })
  map("n", "<leader>ra", M.about, { desc = "Review: comment on a PR, the stack or a thread" })
  map("n", "<leader>rq", "<Cmd>ReviewAsk<CR>", { desc = "Review: ask a question on the side" })
  map("x", "<leader>rq", ":ReviewAsk<CR>", { desc = "Review: ask about selection" })
  map("n", "<leader>rb", panel.back, { desc = "Review: back from a place in an answer" })
  map("n", "<leader>re", M.edit, { desc = "Review: edit comment" })
  map("n", "<leader>rr", M.reply, { desc = "Review: reply (reopens)" })
  map("n", "<leader>rt", "<Cmd>ReviewTag<CR>", { desc = "Review: tag line" })
  map("x", "<leader>rt", ":ReviewTag<CR>", { desc = "Review: tag selection" })
  map("n", "<leader>rx", M.toggle_resolved, { desc = "Review: toggle resolved" })
  map("n", "<leader>rd", M.delete, { desc = "Review: delete comment" })
  map("n", "<leader>rs", M.show, { desc = "Review: show thread" })
  map("n", "<leader>rl", function() panel.open(false) end, { desc = "Review: panel of open comments" })
  map("n", "<leader>rL", function() panel.open(true) end, { desc = "Review: panel of all comments" })
  map("n", "<leader>ro", panel.open_stops, { desc = "Review: reading order" })
  map("n", "]s", function() panel.step(1) end, { desc = "Review: next stop of the reading list" })
  map("n", "[s", function() panel.step(-1) end, { desc = "Review: previous stop of the reading list" })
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
  api.nvim_create_autocmd("WinLeave", { group = group, callback = panel.left_window })
  local follow = function() vim.schedule(panel.follow) end
  api.nvim_create_autocmd("TabEnter", { group = group, callback = follow })
  api.nvim_create_autocmd("User", { group = group, pattern = "DiffviewDiffBufWinEnter", callback = follow }) -- a new tab
  -- FocusGained: pick up comments the agent resolved/replied to meanwhile
  api.nvim_create_autocmd({ "BufWinEnter", "FocusGained" }, { group = group, callback = refresh })
end

return M
