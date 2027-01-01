-- Which open diffview tab and file show a commented piece of code. Used by
-- agent_review_panel.lua to list comments in reading order and to jump to them.

local M = {}

local api = vim.api

local function core()
  return require("agent_review")._core
end

---@class AgentReviewTarget
---@field view table diffview view
---@field entry table diffview FileEntry
---@field symbol string which window of the layout: "a" (old) | "b" (new)
---@field score integer
---@field order integer position in reading order

--- The open diffview tabs, from left to right.
function M.views()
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

function M.is_diff_tab(tab)
  return vim.iter(M.views()):any(function(v) return v.tabpage == tab end)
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

--- Every file shown by an open diffview tab, in reading order, by path.
function M.shown_files()
  local by_path, order = {}, 0
  for _, view in ipairs(M.views()) do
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

--- The best open diff for comment c: the reviewed revision if a tab shows it,
-- else the same file in another revision (the stack has moved on). With
-- check_code, one that still contains the commented code wins among those, and a
-- working tree only counts as the reviewed revision while it does: it may have
-- another branch checked out by now.
---@return AgentReviewTarget?
function M.target_for(c, store, shown, check_code)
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

--- The diff tab of the PR that c is on, for a comment on a PR and not on code.
function M.view_of_pr(c, store)
  for _, l in ipairs(require("agent_review_read").lists(M.views())) do
    if l.store == store and l.name == c.branch then
      return l.view
    end
  end
end

--- The diff of a stop of a reading list: always in the tab its list belongs to.
---@return AgentReviewTarget?
function M.stop_target(item)
  for _, f in ipairs(M.shown_files()[item.c.path] or {}) do
    if f.view == item.list.view and f.side == item.c.side then
      return f
    end
  end
end

--- The window of `target` once diffview has loaded the file into it.
function M.loaded_window(target)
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

return M
