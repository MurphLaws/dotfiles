-- Code references inside a note: `src/attention.py:214`, with the line they
-- point at quoted underneath.
--
--     - `src/attention.py:214` — the only place the mask is built
--       > def scaled_dot_product_attention(q, k, v, mask=None):
--
-- The quote is the anchor, and it is the whole point. A bare `path:line` rots
-- the first time somebody inserts an import at the top of the file: six months
-- later the number is still there and lands you in the middle of something
-- else, which is worse than no reference at all. With the anchor the jump can
-- find the line again wherever it moved to, and say so.
--
-- It is ordinary markdown — a list item and a blockquote. Nothing here invents
-- syntax: the note has to stay readable in any other editor.

local M = {}

-- A reference is a backticked path with a line number. The path is relative to
-- the workbook root; absolute paths are accepted too, for notes written by
-- hand.
local PATTERN = "`([^`]-):(%d+)`"

-- A context reference: `@src/model.py`, `@docs/`, `@~/notas/algo.md`. It names
-- a file or a folder the note wants an agent to look at, and it is resolved
-- against the workbook root — the repo, not the notes directory — so a note
-- living in <repo>/.notes talks about the repo in the repo's own terms.
-- The leading [^%w_@] is what keeps `correo@ejemplo.com` out of this: an `@`
-- glued to the end of a word is an address, not a reference. The text is
-- matched with a space in front so a line can also start with one.
local AT = "[^%w_@]@([~%./][^%s`,;%)%]]*)" -- @~/x, @./x, @/x
local AT_REL = "[^%w_@]@([%w_%-%.]+/[^%s`,;%)%]]*)" -- @src/x
local AT_FILE = "[^%w_@]@([%w_%-]+%.[%w_%-]+)" -- @README.md

--- Every `@path` on a line, in order.
--- @return string[]
function M.contexts(text)
  local found, seen = {}, {}
  for _, pattern in ipairs({ AT, AT_REL, AT_FILE }) do
    for path in (" " .. text):gmatch(pattern) do
      if not seen[path] then
        seen[path] = true
        table.insert(found, path)
      end
    end
  end
  return found
end

--- Absolute path of a `@path`, resolved against the workbook root.
function M.resolve(root, path)
  if path:sub(1, 1) == "~" or path:sub(1, 1) == "/" then
    return vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  end
  return vim.fs.normalize(root .. "/" .. path)
end

--- @return table|nil { path = string, line = integer, from = integer }
function M.parse(text)
  local path, line = text:match(PATTERN)
  if not path then
    return nil
  end
  -- A path with no separator and no extension is more likely prose in
  -- backticks than a file.
  if not path:find("[/.]") then
    return nil
  end
  return { path = path, line = tonumber(line) }
end

--- The anchor quoted under the reference on `idx` (1-based), if any.
function M.anchor(lines, idx)
  local next_line = lines[idx + 1]
  if not next_line then
    return nil
  end
  local quoted = next_line:match("^%s*>%s?(.*)$")
  if not quoted or vim.trim(quoted) == "" then
    return nil
  end
  return vim.trim(quoted)
end

local function read_lines(path)
  local fd = io.open(path, "r")
  if not fd then
    return nil
  end
  local lines = {}
  for line in fd:lines() do
    table.insert(lines, line)
  end
  fd:close()
  return lines
end

--- Where the anchored line is *now*.
--- @return integer line, boolean moved
local function locate(path, line, anchor)
  if not anchor then
    return line, false
  end
  local lines = read_lines(path)
  if not lines then
    return line, false
  end
  if lines[line] and vim.trim(lines[line]) == anchor then
    return line, false
  end

  -- Search outwards from the recorded line: the nearest match is the right
  -- one when a file has several identical lines (closing braces, `pass`).
  for offset = 1, #lines do
    for _, at in ipairs({ line - offset, line + offset }) do
      if lines[at] and vim.trim(lines[at]) == anchor then
        return at, true
      end
    end
  end
  return line, false
end

--- Open the file a reference points at, in the window the panel was opened
--- from. Returns false and a reason when it cannot.
function M.open(root, ref, anchor, win)
  local path = ref.path
  if not path:match("^[/~]") then
    path = vim.fs.joinpath(root, path)
  end
  path = vim.fn.expand(path)

  if not vim.uv.fs_stat(path) then
    return false, ("%s is not on disk any more"):format(ref.path)
  end

  local line, moved = locate(path, ref.line, anchor)

  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  end
  vim.cmd.edit(vim.fn.fnameescape(path))
  pcall(vim.api.nvim_win_set_cursor, 0, { math.min(line, vim.api.nvim_buf_line_count(0)), 0 })
  vim.cmd("normal! zz")

  if moved then
    vim.notify(("%s moved from line %d to %d"):format(ref.path, ref.line, line), vim.log.levels.INFO)
  end
  return true
end

--- The markdown for a capture of the current buffer position or selection.
--- @param root string workbook root the path is made relative to
--- @return table lines
function M.capture(root, opts)
  opts = opts or {}
  local resolve = require("notes-ui.workbooks").resolve
  root = resolve(root)
  local path = resolve(vim.api.nvim_buf_get_name(0))
  local rel = path
  if path:sub(1, #root + 1) == root .. "/" then
    rel = path:sub(#root + 2)
  end

  local from, to = opts.from, opts.to
  if not from then
    from = vim.api.nvim_win_get_cursor(0)[1]
    to = from
    -- A blank line makes a dead reference: no anchor, so nothing to find it
    -- again with. Walk down to the first line with something on it.
    local total = vim.api.nvim_buf_line_count(0)
    while from < total and vim.trim(vim.api.nvim_buf_get_lines(0, from - 1, from, false)[1] or "") == "" do
      from = from + 1
      to = from
    end
  end

  local body = vim.api.nvim_buf_get_lines(0, from - 1, to, false)
  local lines = { ("- `%s:%d` — "):format(rel, from) }

  -- One line: the anchor is enough, and a one-line code block is noise.
  -- Several: the anchor is the first line and the block carries the rest.
  table.insert(lines, "  > " .. vim.trim(body[1] or ""))
  if #body > 1 then
    table.insert(lines, "")
    table.insert(lines, "  ```" .. (vim.bo.filetype or ""))
    for _, line in ipairs(body) do
      table.insert(lines, "  " .. line)
    end
    table.insert(lines, "  ```")
  end
  return lines
end

return M
