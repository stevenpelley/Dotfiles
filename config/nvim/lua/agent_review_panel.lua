-- The review comments panel (:ReviewList, <leader>rl) and :ReviewGo <id>.
--
-- Two windows along the bottom of the tab: the comments on the left, those
-- waiting for your answer first, and the thread of the selected one on the
-- right. Jumping to a comment finds the open diffview tab and file that show
-- it, moves there, and takes the panel along. While the panel is open the
-- comment files are polled, so the agent's replies appear by themselves.
-- Comments and replies are written in a third window under the thread, a normal
-- split, so that you can leave it to look at code and come back.
--
-- Comments are the ones recorded by agent_review.lua, for the repositories of
-- the open diffview tabs, the file the panel was opened from, and the cwd.

local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("agent_review_panel")

local HEIGHT = 14 -- at first; then what the user made it
local MIN_HEIGHT = 5
local RESIZE_STEP = 5
local DRAFT_HEIGHT = 5
local POLL_MS = 1000 -- polled, not watched: works when another machine writes the files
local OPEN_TIMEOUT_MS = 10000

local diffs = require("agent_review_diff")

local function core()
  return require("agent_review")._core
end

---@class AgentReviewItem
---@field c table the comment
---@field store string
---@field top string a worktree of its repository
---@field target? AgentReviewTarget

---@class AgentReviewDraft
---@field buf integer
---@field title string
---@field approved boolean the state the comment gets when this is sent
---@field at? AgentReviewLoc for a new comment: what it is on, with line_start and line_end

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
  height = HEIGHT,
  drafts = {}, ---@type table<string, AgentReviewDraft> unsent text, by what it is for
  draft = nil, ---@type string? key of the draft that is shown
  origin = nil, ---@type integer? window to go back to from the draft
  jump = 0, -- counts jumps, so a newer one cancels a slower older one
}

-- comments ---------------------------------------------------------------------

-- The comments of all repositories concerned, and what to poll for changes to them.
---@return AgentReviewItem[], table<string, string>
local function collect()
  local tops = {}
  for _, view in ipairs(diffs.views()) do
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

local GROUPS = {
  "Waiting for you",
  "The agent is answering",
  "For address-review to answer",
  "Approved: for address-review to change",
  "Closed",
}
local CLOSED = #GROUPS

local function group_of(c)
  if c.status ~= "open" then
    return CLOSED
  elseif core().is_approved(c) then
    return 4
  elseif require("agent_review_talk").status(c.id) then
    return 2
  end
  local last = c.replies and c.replies[#c.replies]
  return last and last.by == "agent" and 1 or 3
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

-- For winbars: the state of a comment, and the key that switches it.
local function state_label(approved)
  return approved and "[approved]  L discuss live" or "[live]  L approve"
end

local shown_thread
local function render_thread()
  local item = selected()
  local lines = item and core().thread_lines(item.c) or { "No review comments." }
  for _, w in ipairs(wins_of(state.thread_buf)) do
    local open = item and item.c.status == "open"
    api.nvim_set_option_value("winbar", " Thread" .. (open and "   " .. state_label(core().is_approved(item.c)) or ""),
      { win = w, scope = "local" })
  end
  local length = #lines
  local status = item and require("agent_review_talk").status(item.c.id)
  if status then
    vim.list_extend(lines, { "", "*" .. status .. "*" })
  end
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
    local from = last and length - #vim.split(last.body or "", "\n") or 1
    from = math.max(from, 1)
    api.nvim_win_call(w, function() vim.fn.winrestview({ lnum = from, col = 0, topline = from }) end)
  end
end

-- The rows of the left window: lines, highlights { row, first col, group, end col },
-- and the item of each line.
local function comment_rows(items)
  local shown = diffs.shown_files()
  local groups = vim.tbl_map(function() return {} end, GROUPS)
  for _, item in ipairs(items) do
    item.target = diffs.target_for(item.c, item.store, shown, false)
    local g = group_of(item.c)
    if g < CLOSED or state.all then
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
        table.insert(marks, { #lines - 1, 0, g == CLOSED and "Comment" or "Directory", #prefix })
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

-- An unsent draft, unless it was discarded, e.g. with :bw!.
---@return AgentReviewDraft?
local function draft_of(key)
  local draft = state.drafts[key]
  if draft and not api.nvim_buf_is_loaded(draft.buf) then
    state.drafts[key] = nil
    return nil
  end
  return draft
end

-- The buffers of the panel's windows: list, thread, and the draft if shown.
local function panel_bufs()
  local bufs = { state.list_buf, state.thread_buf }
  local draft = draft_of(state.draft)
  table.insert(bufs, draft and draft.buf)
  return bufs
end

-- Remember the height, also if it was changed with <C-w> commands.
local function save_height()
  local list = wins_of(state.list_buf)[1]
  if list then
    state.height = math.max(api.nvim_win_get_height(list), MIN_HEIGHT)
  end
end

local function resize(by)
  local list = wins_of(state.list_buf, api.nvim_get_current_tabpage())[1]
  if list then
    api.nvim_win_set_height(list, math.max(api.nvim_win_get_height(list) + by, MIN_HEIGHT))
    save_height()
  end
end

--- Close the panel. Drafts are kept: the key that began one shows it again.
function M.close()
  save_height()
  local bufs = panel_bufs()
  state.draft = nil
  for _, buf in ipairs(bufs) do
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
  map("r", "reply (reopens)", on_selected(function(item) M.reply(item) end))
  map("L", "discuss live or approve", on_selected(function(item) core().toggle_approved(item.c, item.store) end))
  map("x", "toggle resolved", on_selected(function(item) core().toggle(item.c, item.store) end))
  map("a", "show or hide closed comments", function()
    state.all = not state.all
    M.render()
  end)
  map("+", "enlarge the panel", function() resize(RESIZE_STEP) end)
  map("-", "shrink the panel", function() resize(-RESIZE_STEP) end)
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

local function draft_bar(draft)
  return " " .. draft.title:gsub("%%", "%%%%") .. "   " .. state_label(draft.approved)
    .. " · <C-s> or :w send · q hide, keeping the text"
end

-- Show the panel in the current tab, and only there. The focus stays.
local function show()
  ensure_bufs()
  local tab = api.nvim_get_current_tabpage()
  local list, thread = wins_of(state.list_buf, tab)[1], wins_of(state.thread_buf, tab)[1]
  save_height()
  if not list then
    list = api.nvim_open_win(state.list_buf, false, { split = "below", win = -1, height = state.height })
    set_win_options(list, " Comments%<   <CR> jump · r reply · L live/approve · x resolve · a all · +/- size · q close")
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
  local draft = draft_of(state.draft)
  local input = draft and wins_of(draft.buf, tab)[1]
  if draft and not input then
    input = api.nvim_open_win(draft.buf, false, { split = "below", win = thread, height = DRAFT_HEIGHT })
    set_win_options(input, "")
    vim.wo[input].wrap = true
    vim.wo[input].linebreak = true
    api.nvim_win_set_height(list, state.height) -- the split made the whole panel taller
    api.nvim_win_set_height(input, DRAFT_HEIGHT)
  end
  if draft then
    api.nvim_set_option_value("winbar", draft_bar(draft), { win = input, scope = "local" })
  end
  for _, buf in ipairs(panel_bufs()) do
    for _, w in ipairs(wins_of(buf)) do
      if api.nvim_win_get_tabpage(w) ~= tab then
        pcall(api.nvim_win_close, w, true)
      end
    end
  end
  return list, input
end

--- Show a comment's thread, leaving the focus where it is.
---@param item AgentReviewItem
function M.show_comment(item)
  state.cur, state.top = item.c.id, item.top
  show()
  M.render()
end

-- Write text in a split under the thread. Until it is sent it is kept, also while
-- another draft is shown instead. key says what it is for: the draft with that key
-- is shown again. Otherwise there is a new one, with the text `initial`, and
-- submit(text, state) saves it as described at input_buffer. approved: the state
-- to begin with, which the user can switch.
local function write(key, title, approved, initial, submit, at)
  local from = api.nvim_get_current_buf()
  if not vim.iter(pairs(state.drafts)):any(function(_, d) return d.buf == from end) then
    state.origin = api.nvim_get_current_win()
  end
  local shown = draft_of(state.draft)
  if shown and state.draft ~= key then
    for _, w in ipairs(wins_of(shown.buf)) do
      pcall(api.nvim_win_close, w, true)
    end
  end
  if not draft_of(key) then
    local buf, draft
    local function hide()
      state.draft = nil
      for _, w in ipairs(wins_of(buf)) do
        pcall(api.nvim_win_close, w, true)
      end
      local origin = state.origin
      if origin and api.nvim_win_is_valid(origin)
        and api.nvim_win_get_tabpage(origin) == api.nvim_get_current_tabpage() then
        api.nvim_set_current_win(origin)
      end
    end
    buf = core().input_buffer(initial, function()
      hide()
      state.drafts[key] = nil
      if api.nvim_buf_is_valid(buf) then
        api.nvim_buf_delete(buf, { force = true })
      end
    end, function(text) return submit(text, draft.approved and "approved" or "live") end)
    draft = { buf = buf, title = title, approved = approved, at = at }
    vim.bo[buf].bufhidden = "hide"
    vim.keymap.set("n", "L", function()
      draft.approved = not draft.approved
      show()
    end, { buffer = buf, desc = "Discuss live, or approve" })
    vim.keymap.set("n", "q", hide, { buffer = buf, nowait = true, desc = "Hide, keeping the text" })
    state.drafts[key] = draft
  end
  state.draft = key
  local _, win = show()
  M.render()
  api.nvim_set_current_win(win)
  if vim.trim(table.concat(api.nvim_buf_get_lines(0, 0, -1, false))) == "" then
    vim.cmd("startinsert")
  end
end

-- Show the thread that is being written to.
local function select_comment(item)
  state.cur, state.top = item.c.id, item.top
  if item.c.status ~= "open" then
    state.all = true -- else the panel could not show it
  end
end

---@param item AgentReviewItem
function M.reply(item)
  select_comment(item)
  write("reply " .. item.c.id, "Reply to " .. item.c.id, core().is_approved(item.c), nil, function(text, to)
    return core().add_reply(item.c, item.store, text, to)
  end)
end

---@param item AgentReviewItem
---@param submit fun(text: string, state: "approved"|"live") as for write
function M.edit(item, submit)
  select_comment(item)
  write("edit " .. item.c.id, "Edit " .. item.c.id, core().is_approved(item.c), vim.split(item.c.body or "", "\n"), submit)
end

--- Show the unsent new comment on any of the lines s..e again, if there is one.
---@param loc AgentReviewLoc
function M.resume_comment(loc, s, e)
  for key in pairs(state.drafts) do
    local draft = draft_of(key)
    local at = draft and draft.at
    if at and at.top == loc.top and at.path == loc.path and at.rev == loc.rev and at.side == loc.side
      and at.line_start <= e and at.line_end >= s then
      write(key)
      return true
    end
  end
  return false
end

--- Write a new comment on the code at `at`. submit(text, state) returns the comment
--- and its store; its thread is then shown.
function M.comment(at, title, submit)
  state.top = at.top
  write("new " .. title .. " " .. at.top .. " " .. at.side, "New comment on " .. title, true, nil, function(text, to)
    local c, store = submit(text, to)
    M.show_comment({ c = c, store = store, top = c.repo })
  end, at)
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

--- Take the open panel along to the current tab, if that shows a diff too. In
--- other tabs you are not reviewing, so it stays where it was.
function M.follow()
  local tab = api.nvim_get_current_tabpage()
  if not is_open() or wins_of(state.list_buf, tab)[1] then
    return
  end
  for _, view in ipairs(diffs.views()) do
    if view.tabpage == tab and view.cur_entry then -- else it is still being opened
      show()
      M.render()
      return
    end
  end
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

--- Go to a comment's code in its diff, and show its thread in the panel.
---@param item AgentReviewItem
function M.jump(item)
  state.jump = state.jump + 1
  local jump = state.jump
  state.cur = item.c.id
  if item.c.status ~= "open" then
    state.all = true -- else the panel could not show it
  end
  local target = diffs.target_for(item.c, item.store, diffs.shown_files(), true)
  if not target then
    state.top = item.top
    open_file(item)
    show()
    M.render()
    return
  end

  api.nvim_set_current_tabpage(target.view.tabpage)
  if not diffs.loaded_window(target) then
    target.view:set_file(target.entry, false, true)
  end
  local started = vim.uv.now()
  local function finish()
    if jump ~= state.jump or not api.nvim_tabpage_is_valid(target.view.tabpage) then
      return
    end
    local win = diffs.loaded_window(target)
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
