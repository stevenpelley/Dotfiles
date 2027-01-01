-- The review panel (:ReviewList, <leader>rl; :ReviewRead, <leader>ro), ]s / [s and
-- :ReviewGo <id>.
--
-- Two windows along the bottom of the tab. The left one lists the comments, those
-- waiting for your answer first, or the stops of the reading lists
-- (agent_review_read.lua). The right one shows the thread of the selected comment,
-- or what the agent says about the selected stop. Tagging code while reading
-- shows the thread on the right and leaves the reading list on the left.
--
-- Jumping to a comment finds the open diffview tab and file that show it, moves
-- there, and takes the panel along. While the panel is open the comment files are
-- polled, so the agent's replies appear by themselves.
-- Comments and replies are written in a third window under the thread, a normal
-- split, so that you can leave it to look at code and come back. A thread that is
-- live always has it, ready to go on with the discussion.
--
-- A tangent (a question on the side) is a thread too, in a group of its own. The
-- number keys go to the places in its answer, and back() returns to the code you
-- were reading: in a diff, <C-o> and the quickfix commands would put another file in
-- one half of it.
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

local reading = require("agent_review_read")
local places = require("agent_review_places")

---@class AgentReviewItem
---@field c table the comment
---@field store string
---@field top string a worktree of its repository
---@field target? AgentReviewTarget
---@field order? number where it is in the list: by tab and file, those not on code first
---@field stop? integer it is this stop of a reading list, not a comment
---@field list? AgentReviewList
---@field place? boolean it is a place in the answer to a tangent, and c.id is the tangent's

---@class AgentReviewPosition where the user was reading
---@field win integer
---@field buf integer
---@field cursor integer[]
---@field target? AgentReviewTarget its diff, if it was in one

---@class AgentReviewDraft
---@field buf integer
---@field title string
---@field approved boolean the state the comment gets when this is sent
---@field tangent? boolean it is about a tangent, which has no state to choose
---@field reply_to? string id of the comment, for a reply
---@field was? boolean for a reply: whether that comment was approved when last looked at
---@field asked? boolean the user opened it, so it stays while it is empty
---@field at? AgentReviewLoc for a new comment: what it is on, with line_start and line_end

local state = {
  list_buf = nil, ---@type integer?
  thread_buf = nil, ---@type integer?
  mode = "comments", ---@type "comments"|"stops" what the left window lists
  all = false,
  top = nil, ---@type string? repository the panel was opened from
  cur = nil, ---@type string? id of the comment or stop shown on the right
  stop = nil, ---@type string? id of the stop selected in the reading list
  items = {}, ---@type table<string, AgentReviewItem> every comment and stop, by id
  rows = {}, ---@type table<integer, AgentReviewItem> list line -> comment or stop
  polled = {}, ---@type table<string, string> directory -> fingerprint of what is shown
  timer = nil, ---@type uv.uv_timer_t?
  height = HEIGHT,
  drafts = {}, ---@type table<string, AgentReviewDraft> unsent text, by what it is for
  draft = nil, ---@type string? key of the draft that is shown
  origin = nil, ---@type integer? window to go back to from the draft
  place_at = {}, ---@type table<integer, table> thread line -> place in an answer
  code_win = nil, ---@type integer? the last window the user was in outside the panel
  back = nil, ---@type AgentReviewPosition? where the user was before going to a place
  landed = nil, ---@type { win: integer, buf: integer }? the place last gone to
  place_win = nil, ---@type integer? window with files opened for places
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
  "For the next agent session to answer",
  "Found by an agent: approve or close them",
  "Approved: for address-review to change",
  "Approved: to post on someone else's PR",
  "Posted on someone else's PR: submit the review there",
  "Your questions on the side",
  "Closed",
}
local FINDINGS = 4
local TANGENTS = 8
local CLOSED = #GROUPS

local function group_of(c)
  if c.status ~= "open" then
    return CLOSED
  elseif core().is_tangent(c) then
    return TANGENTS
  elseif core().is_approved(c) then
    return require("agent_review").is_posted(c) and 7 or c.pr and 6 or 5
  elseif require("agent_review_talk").status(c.id) then
    return 2
  elseif require("agent_review").is_finding(c) then
    return FINDINGS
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

-- The id whose row the cursor is on in the left window.
local function row_id()
  return state.mode == "stops" and state.stop or state.cur
end

local function has_row(id)
  for _, item in pairs(state.rows) do
    if item.c.id == id then
      return true
    end
  end
  return false
end

-- The winbar of the thread: the state of the comment, and what the keys do.
local function thread_bar(c)
  if not c then
    return " Thread"
  elseif c.status ~= "open" then
    return " Thread   " .. c.status:upper() .. " · r: reply, reopens it"
  elseif core().is_tangent(c) then
    return " Thread   QUESTION%<" .. (#places.latest(c) > 0 and " · 1-9: go to place" or "")
      .. " · r: ask on · c: make it a comment · x: done"
  elseif core().is_approved(c) and require("agent_review").is_posted(c) then
    return " Thread   POSTED, submit the review on the PR · r: reply · L: discuss it live instead"
  elseif c.pr and core().is_approved(c) then
    return " Thread   APPROVED, to be posted on the PR · r: reply · L: discuss it live instead"
  elseif require("agent_review").is_finding(c) then
    return " Thread   FOUND BY AN AGENT · L: approve · x: close · r: discuss it"
  elseif core().is_approved(c) then
    return " Thread   APPROVED, to be changed · r: reply · L: discuss it live instead"
  end
  return " Thread   LIVE, being discussed · r: reply · L: approve"
end

local shown_thread
local function render_thread()
  local item = selected()
  local lines, last_reply
  state.place_at = {}
  if not item then
    lines = state.mode == "stops" and {} or { "No review comments." }
  elseif item.stop then
    lines = reading.detail(item)
  else
    lines, last_reply, state.place_at = core().thread_lines(item.c)
  end
  for _, w in ipairs(wins_of(state.thread_buf)) do
    local bar = item and item.stop and " Stop" or thread_bar(item and item.c)
    api.nvim_set_option_value("winbar", bar, { win = w, scope = "local" })
  end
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
    local from = last_reply or 1
    api.nvim_win_call(w, function() vim.fn.winrestview({ lnum = from, col = 0, topline = from }) end)
  end
end

-- Comments on the stack come first, and those on a PR before the ones in its files.
local function general_order(item, shown)
  if item.c.scope == "stack" then
    return 0
  end
  local view, first = diffs.view_of_pr(item.c, item.store), nil
  for _, files in pairs(view and shown or {}) do
    for _, f in ipairs(files) do
      if f.view == view and f.order < (first or math.huge) then
        first = f.order
      end
    end
  end
  return first and first - 0.5
end

-- The rows of the left window, as reading.rows: lines, highlights { row, first col,
-- group, end col }, and the item of each line.
local function comment_rows(items)
  local shown = diffs.shown_files()
  local groups, hidden = vim.tbl_map(function() return {} end, GROUPS), 0
  for _, item in ipairs(items) do
    if item.c.scope then
      item.order = general_order(item, shown)
    elseif item.c.path then
      item.target = diffs.target_for(item.c, item.store, shown, false)
      item.order = item.target and item.target.order
    end
    local g = group_of(item.c)
    if core().is_hidden(item.c) then
      hidden = hidden + 1
    elseif g < CLOSED or state.all then
      table.insert(groups[g], item)
    end
  end

  local lines, marks, rows = {}, {}, {}
  for g, group in ipairs(groups) do
    table.sort(group, function(a, b)
      local oa, ob = a.order or math.huge, b.order or math.huge
      local pa, pb = a.c.path or "", b.c.path or ""
      if oa ~= ob then
        return oa < ob
      elseif pa ~= pb then
        return pa < pb
      elseif a.c.line_start ~= b.c.line_start and pa ~= "" then
        return a.c.line_start < b.c.line_start
      end
      return a.c.id < b.c.id
    end)
    if #group > 0 then
      table.insert(lines, string.format("%s (%d)", GROUPS[g], #group))
      table.insert(marks, { #lines - 1, 0, "Title" })
      for _, item in ipairs(group) do
        local c = item.c
        local prefix = string.format("  %s %s", c.id, core().where(c))
        local note = (item.order or not (c.path or c.scope)) and "" or " (not in an open diff)"
        if g == TANGENTS and require("agent_review_talk").status(c.id) then
          note = note .. " (answering)"
        end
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
  if hidden > 0 then
    table.insert(lines, string.format("%d found by an agent, hidden (A: show)", hidden))
    table.insert(marks, { #lines - 1, 0, "Comment" })
  end
  return lines, marks, rows
end

local function stop_rows(lists)
  if #lists == 0 then
    return { "No diff of commits is open. Run :DiffviewStack first." }, {}, {}
  end
  if not vim.iter(lists):any(function(l) return l.data end) then
    return { "No reading list for the open diffs. Ask the agent to write one." }, {}, {}
  end
  return reading.rows(lists)
end

-- The winbar of the left window.
local function title(items)
  if state.mode == "comments" then
    return " Comments%<   <CR> jump · r reply · L live/approve · x resolve · a all · A agent's · +/- size · q close"
  end
  local waiting = #vim.tbl_filter(function(item) return group_of(item.c) == 1 end, items)
  return " Reading list%<   <CR> jump · ]s/[s next/previous · +/- size · q close"
    .. (waiting > 0 and string.format(" · %d comment%s waiting for you", waiting, waiting == 1 and "" or "s") or "")
end

local show_reply_box -- with the drafts, below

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
  if state.mode == "stops" then
    for _, store in ipairs(vim.tbl_keys(state.polled)) do -- a new list appears by itself
      local dir = reading.dir(store)
      state.polled[dir] = core().fingerprint(dir)
    end
    lines, marks, state.rows = stop_rows(reading.lists(diffs.views()))
    for _, item in pairs(state.rows) do
      state.items[item.c.id] = item
    end
  else
    lines, marks, state.rows = comment_rows(items)
  end
  local first
  for i = #lines, 1, -1 do
    first = state.rows[i] and state.rows[i].c.id or first
  end
  if state.mode == "comments" then
    state.cur = has_row(state.cur) and state.cur or first
  else
    state.stop = has_row(state.stop) and state.stop or first
    state.cur = selected() and state.cur or state.stop
  end

  set_lines(state.list_buf, lines)
  api.nvim_buf_clear_namespace(state.list_buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(state.list_buf, ns, m[1], m[2], { end_col = m[4] or #lines[m[1] + 1], hl_group = m[3] })
  end
  for _, w in ipairs(wins_of(state.list_buf)) do
    api.nvim_set_option_value("winbar", title(items), { win = w, scope = "local" })
    for row, item in pairs(state.rows) do
      if item.c.id == row_id() then
        pcall(api.nvim_win_set_cursor, w, { row, 0 })
      end
    end
  end
  render_thread()
  show_reply_box()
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

-- The writing split takes less than half of a small panel.
local function draft_height()
  return math.min(DRAFT_HEIGHT, math.floor((state.height - 1) / 2))
end

local function resize(by)
  local list = wins_of(state.list_buf, api.nvim_get_current_tabpage())[1]
  if list then
    state.height = math.max(api.nvim_win_get_height(list) + by, MIN_HEIGHT)
    local draft = draft_of(state.draft)
    for _, w in ipairs(wins_of(draft and draft.buf)) do
      api.nvim_win_set_height(w, draft_height())
    end
    api.nvim_win_set_height(list, state.height)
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

local function is_panel_buf(buf)
  return buf == state.list_buf or buf == state.thread_buf
    or vim.iter(pairs(state.drafts)):any(function(_, d) return d.buf == buf end)
end

--- Called when the user leaves a window: remembers the last one with code.
function M.left_window()
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_config(win).relative == "" and not is_panel_buf(api.nvim_win_get_buf(win)) then
    state.code_win = win
  end
end

-- Go to place n of the tangent that is shown. False if there is none.
local function go_to_place(n)
  local item = selected()
  local place = item and core().is_tangent(item.c) and places.latest(item.c)[n]
  if place then
    vim.schedule(function() M.jump(places.item(place, item)) end)
  end
  return place ~= nil and place ~= false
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
      if item and not item.stop then
        fn(item)
      end
    end
  end
  map("<CR>", "jump to the code", function()
    -- in the list, the row; it may not be what the right window shows
    local item = state.items[buf == state.list_buf and row_id() or state.cur]
    local place = buf == state.thread_buf and state.place_at[api.nvim_win_get_cursor(0)[1]]
    if item and place then
      M.jump(places.item(place, item))
    elseif item then
      M.jump(item)
    end
  end)
  map("r", "reply (reopens)", on_selected(function(item) M.reply(item) end))
  map("L", "discuss live or approve", on_selected(function(item) core().toggle_approved(item.c, item.store) end))
  map("x", "toggle resolved", on_selected(function(item) core().toggle(item.c, item.store) end))
  map("c", "make a comment of a question", on_selected(function(item)
    if core().is_tangent(item.c) then
      core().comment_from(item)
    end
  end))
  for n = 1, 9 do -- otherwise a count, as usual
    vim.keymap.set("n", tostring(n), function() return go_to_place(n) and "" or tostring(n) end,
      { buffer = buf, expr = true, desc = "Review: go to place " .. n .. " of an answer" })
  end
  map("a", "show or hide closed comments", function()
    if state.mode ~= "comments" then
      return
    end
    state.all = not state.all
    M.render()
  end)
  map("A", "show or hide what an agent found", function()
    local review = require("agent_review")
    review.hide_findings = not review.hide_findings
    review.refresh()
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
        -- entering the window also gets here: only a move to another row counts,
        -- so that a thread shown next to the reading list stays
        if item and item.c.id ~= row_id() then
          state.cur = item.c.id
          state.stop = item.stop and item.c.id or state.stop
          render_thread()
          show_reply_box()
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
  local about = " " .. draft.title:gsub("%%", "%%%%")
  if draft.tangent then
    return about .. "%< · <C-s>: ask · q: leave"
  end
  return about .. (draft.approved and "   sends as APPROVED%< · L: live" or "   sends as LIVE%< · L: approved")
    .. " · <C-s>: send · q: leave"
end

-- Show the draft state.draft, if any, in its window under the thread.
---@return integer? window
local function show_draft(list, thread)
  local draft = draft_of(state.draft)
  if not draft then
    return nil
  end
  local input = wins_of(draft.buf, api.nvim_win_get_tabpage(thread))[1]
  if not input then
    input = api.nvim_open_win(draft.buf, false, { split = "below", win = thread, height = draft_height() })
    set_win_options(input, "")
    vim.wo[input].wrap = true
    vim.wo[input].linebreak = true
    api.nvim_win_set_height(list, state.height) -- the split made the whole panel taller
    api.nvim_win_set_height(input, draft_height())
  end
  api.nvim_set_option_value("winbar", draft_bar(draft), { win = input, scope = "local" })
  return input
end

-- Show the panel in the current tab, and only there. The focus stays.
local function show()
  ensure_bufs()
  local tab = api.nvim_get_current_tabpage()
  local list, thread = wins_of(state.list_buf, tab)[1], wins_of(state.thread_buf, tab)[1]
  save_height()
  if not list then
    list = api.nvim_open_win(state.list_buf, false, { split = "below", win = -1, height = state.height })
    set_win_options(list, "") -- render() sets the winbars of both
    vim.wo[list].wrap = false
    vim.wo[list].cursorline = true
  end
  if not thread then
    thread = api.nvim_open_win(state.thread_buf, false, {
      split = "right",
      win = list,
      width = math.floor(vim.o.columns / 2),
    })
    set_win_options(thread, "")
    vim.wo[thread].wrap = true
    vim.wo[thread].linebreak = true
    shown_thread = nil
  end
  local input = show_draft(list, thread)
  for _, buf in ipairs(panel_bufs()) do
    for _, w in ipairs(wins_of(buf)) do
      if api.nvim_win_get_tabpage(w) ~= tab then
        pcall(api.nvim_win_close, w, true)
      end
    end
  end
  return list, input
end

--- The comment whose thread is shown, if the cursor is in the panel.
---@return AgentReviewItem?
function M.focused()
  local buf, item = api.nvim_get_current_buf(), selected()
  if (buf == state.list_buf or buf == state.thread_buf) and item and not item.stop then
    return item
  end
end

--- Show a comment's thread, leaving the focus where it is.
---@param item AgentReviewItem
function M.show_comment(item)
  state.cur, state.top = item.c.id, item.top
  show()
  M.render()
end

local function is_empty(buf)
  return vim.trim(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false))) == ""
end

-- Close the draft's window. The text is kept.
local function hide_draft()
  local key, draft = state.draft, draft_of(state.draft)
  state.draft = nil
  if not draft then
    return
  end
  draft.asked = nil
  for _, w in ipairs(wins_of(draft.buf)) do
    pcall(api.nvim_win_close, w, true)
  end
  if draft.reply_to and is_empty(draft.buf) then
    state.drafts[key] = nil
    api.nvim_buf_delete(draft.buf, { force = true })
  end
end

-- The same, and go back to where the user came from.
local function leave_draft()
  hide_draft()
  local origin = state.origin
  if origin and api.nvim_win_is_valid(origin)
    and api.nvim_win_get_tabpage(origin) == api.nvim_get_current_tabpage() then
    api.nvim_set_current_win(origin)
  end
end

-- Make a draft with the text `initial`. submit(text, state) saves it as described
-- at input_buffer. approved: the state to begin with, which the user can switch.
---@return AgentReviewDraft
local function new_draft(key, title, approved, initial, submit)
  local buf, draft
  buf = core().input_buffer(initial, function()
    leave_draft()
    state.drafts[key] = nil
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end, function(text) return submit(text, draft.approved and "approved" or "live") end)
  draft = { buf = buf, title = title, approved = approved }
  vim.bo[buf].bufhidden = "hide"
  vim.keymap.set("n", "L", function()
    if draft.tangent then
      return
    end
    draft.approved = not draft.approved
    show()
  end, { buffer = buf, desc = "Discuss live, or approve" })
  vim.keymap.set("n", "q", function()
    leave_draft()
    M.render() -- a live thread gets its box back
  end, { buffer = buf, nowait = true, desc = "Leave, keeping the text" })
  api.nvim_create_autocmd("BufEnter", {
    buffer = buf,
    callback = function()
      local from = vim.fn.win_getid(vim.fn.winnr("#"))
      state.origin = from ~= 0 and from ~= api.nvim_get_current_win() and from or state.origin
    end,
  })
  state.drafts[key] = draft
  return draft
end

---@param item AgentReviewItem
---@return string key of the draft
local function reply_draft(item)
  local c, key = item.c, "reply " .. item.c.id
  local approved = core().is_approved(c)
  local draft = draft_of(key)
  if not draft then
    draft = new_draft(key, "Reply to " .. c.id, approved, nil, function(text, to)
      return core().add_reply(c, item.store, text, to)
    end)
    draft.reply_to = c.id
    draft.tangent = core().is_tangent(c)
  elseif draft.was ~= approved then
    draft.approved = approved -- switched in the thread since
  end
  draft.was = approved
  return key
end

-- Keep the reply box in step with the thread that is shown: a live thread always
-- has one, another if the user asked for it or has begun to write.
function show_reply_box()
  local shown = draft_of(state.draft)
  if shown and (not shown.reply_to or shown.buf == api.nvim_get_current_buf()) then
    return -- the user is writing
  end
  local item = selected()
  local key
  if item and not item.stop then
    local draft = draft_of("reply " .. item.c.id)
    local live = item.c.status == "open" and not core().is_approved(item.c)
    if live or draft and (draft.asked or not is_empty(draft.buf)) then
      key = reply_draft(item)
    end
  end
  if state.draft ~= key then
    hide_draft()
    state.draft = key
  end
  local list = wins_of(state.list_buf)[1]
  local thread = wins_of(state.thread_buf)[1]
  if list and thread then
    show_draft(list, thread)
  end
end

-- Show the draft with this key, made with make() if there is none, and go to it.
local function write(key, make)
  local from = api.nvim_get_current_buf()
  local origin = state.origin
  if not vim.iter(pairs(state.drafts)):any(function(_, d) return d.buf == from end) then
    origin = api.nvim_get_current_win()
  end
  if state.draft ~= key then
    hide_draft()
  end
  local draft = draft_of(key) or make()
  draft.asked = true
  state.draft = key
  local _, win = show()
  M.render()
  api.nvim_set_current_win(win)
  state.origin = origin
  if is_empty(draft.buf) then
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
  write("reply " .. item.c.id, function() return draft_of(reply_draft(item)) end)
end

---@param item AgentReviewItem
---@param submit fun(text: string, state: "approved"|"live") as for new_draft
function M.edit(item, submit)
  select_comment(item)
  local c, key = item.c, "edit " .. item.c.id
  write(key, function()
    local draft = new_draft(key, "Edit " .. c.id, core().is_approved(c), vim.split(c.body or "", "\n"), submit)
    draft.tangent = core().is_tangent(c)
    return draft
  end)
end

--- Show the unsent new comment, or tangent, on any of the lines s..e again, if there
--- is one.
---@param loc AgentReviewLoc
---@param tangent? boolean
function M.resume_comment(loc, s, e, tangent)
  for key in pairs(state.drafts) do
    local draft = draft_of(key)
    local at = draft and draft.at
    if at and (draft.tangent or false) == (tangent or false) and at.top == loc.top and at.path == loc.path and at.rev == loc.rev and at.side == loc.side
      and at.line_start <= e and at.line_end >= s then
      write(key)
      return true
    end
  end
  return false
end

--- Write a new comment on the code at `at`. submit(text, state) returns the comment
--- and its store; its thread is then shown. tangent: it is a question on the side.
---@param tangent? boolean
function M.comment(at, title, submit, tangent)
  state.top = at.top
  local key = (tangent and "ask " or "new ") .. title .. " " .. at.top .. " " .. at.side
  write(key, function()
    local heading = (tangent and "Question, at " or "New comment on ") .. title
    local draft = new_draft(key, heading, not tangent, nil, function(text, to)
      local c, store = submit(text, to)
      M.show_comment({ c = c, store = store, top = c.repo })
    end)
    draft.at = at
    draft.tangent = tangent
    return draft
  end)
end

local function open(mode)
  local loc = core().locate()
  state.top = loc and loc.top or state.top
  state.mode = mode
  local list = show()
  api.nvim_set_current_win(list)
  M.render()
end

--- Open the comments in the current tab and focus them. all: closed ones too.
function M.open(all)
  state.all = all
  open("comments")
end

--- Open the reading lists of the open diffs, and focus them.
function M.open_stops()
  state.cur = state.stop
  open("stops")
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
  local id, warn = item.stop and "stop " .. item.stop or item.place and item.c.path or item.c.id, vim.log.levels.WARN
  if how == "gone" then
    vim.notify(string.format("review: the code of %s has changed; this is its old line number, %d", id, row), warn)
  elseif how == "ambiguous" then
    vim.notify(string.format("review: the code of %s has moved and is in several places; this is the nearest", id), warn)
  end
end

-- A comment that is not on code: go to the tab of its PR.
local function jump_to_pr(item)
  if item.c.scope == "branch" then
    local view = diffs.view_of_pr(item.c, item.store)
    if view then
      api.nvim_set_current_tabpage(view.tabpage)
    else
      vim.notify(string.format("review: %s is on %s, which has no open diff", item.c.id, core().where(item.c)),
        vim.log.levels.WARN)
    end
  end
  state.top = item.top
  show()
  M.render()
end

-- Calls fn(win) once the diff of target is shown; not if the user jumps again first.
local function show_diff(target, fn)
  local jump = state.jump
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
      fn(win)
    elseif vim.uv.now() - started > OPEN_TIMEOUT_MS then
      vim.notify("review: diffview did not open " .. target.path, vim.log.levels.ERROR)
    else
      vim.defer_fn(finish, 10)
    end
  end
  finish()
end

-- Where the user is reading, or was before entering the panel.
---@return AgentReviewPosition?
local function position()
  M.left_window() -- if this is called from the code
  local win = state.code_win
  if not (win and api.nvim_win_is_valid(win)) then
    return nil
  end
  local out = { win = win, buf = api.nvim_win_get_buf(win), cursor = api.nvim_win_get_cursor(win) }
  for _, files in pairs(diffs.shown_files()) do
    for _, f in ipairs(files) do
      if f.view.tabpage == api.nvim_win_get_tabpage(win) and diffs.loaded_window(f) == win then
        out.target = f
      end
    end
  end
  return out
end

--- Go back to where the user was before going to a place, or to several in a row.
function M.back()
  local to = state.back
  state.back, state.landed = nil, nil
  state.jump = state.jump + 1
  local function restore(win)
    show()
    M.render()
    api.nvim_set_current_win(win)
    pcall(api.nvim_win_set_cursor, win, to.cursor)
    vim.cmd("normal! zvzz")
  end
  if to and to.target and api.nvim_tabpage_is_valid(to.target.view.tabpage) then
    show_diff(to.target, restore)
  elseif to and not to.target and api.nvim_win_is_valid(to.win) and api.nvim_buf_is_valid(to.buf) then
    api.nvim_set_current_win(to.win)
    api.nvim_win_set_buf(to.win, to.buf)
    restore(to.win)
  else
    vim.notify("review: " .. (to and "the window you came from is closed" or "no place to go back from"))
  end
end

-- Open the file of a place that no open diff shows. All such files share one tab.
local function open_place(item)
  local path = places.file(item.c.path, vim.fn.isdirectory(item.c.repo) == 1 and item.c.repo or item.top)
  if vim.fn.filereadable(path) == 0 then
    vim.notify("review: cannot read " .. path, vim.log.levels.WARN)
    return
  end
  local win = state.place_win
  if win and api.nvim_win_is_valid(win) and not diffs.is_diff_tab(api.nvim_win_get_tabpage(win)) then
    api.nvim_set_current_win(win)
    vim.cmd.edit({ args = { path }, magic = { file = false, bar = false } })
  else
    vim.cmd.tabedit({ args = { path }, magic = { file = false, bar = false } })
    state.place_win = api.nvim_get_current_win()
  end
  show()
  M.render()
  return state.place_win
end

-- Go to a place in an answer: in a diff that has its code, else in the file.
---@param item AgentReviewItem
local function jump_to_place(item)
  local from = position()
  local landed = state.landed
  if from and not (landed and state.back and landed.win == from.win and landed.buf == from.buf) then
    state.back = from -- else the user has only come from another place
  end
  local function land(win)
    local row, how = put_cursor(win, item)
    report(item, how, row)
    state.landed = { win = win, buf = api.nvim_win_get_buf(win) }
  end
  local target = diffs.target_for(item.c, item.store, diffs.shown_files(), true)
  if target and target.has_code then
    show_diff(target, function(win)
      show()
      M.render()
      land(win)
    end)
    return
  end
  local win = open_place(item)
  if win then
    land(win)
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

--- Go to the code of a comment or stop in its diff, and show it in the panel.
---@param item AgentReviewItem
function M.jump(item)
  if item.stop == 0 then
    item = reading.resume(item)
  end
  state.jump = state.jump + 1
  state.cur = item.c.id
  if item.place then
    jump_to_place(item)
    return
  end
  local target
  if item.stop then
    state.mode, state.stop = "stops", item.c.id
    reading.set_position(item)
    target = diffs.stop_target(item)
    if not target then
      vim.notify("review: " .. item.c.path .. " is not in the diff any more", vim.log.levels.WARN)
      show()
      M.render()
      return
    end
  else
    if item.c.status ~= "open" then
      state.all = true -- else the panel could not show it
    end
    if core().is_hidden(item.c) then
      require("agent_review").hide_findings = false -- likewise
    end
    if item.c.scope then
      jump_to_pr(item)
      return
    end
    if not item.c.path then -- a tangent that was not asked at code: there is only the thread
      state.top = item.top
      show()
      M.render()
      return
    end
    target = diffs.target_for(item.c, item.store, diffs.shown_files(), true)
  end
  if not target then
    state.top = item.top
    open_file(item)
    show()
    M.render()
    return
  end

  show_diff(target, function(win)
    if item.stop then
      reading.visit(item)
    end
    show()
    M.render()
    local row, how = put_cursor(win, item)
    report(item, how, row)
  end)
end

--- Go to the next (by = 1) or previous (by = -1) stop of the reading lists.
function M.step(by)
  local last = state.stop and state.stop:match("^[^:]+")
  local item, any = reading.step(reading.lists(diffs.views()), by, last)
  if item then
    M.jump(item)
  elseif any then
    vim.notify("review: no " .. (by > 0 and "more stops" or "stop before this one"))
  elseif vim.wo.spell then
    vim.cmd("normal! " .. vim.v.count1 .. (by > 0 and "]s" or "[s")) -- what the keys do otherwise
  else
    vim.notify("review: no reading list for the open diffs", vim.log.levels.WARN)
  end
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
