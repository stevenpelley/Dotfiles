-- The review comments panel (:ReviewList, <leader>rl) and :ReviewGo <id>.
--
-- Two windows along the bottom of the tab: the comments on the left, those
-- waiting for your answer first, and the thread of the selected one on the
-- right. Jumping to a comment finds the open diffview tab and file that show
-- it, moves there, and takes the panel along. While the panel is open the
-- comment files are polled, so the agent's replies appear by themselves.
--
-- Comments are the ones recorded by agent_review.lua, for the repositories of
-- the open diffview tabs, the file the panel was opened from, and the cwd.

local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("agent_review_panel")

local HEIGHT = 14
local POLL_MS = 1000 -- polled, not watched: works when another machine writes the files
local OPEN_TIMEOUT_MS = 10000

local function core()
  return require("agent_review")._core
end

---@class AgentReviewItem
---@field c table the comment
---@field store string
---@field top string a worktree of its repository
---@field target? AgentReviewTarget

---@class AgentReviewTarget
---@field view table diffview view
---@field entry table diffview FileEntry
---@field symbol string which window of the layout: "a" (old) | "b" (new)
---@field score integer
---@field order integer position in reading order

local state = {
  list_buf = nil, ---@type integer?
  thread_buf = nil, ---@type integer?
  all = false,
  top = nil, ---@type string? repository the panel was opened from
  cur = nil, ---@type string? id of the selected comment
  items = {}, ---@type table<string, AgentReviewItem> every comment, by id
  rows = {}, ---@type table<integer, AgentReviewItem> list line -> comment
  polled = {}, ---@type table<string, string> directory -> fingerprint of what is shown
  timer = nil, ---@type uv.uv_timer_t?
  jump = 0, -- counts jumps, so a newer one cancels a slower older one
}

-- comments and where they are shown -------------------------------------------

local function views()
  local ok, lib = pcall(require, "diffview.lib")
  local out = {}
  for _, v in ipairs(ok and lib.views or {}) do
    if v.tabpage and api.nvim_tabpage_is_valid(v.tabpage) and v.adapter then
      table.insert(out, v)
    end
  end
  table.sort(out, function(a, b)
    return api.nvim_tabpage_get_number(a.tabpage) < api.nvim_tabpage_get_number(b.tabpage)
  end)
  return out
end

local function entries(view)
  if view.files and view.files.iter then
    local out = {}
    for _, entry in view.files:iter() do
      table.insert(out, entry)
    end
    return out
  elseif view.panel and view.panel.list_files then
    return view.panel:list_files() -- file history
  end
  return {}
end

-- Which window of the layout a file is for. file.symbol says so too, but only once
-- the file has been opened.
local function symbol_of(layout, file)
  for _, symbol in ipairs({ "a", "b", "c", "d" }) do
    if layout[symbol] and layout[symbol].file == file then
      return symbol
    end
  end
end

-- Every file shown by an open diffview tab, in reading order, by path.
local function shown_files()
  local by_path, order = {}, 0
  for _, view in ipairs(views()) do
    local top = view.adapter.ctx.toplevel
    for _, entry in ipairs(entries(view)) do
      order = order + 1
      for _, file in ipairs(entry.layout:files()) do
        if file.rev and not file.nulled then
          local symbol = symbol_of(entry.layout, file)
          by_path[file.path] = by_path[file.path] or {}
          table.insert(by_path[file.path], {
            view = view,
            entry = entry,
            symbol = symbol,
            side = symbol == "a" and "old" or "new",
            top = top,
            path = file.path,
            rev = core().rev_id(file.rev, top),
            order = order,
          })
        end
      end
    end
  end
  return by_path
end

local function file_lines(f)
  local text
  if f.rev == "WORKTREE" then
    local fd = io.open(f.top .. "/" .. f.path, "r")
    text = fd and fd:read("*a")
    if fd then
      fd:close()
    end
  else
    text = core().git({ "show", (f.rev == "INDEX" and "" or f.rev) .. ":" .. f.path }, { cwd = f.top })
  end
  return text and vim.split(text, "\r?\n") or {}
end

local SCORE_EXACT = 3 -- this and above: the revision that was reviewed

-- The best open diff for comment c: the reviewed revision if a tab shows it,
-- else the same file in another revision (the stack has moved on). With
-- check_code, one that still contains the commented code wins among those, and a
-- working tree only counts as the reviewed revision while it does: it may have
-- another branch checked out by now.
---@return AgentReviewTarget?
local function target_for(c, store, shown, check_code)
  local cur = api.nvim_get_current_tabpage()
  local best
  for _, f in ipairs(shown[c.path] or {}) do
    if core().store_for(f.top) == store then
      local same_side = f.side == (c.side or "new")
      local score
      if core().matches(c, f) then
        score = same_side and 4 or SCORE_EXACT
      elseif same_side then
        score = f.top == c.repo and 2 or 1
      end
      if score then
        local t = vim.tbl_extend("force", f, { score = score })
        t.here = f.view.tabpage == cur
        local fixed = score >= SCORE_EXACT and c.rev:match("^%x+$") -- a commit
        if check_code and not fixed then
          local _, _, how = core().anchor(file_lines(f), c)
          t.has_code = how ~= "gone"
          if score >= SCORE_EXACT and not t.has_code then
            score = 2
            t.score = score
          end
        end
        local better = not best
        if best then
          local exact, best_exact = score >= SCORE_EXACT, best.score >= SCORE_EXACT
          if exact ~= best_exact then
            better = exact
          elseif not exact and t.has_code ~= best.has_code then
            better = t.has_code == true
          elseif score ~= best.score then
            better = score > best.score
          elseif t.here ~= best.here then
            better = t.here
          else
            -- the newest tab: re-running :DiffviewStack leaves the old ones open
            better = t.view ~= best.view
          end
        end
        if better then
          best = t
        end
      end
    end
  end
  return best
end

-- The comments of all repositories concerned, and what to poll for changes to them.
---@return AgentReviewItem[], table<string, string>
local function collect()
  local tops = {}
  for _, view in ipairs(views()) do
    table.insert(tops, view.adapter.ctx.toplevel)
  end
  local loc = core().locate()
  table.insert(tops, loc and loc.top or state.top)
  table.insert(tops, core().toplevel_for(vim.fn.getcwd()))
  local polled, items = {}, {}
  for _, top in ipairs(tops) do
    local store = core().store_for(top)
    if store and not polled[store] then
      polled[store] = core().fingerprint(store) -- before reading them
      for _, c in ipairs(core().load(store)) do
        table.insert(items, { c = c, store = store, top = top })
      end
    end
  end
  return items, polled
end

local GROUPS = { "Waiting for you", "Waiting for the agent", "Closed" }

local function group_of(c)
  if c.status ~= "open" then
    return 3
  end
  local last = c.replies and c.replies[#c.replies]
  return last and last.by == "agent" and 1 or 2
end

-- windows ----------------------------------------------------------------------

local function wins_of(buf, tab)
  return vim.tbl_filter(function(w)
    return api.nvim_win_get_buf(w) == buf and (not tab or api.nvim_win_get_tabpage(w) == tab)
  end, buf and api.nvim_list_wins() or {})
end

local function is_open()
  return #wins_of(state.list_buf) > 0
end

local function stop_polling()
  if state.timer then
    state.timer:close()
    state.timer = nil
  end
end

-- Redraw when a file in one of the directories in state.polled changes.
local function start_polling()
  if state.timer then
    return
  end
  state.timer = assert(vim.uv.new_timer())
  state.timer:start(POLL_MS, POLL_MS, vim.schedule_wrap(function()
    for dir, shown in pairs(state.polled) do
      if core().fingerprint(dir) ~= shown then
        pcall(require("agent_review").refresh)
        return
      end
    end
  end))
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

---@return AgentReviewItem?
local function selected()
  return state.items[state.cur]
end

local function has_row(id)
  for _, item in pairs(state.rows) do
    if item.c.id == id then
      return true
    end
  end
  return false
end

local shown_thread
local function render_thread()
  local item = selected()
  local lines = item and core().thread_lines(item.c) or { "No review comments." }
  local text = table.concat(lines, "\n")
  if text == shown_thread then
    return
  end
  shown_thread = text
  set_lines(state.thread_buf, lines)
  -- the newest reply is what you came for
  for _, w in ipairs(wins_of(state.thread_buf)) do
    local replies = item and item.c.replies or {}
    local last = replies[#replies]
    local from = last and #lines - #vim.split(last.body or "", "\n") or 1
    from = math.max(from, 1)
    api.nvim_win_call(w, function() vim.fn.winrestview({ lnum = from, col = 0, topline = from }) end)
  end
end

-- The rows of the left window: lines, highlights { row, first col, group, end col },
-- and the item of each line.
local function comment_rows(items)
  local shown = shown_files()
  local groups = { {}, {}, {} }
  for _, item in ipairs(items) do
    item.target = target_for(item.c, item.store, shown, false)
    local g = group_of(item.c)
    if g < 3 or state.all then
      table.insert(groups[g], item)
    end
  end

  local lines, marks, rows = {}, {}, {}
  for g, group in ipairs(groups) do
    table.sort(group, function(a, b)
      local oa = a.target and a.target.order or math.huge
      local ob = b.target and b.target.order or math.huge
      if oa ~= ob then
        return oa < ob
      elseif a.c.path ~= b.c.path then
        return a.c.path < b.c.path
      elseif a.c.line_start ~= b.c.line_start then
        return a.c.line_start < b.c.line_start
      end
      return a.c.id < b.c.id
    end)
    if #group > 0 then
      table.insert(lines, string.format("%s (%d)", GROUPS[g], #group))
      table.insert(marks, { #lines - 1, 0, "Title" })
      for _, item in ipairs(group) do
        local c = item.c
        local prefix = string.format("  %s %s:%d", c.id, c.path, c.line_start or 1)
        local note = item.target and "" or " (not in an open diff)"
        table.insert(lines, prefix .. note .. "  " .. core().first_line(c.body))
        table.insert(marks, { #lines - 1, 0, g == 3 and "Comment" or "Directory", #prefix })
        if note ~= "" then
          table.insert(marks, { #lines - 1, #prefix, "Comment", #prefix + #note })
        end
        rows[#lines] = item
      end
    end
  end
  if #lines == 0 then
    lines = { state.all and "No review comments" or "No open review comments (a: show closed)" }
  end
  return lines, marks, rows
end

--- Redraw the panel, if it is open.
function M.render()
  if not is_open() then
    stop_polling()
    return
  end
  local items
  items, state.polled = collect()
  state.items = {}
  for _, item in ipairs(items) do
    state.items[item.c.id] = item
  end
  local lines, marks
  lines, marks, state.rows = comment_rows(items)
  local first
  for i = #lines, 1, -1 do
    first = state.rows[i] and state.rows[i].c.id or first
  end
  state.cur = has_row(state.cur) and state.cur or first

  set_lines(state.list_buf, lines)
  api.nvim_buf_clear_namespace(state.list_buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(state.list_buf, ns, m[1], m[2], { end_col = m[4] or #lines[m[1] + 1], hl_group = m[3] })
  end
  for _, w in ipairs(wins_of(state.list_buf)) do
    for row, item in pairs(state.rows) do
      if item.c.id == state.cur then
        pcall(api.nvim_win_set_cursor, w, { row, 0 })
      end
    end
  end
  render_thread()
  start_polling()
end

-- The buffers of the panel's windows.
local function panel_bufs()
  return { state.list_buf, state.thread_buf }
end

function M.close()
  for _, buf in ipairs(panel_bufs()) do
    for _, w in ipairs(wins_of(buf)) do
      pcall(api.nvim_win_close, w, true)
    end
  end
  stop_polling()
end

local function make_buf(name)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  api.nvim_buf_set_name(buf, "agent-review://" .. name)
  local function map(lhs, desc, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "Review: " .. desc })
  end
  local function on_selected(fn)
    return function()
      local item = selected()
      if item then
        fn(item)
      end
    end
  end
  map("<CR>", "jump to the code", on_selected(function(item) M.jump(item) end))
  map("r", "reply (reopens)", on_selected(function(item) core().reply_to(item.c, item.store) end))
  map("x", "toggle resolved", on_selected(function(item) core().toggle(item.c, item.store) end))
  map("a", "show or hide closed comments", function()
    state.all = not state.all
    M.render()
  end)
  map("q", "close the panel", M.close)
  return buf
end

local function ensure_bufs()
  if not (state.list_buf and api.nvim_buf_is_valid(state.list_buf)) then
    state.list_buf = make_buf("comments")
    api.nvim_create_autocmd("CursorMoved", {
      buffer = state.list_buf,
      callback = function()
        local item = state.rows[api.nvim_win_get_cursor(0)[1]]
        if item and item.c.id ~= state.cur then
          state.cur = item.c.id
          render_thread()
        end
      end,
    })
  end
  if not (state.thread_buf and api.nvim_buf_is_valid(state.thread_buf)) then
    state.thread_buf = make_buf("thread")
    vim.bo[state.thread_buf].filetype = "markdown"
    shown_thread = nil
  end
end

local function set_win_options(win, winbar)
  -- a split made from a diff window inherits its diff mode and scroll binding
  local options = {
    diff = false, scrollbind = false, cursorbind = false, foldenable = false,
    number = false, relativenumber = false, signcolumn = "no", list = false,
    winfixheight = true, winhighlight = "", winbar = winbar,
  }
  for name, value in pairs(options) do
    api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
end

-- Show the panel in the current tab, and only there. The focus stays.
local function show()
  ensure_bufs()
  local tab = api.nvim_get_current_tabpage()
  local list, thread = wins_of(state.list_buf, tab)[1], wins_of(state.thread_buf, tab)[1]
  if not list then
    list = api.nvim_open_win(state.list_buf, false, { split = "below", win = -1, height = HEIGHT })
    set_win_options(list, " Comments%<   <CR> jump · r reply · x resolve · a all · q close")
    vim.wo[list].wrap = false
    vim.wo[list].cursorline = true
  end
  if not thread then
    thread = api.nvim_open_win(state.thread_buf, false, {
      split = "right",
      win = list,
      width = math.floor(vim.o.columns / 2),
    })
    set_win_options(thread, " Thread")
    vim.wo[thread].wrap = true
    vim.wo[thread].linebreak = true
    shown_thread = nil
  end
  for _, buf in ipairs(panel_bufs()) do
    for _, w in ipairs(wins_of(buf)) do
      if api.nvim_win_get_tabpage(w) ~= tab then
        pcall(api.nvim_win_close, w, true)
      end
    end
  end
  return list
end

--- Open the panel in the current tab and focus it. all: closed comments too.
function M.open(all)
  local loc = core().locate()
  state.top = loc and loc.top or state.top
  state.all = all
  local list = show()
  api.nvim_set_current_win(list)
  M.render()
end

-- jumping ----------------------------------------------------------------------

local function put_cursor(win, item)
  local lines = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false)
  local row, _, how = core().anchor(lines, item.c)
  api.nvim_set_current_win(win)
  api.nvim_win_set_cursor(win, { row, 0 })
  vim.cmd("normal! zvzz")
  return row, how
end

local function report(item, how, row)
  local id, warn = item.c.id, vim.log.levels.WARN
  if how == "gone" then
    vim.notify(string.format("review: the code of %s has changed; this is its old line number, %d", id, row), warn)
  elseif how == "ambiguous" then
    vim.notify(string.format("review: the code of %s has moved and is in several places; this is the nearest", id), warn)
  end
end

-- No open diff shows the comment: open the file itself.
local function open_file(item)
  local c = item.c
  local dir = c.repo and vim.fn.isdirectory(c.repo) == 1 and c.repo or item.top
  local path = dir .. "/" .. c.path
  if c.side == "old" or vim.fn.filereadable(path) == 0 then
    vim.notify(string.format("review: %s is not in an open diff, and the working tree doesn't have its code (%s%s)",
      c.id, c.path, c.side == "old" and ", old side" or ""), vim.log.levels.WARN)
    return false
  end
  vim.cmd("tab drop " .. vim.fn.fnameescape(path))
  local row, how = put_cursor(api.nvim_get_current_win(), item)
  vim.notify("review: " .. c.id .. " is not in an open diff; this is the working file")
  report(item, how, row)
  return true
end

-- The window of `target` once diffview has loaded the file into it.
local function loaded_window(target)
  local view = target.view
  if view.cur_entry ~= target.entry or not view.cur_layout then
    return nil
  end
  for _, w in ipairs(view.cur_layout.windows) do
    local f = w.file
    if f and f.symbol == target.symbol and f.path == target.path and f.bufnr
      and w.id and api.nvim_win_is_valid(w.id) and api.nvim_win_get_buf(w.id) == f.bufnr
      and api.nvim_buf_is_loaded(f.bufnr) then
      return w.id
    end
  end
end

--- Go to a comment's code in its diff, and show its thread in the panel.
---@param item AgentReviewItem
function M.jump(item)
  state.jump = state.jump + 1
  local jump = state.jump
  state.cur = item.c.id
  if item.c.status ~= "open" then
    state.all = true -- else the panel could not show it
  end
  local target = target_for(item.c, item.store, shown_files(), true)
  if not target then
    state.top = item.top
    open_file(item)
    show()
    M.render()
    return
  end

  api.nvim_set_current_tabpage(target.view.tabpage)
  if not loaded_window(target) then
    target.view:set_file(target.entry, false, true)
  end
  local started = vim.uv.now()
  local function finish()
    if jump ~= state.jump or not api.nvim_tabpage_is_valid(target.view.tabpage) then
      return
    end
    local win = loaded_window(target)
    if win then
      show()
      M.render()
      local row, how = put_cursor(win, item)
      report(item, how, row)
    elseif vim.uv.now() - started > OPEN_TIMEOUT_MS then
      vim.notify("review: diffview did not open " .. target.path, vim.log.levels.ERROR)
    else
      vim.defer_fn(finish, 10)
    end
  end
  finish()
end

--- :ReviewGo <id>, any unique prefix.
function M.go(id)
  id = vim.trim(id)
  local hits = {}
  for _, item in ipairs((collect())) do
    if item.c.id == id then
      hits = { item }
      break
    elseif vim.startswith(item.c.id, id) then
      table.insert(hits, item)
    end
  end
  if #hits ~= 1 then
    vim.notify(string.format("review: %s comment %s in the open repositories",
      #hits == 0 and "no" or "more than one", id), vim.log.levels.WARN)
    return
  end
  M.jump(hits[1])
end

function M.complete(lead)
  local ids = {}
  for _, item in ipairs((collect())) do
    if vim.startswith(item.c.id, lead) then
      table.insert(ids, item.c.id)
    end
  end
  return ids
end

return M
