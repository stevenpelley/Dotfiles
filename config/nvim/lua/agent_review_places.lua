-- The places in an answer to a tangent (see agent_review.lua): where in the code
-- something is, as a list that the user can jump to.
--
-- The agent ends its answer with a block of JSON lines. An agent's line numbers are
-- often a little off, so it also gives the text of the first line, and a place is
-- where that text is. This happens once, when the answer arrives; afterwards a place
-- has real code and is found again like a comment's.
--
-- A place, in reply.places:
--   path        from the top of the worktree, or absolute if outside it
--   line_start, line_end
--   code        { the first line }
--   note        a few words on what is there
--   missing     true if the file does not have that line; then line_start is the
--               agent's word

local M = {}

local MAX = 20

M.INSTRUCTIONS = [[
This is a side question, not a comment on the change: the reviewer wants to
understand something or find where it is. Search the code as needed. Answer in at
most 80 words, without a "Proposal:" and without suggesting changes. If the answer
is somewhere in the code, name the places, the most useful first and seldom more
than five, by ending with a block like this, one JSON object per line:

```places
{"path": "src/store.py", "line": 12, "end": 20, "first": "    def save(self, row):", "note": "writes the row"}
```

"path" is from the top of the worktree given above, or absolute for a file outside it.
"first" is the exact text of the line numbered "line"; the reviewer's editor finds
the place by it, so copy it from the file. Don't repeat the places in the text.]]

local function core()
  return require("agent_review")._core
end

local function one_line(s)
  return type(s) == "string" and vim.trim((s:gsub("%s+", " "))) or ""
end

local function line_number(n)
  n = tonumber(n)
  return n and n >= 1 and n < 1e9 and math.floor(n) or nil
end

-- Splits an answer into its text and the places in its last block. Lines of the block
-- that are not places stay in the text, so that nothing the agent said is lost.
local function parse(answer)
  local lines = vim.split(answer, "\n", { plain = true })
  local from, to
  for i, line in ipairs(lines) do
    if line:match("^%s*```+%s*places%s*$") then
      from, to = i, nil
    elseif from and not to and line:match("^%s*```+%s*$") then
      to = i
    end
  end
  if not from then
    return answer, {}
  end
  to = to or #lines + 1
  local text, places = vim.list_slice(lines, 1, from - 1), {}
  for i = from + 1, to - 1 do
    local ok, p = pcall(vim.json.decode, lines[i])
    local start = ok and type(p) == "table" and line_number(p.line)
    if start and type(p.path) == "string" and p.path ~= "" and not p.path:find("[%c]") and #places < MAX then
      table.insert(places, {
        path = p.path,
        line_start = start,
        line_end = math.max(line_number(p["end"]) or start, start),
        first = type(p.first) == "string" and p.first or "",
        note = one_line(p.note),
      })
    elseif vim.trim(lines[i]) ~= "" then
      table.insert(text, lines[i])
    end
  end
  vim.list_extend(text, lines, to + 1)
  return vim.trim(table.concat(text, "\n")), places
end

-- The path from the top of the worktree if the file is in it, else absolute.
local function relative(path, top)
  path = vim.fs.normalize(path)
  if not vim.startswith(path, "/") then
    return path
  end
  for _, dir in ipairs({ top, vim.uv.fs_realpath(top) or top }) do
    if vim.startswith(path, dir .. "/") then
      return path:sub(#dir + 2)
    end
  end
  return path
end

--- The file of a place, for a worktree at `top`.
function M.file(path, top)
  return vim.startswith(path, "/") and path or vim.fs.joinpath(top, path)
end

local function read(path, c)
  local f = io.open(M.file(path, c.repo), "r")
  local text = f and f:read("*a") -- nil for a directory
  if f then
    f:close()
  end
  if not text and not vim.startswith(path, "/") and c.head_sha then
    text = core().git({ "show", c.head_sha .. ":" .. path }, { cwd = vim.uv.fs_stat(c.repo) and c.repo or nil })
  end
  return text and vim.split(text, "\r?\n") or {}
end

-- The row nearest to `near` whose text is `first`, apart from indentation. If there is
-- none, one that contains it: agents shorten long lines.
local function find(lines, first, near)
  local want = vim.trim(first)
  if want == "" then
    return nil
  end
  local function nearest(is_match)
    local best
    for row, line in ipairs(lines) do
      if is_match(line) and (not best or math.abs(row - near) < math.abs(best - near)) then
        best = row
      end
    end
    return best
  end
  return nearest(function(line) return vim.trim(line) == want end)
    or #want >= 10 and nearest(function(line) return line:find(want, 1, true) ~= nil end)
    or nil
end

--- The text of an answer to tangent c, and its places (nil if none).
---@return string text, table[]? places
function M.from_answer(answer, c)
  local text, found = parse(answer)
  local places = {}
  for _, p in ipairs(found) do
    local path = relative(p.path, c.repo)
    local lines = read(path, c)
    local row = find(lines, p.first, p.line_start)
    local start = row or p.line_start
    table.insert(places, {
      path = path,
      line_start = start,
      line_end = row and math.min(row + p.line_end - p.line_start, #lines) or start,
      code = { row and lines[row] or one_line(p.first) },
      note = p.note ~= "" and p.note or nil,
      missing = not row or nil,
    })
  end
  return text, #places > 0 and places or nil
end

--- The places in the newest answer that has any: those the number keys go to.
function M.latest(c)
  for i = #(c.replies or {}), 1, -1 do
    if c.replies[i].places then
      return c.replies[i].places
    end
  end
  return {}
end

--- One line for people.
function M.describe(p)
  return string.format("%s:%d%s%s", p.path, p.line_start, p.note and "  " .. p.note or "",
    p.missing and "  (this line was not found)" or "")
end

--- A place as something the panel can jump to, like a comment on the working tree of
--- the PR where the question was asked.
function M.item(place, tangent)
  local c = tangent.c
  return {
    place = true,
    store = tangent.store,
    top = tangent.top,
    c = vim.tbl_extend("force", place, {
      id = c.id, status = "open", side = "new", rev = "WORKTREE", repo = c.repo, head_sha = c.head_sha,
    }),
  }
end

return M
