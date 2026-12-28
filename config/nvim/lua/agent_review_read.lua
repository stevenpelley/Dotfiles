-- Reading lists (:ReviewRead, <leader>ro, ]s / [s): the changes of a PR branch in
-- the order to read them, written by the agent with the `reading-list` skill.
--
-- A list has stops, each a line range with a reason to look at it. The stops of
-- category "omitted", at its end, are the files with changes that the agent left
-- out; reading_list.py computes them from the diff. It also describes the files,
-- <git-common-dir>/agent-review/lists/<branch>.json; keep the two in sync.
--
-- A diffview tab shows the list of its branch: the one written for the commit it
-- shows, else for a branch that is at that commit now. In the second case the
-- branch has changed since. Its stops are still found by their code, like
-- comments, but newer changes are not in it.
--
-- This module finds the lists and describes their stops. agent_review_panel.lua
-- shows them and jumps.

local M = {}

local function core()
  return require("agent_review")._core
end

---@class AgentReviewList
---@field data? table the list, as in the file
---@field view table the diffview view it belongs to
---@field name string the branch
---@field store string of the repository, as for its comments
---@field top string
---@field head string commit that the tab shows
---@field exact boolean the tab shows the diff that the list is for, not another with the same end
---@field items AgentReviewItem[] the stops, with `stop` (position) and `list` set
---@field title? AgentReviewItem the list itself, as stop 0

local position = {} ---@type table<string, integer> list id -> stop last jumped to
local visited = {} ---@type table<string, table<integer, true>>

local function read_lists(dir)
  local lists = {}
  for name, kind in vim.fs.dir(dir) do
    if kind == "file" and name:match("^[^.].*%.json$") then
      local f = io.open(dir .. "/" .. name, "r")
      local ok, data = pcall(vim.json.decode, f and f:read("*a") or "", { luanil = { object = true, array = true } })
      if f then
        f:close()
      end
      if ok and type(data) == "table" and data.v == 1 then
        table.insert(lists, data)
      end
    end
  end
  return lists
end

function M.dir(store)
  return vim.fs.dirname(store) .. "/lists"
end

--- The commits a tab compares, if its diff is one of commits.
---@return string? base, string? head
local function range_of(view, top)
  local base = view.left and core().rev_id(view.left, top)
  local head = view.right and core().rev_id(view.right, top)
  if head == "WORKTREE" then
    head = vim.trim(core().git({ "rev-parse", "HEAD" }, { cwd = top }) or "")
  end
  if base and head and base:match("^%x+$") and head:match("^%x+$") and base ~= head then
    return base, head
  end
end

local function make_items(entry)
  local id = entry.data.id
  local function item(n, c)
    c.id = id .. ":" .. n
    return { c = c, stop = n, list = entry, store = entry.store, top = entry.top }
  end
  entry.title = item(0, {})
  entry.items = {}
  for n, stop in ipairs(entry.data.stops) do
    table.insert(entry.items, item(n, stop))
  end
end

--- One entry for each branch shown by `views`, in their order. An entry without a
--- list has no `data`.
---@return AgentReviewList[]
function M.lists(views)
  local by_store, out = {}, {}
  for _, view in ipairs(views) do
    local top = view.adapter.ctx.toplevel
    local store = core().store_for(top)
    local base, head = range_of(view, top)
    if store and head then
      if not by_store[store] then
        local at = {}
        local refs = core().git({ "for-each-ref", "--format=%(objectname) %(refname:short)", "refs/heads" }, { cwd = top })
        for sha, name in (refs or ""):gmatch("(%x+) ([^\n]+)") do
          at[sha] = at[sha] or {}
          table.insert(at[sha], name)
        end
        by_store[store] = { branches = at, lists = read_lists(M.dir(store)) }
      end
      local names = by_store[store].branches[head] or {}
      local best, best_score
      for _, data in ipairs(by_store[store].lists) do
        local score = (data.head == head and 4 or 0) + (vim.tbl_contains(names, data.branch) and 2 or 0)
        if score > 0 then
          score = score + (data.base == base and 1 or 0)
          if not best or score > best_score then
            best, best_score = data, score
          end
        end
      end
      local entry = {
        data = best, view = view, store = store, top = top, head = head, items = {},
        name = best and best.branch or names[1] or head:sub(1, 8),
        exact = best ~= nil and best.base == base and best.head == head,
      }
      if best then
        make_items(entry)
      end
      -- one tab for each list: the one with its diff, rather than e.g. only the
      -- branch's last commit. If the branch has changed, the newest: opening the
      -- diffs again leaves the old tabs open
      local keep = true
      for i, other in ipairs(out) do
        if other.store == store and other.name == entry.name then
          keep = entry.exact or not (other.exact and other.head == entry.head)
          if keep then
            table.remove(out, i)
          end
          break
        end
      end
      if keep then
        table.insert(out, entry)
      end
    end
  end
  return out
end

--- The stop after (by = 1) or before (by = -1) the one last jumped to, going on in
--- the next or previous list at the end. In a tab with a list, that list counts.
---@return AgentReviewItem? item, boolean any whether there is any list
function M.step(lists, by, last)
  lists = vim.tbl_filter(function(l) return #l.items > 0 end, lists)
  local tab, at = vim.api.nvim_get_current_tabpage(), nil
  for i, l in ipairs(lists) do
    if l.view.tabpage == tab or (not at and last and l.data.id == last) then
      at = i
    end
  end
  if not at then
    return lists[1] and lists[1].items[1], #lists > 0
  end
  local list = lists[at]
  local item = list.items[(position[list.data.id] or 0) + by]
  if not item and lists[at + by] then
    local items = lists[at + by].items
    item = by > 0 and items[1] or items[#items]
  end
  return item, true
end

--- Where to go on reading this item's list.
function M.resume(item)
  local list = item.list
  return list.items[position[list.data.id] or 1]
end

--- The next `]s` starts from here, even if the jump fails.
function M.set_position(item)
  position[item.list.data.id] = item.stop
end

--- The user has been taken to the stop. Every jump is logged, so that the log
--- shows how far lists are read, and in which order.
function M.visit(item)
  local id = item.list.data.id
  visited[id] = visited[id] or {}
  visited[id][item.stop] = true
  local script = core().dotfiles .. "/agents/skills/reading-list/scripts/reading_list.py"
  vim.system({ "python3", script, "visit", item.store, id, tostring(item.stop) }, { text = true }, function(res)
    if res.code ~= 0 or res.stderr ~= "" then
      vim.schedule(function() vim.notify_once("review: visit not logged: " .. res.stderr, vim.log.levels.WARN) end)
    end
  end)
end

-- how it looks -------------------------------------------------------------------

local function is_omitted(item)
  return item.c.category == "omitted"
end

local function counts(list)
  local total, read = 0, 0
  for _, item in ipairs(list.items) do
    if not is_omitted(item) then
      total = total + 1
      read = read + ((visited[list.data.id] or {})[item.stop] and 1 or 0)
    end
  end
  return total, read
end

-- path -> what a row calls it: the file name, with its directory if another file of
-- the list has the same name. The right-hand pane has the full path.
local function short_paths(items)
  local by_name, out = {}, {}
  for _, item in ipairs(items) do
    local name = vim.fs.basename(item.c.path)
    by_name[name] = by_name[name] or {}
    by_name[name][item.c.path] = true
  end
  for name, paths in pairs(by_name) do
    local several = vim.tbl_count(paths) > 1
    for path in pairs(paths) do
      out[path] = several and path:match("[^/]+/[^/]+$") or name
    end
  end
  return out
end

--- The rows of the panel: lines, highlights { row, first col, group, end col },
--- and the item of each line.
---@return string[] lines, table[] marks, table<integer, AgentReviewItem> rows
function M.rows(lists)
  local lines, marks, rows = {}, {}, {}
  local function add(line, item)
    table.insert(lines, line)
    rows[#lines] = item
  end
  local function mark(from, to, hl)
    table.insert(marks, { #lines - 1, from, hl, to })
  end
  for _, list in ipairs(lists) do
    if not list.data then
      add(list.name .. "  no reading list")
      mark(0, #lines[#lines], "Comment")
    else
      local total, read = counts(list)
      add(string.format("%s  %d of %d read%s", list.name, read, total,
        list.data.head ~= list.head and "  (the branch has changed since)" or ""), list.title)
      mark(0, #list.name, "Title")
      mark(#list.name, #lines[#lines], "Comment")
      local seen = visited[list.data.id] or {}
      local names = short_paths(list.items)
      local in_omitted = false
      for _, item in ipairs(list.items) do
        local c = item.c
        local tick = seen[item.stop] and "✓" or " "
        if is_omitted(item) and not in_omitted then
          in_omitted = true
          add("  Left out by the agent")
          mark(0, #lines[#lines], "DiagnosticWarn")
        end
        local label = in_omitted and "  " or string.format("%2d %-5s", item.stop, c.category:upper())
        local where = string.format("%s:%d", names[c.path], c.line_start)
        local relates = c.relates_to and "  ← " .. table.concat(c.relates_to, ", ") or ""
        add(string.format("%s %s %s  %s%s", tick, label, where, c.reason, relates), item)
        local from = #tick + 1
        mark(from, from + #label, "Type")
        from = from + #label + 1
        mark(from, from + #where, "Directory")
        if relates ~= "" then
          mark(#lines[#lines] - #relates, #lines[#lines], "Comment")
        end
      end
    end
  end
  return lines, marks, rows
end

--- What the right-hand pane shows for a stop, as markdown.
---@return string[]
function M.detail(item)
  local list, c = item.list, item.c
  local lines
  if item.stop == 0 then
    lines = { "**" .. list.name .. "**", "", list.data.shape }
    if list.data.head ~= list.head then
      vim.list_extend(lines, { "", string.format(
        "Written for %s, but the branch is now at %s. Stops are found by their code; newer changes are not in the list. Ask the agent for a new one.",
        list.data.head:sub(1, 8), list.head:sub(1, 8)) })
    end
    return lines
  end
  local total = counts(list)
  local where = string.format("%s:%d-%d%s", c.path, c.line_start, c.line_end, c.side == "old" and ", old side" or "")
  if is_omitted(item) then
    lines = { "**Left out by the agent** · " .. where, "", "Changes in this file that no stop covers: " .. c.reason }
  else
    lines = { string.format("**%d of %d** · %s · %s", item.stop, total, c.category, where), "", c.reason }
  end
  for i, n in ipairs(c.relates_to or {}) do
    if i == 1 then
      vim.list_extend(lines, { "", "Relates to:" })
    end
    local other = list.data.stops[n]
    if other then
      table.insert(lines, string.format("- %d %s:%d  %s", n, other.path, other.line_start, other.reason))
    end
  end
  return lines
end

return M
