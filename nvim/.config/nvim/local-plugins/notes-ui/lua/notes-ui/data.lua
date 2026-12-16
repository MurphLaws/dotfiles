-- The data layer: plain markdown files on disk.
--
-- Notebooks are directories, tags and status live in YAML frontmatter, and a
-- note is just a file. Nothing is stored anywhere else, so every other tool
-- you own — ripgrep, git, Claude Code — sees the same notes this UI does.
--
--   ~/notes-ui/
--     some-note.md            -- no notebook
--     travel/trip-plan.md     -- notebook "travel"
--     travel/maps/places.md   -- notebook "travel/maps", shown nested
--     templates/bug-fix.md    -- the Templates section
--
-- Frontmatter of a note created here:
--
--   ---
--   title: Build a habit tracker
--   tags: []
--   status: none
--   id: 3f9a2c71
--   ---
--
-- ACCESS. An agent sees nothing in this vault by default. You hand a note over
-- by copying its reference (`y` in the list) and pasting it into the agent's
-- chat; that reference is the grant. The first client to use it claims the
-- note, and from then on only that client can read or write it — a note you
-- handed to Copilot stays invisible to Claude, and the other way round. `x`
-- takes it back.
--
-- The grants live in <vault>/.agent-grants.json, keyed by the note `id`, so
-- they survive renames and moves. The MCP server is the only thing that reads
-- them; this module writes them and shows them.
--
-- Existing frontmatter is never rewritten wholesale: saving only touches the
-- `status` and `pinned` lines, which are the only fields this UI mutates.
-- Everything else in the block (id, aliases, tags, whatever you keep there)
-- is written back verbatim.

local M = {}

-- The notes directory is a dedicated one on purpose. Pointing this at an
-- existing vault means every note in it becomes editable (and auto-saved)
-- from the panel, which is not something a plugin should decide for you.
-- Change it in the lazy spec, deliberately.
M.config = {
  dir = vim.fn.expand("~/notes-ui"),
  templates_dir = "templates", -- relative to dir; shown as the Templates section
  ignore = { "%.git", "%.trash", "node_modules" },
}

M.notes = {}
M.notebooks = {}
M.tags = {}
M.agents = {}

-- The four statuses are fixed: they are the workflow, not user data.
M.statuses = {
  { key = "active", label = "Active", icon = nil, hl = "NotesStatusActive" },
  { key = "onHold", label = "On Hold", icon = nil, hl = "NotesStatusOnHold" },
  { key = "completed", label = "Completed", icon = nil, hl = "NotesStatusCompleted" },
  { key = "dropped", label = "Dropped", icon = nil, hl = "NotesStatusDropped" },
}

do -- icons are injected here so this file stays free of glyphs
  local icons = require("notes-ui.icons")
  local by_key = { active = icons.active, onHold = icons.on_hold, completed = icons.completed, dropped = icons.dropped }
  for _, st in ipairs(M.statuses) do
    st.icon = by_key[st.key]
  end
end

-- --------------------------------------------------------------- frontmatter

-- Returns the frontmatter lines (without the --- fences), the body lines, and
-- a table of the scalar fields we care about.
local function split_note(lines)
  local front, body, fields = {}, lines, {}
  if lines[1] == "---" then
    for i = 2, #lines do
      if lines[i] == "---" then
        front = vim.list_slice(lines, 2, i - 1)
        body = vim.list_slice(lines, i + 1, #lines)
        break
      end
    end
  end

  local in_tags = false
  for _, line in ipairs(front) do
    local key, value = line:match("^(%w[%w_-]*):%s*(.*)$")
    if key then
      in_tags = false
      if key == "title" then
        fields.title = value:gsub('^"(.*)"$', "%1")
      elseif key == "status" then
        fields.status = value
      elseif key == "pinned" then
        fields.pinned = value == "true"
      elseif key == "id" then
        fields.id = value
      elseif key == "tags" then
        fields.tags = {}
        local inline = value:match("^%[(.*)%]$")
        if inline then
          for tag in inline:gmatch("[^,%s][^,]*") do
            table.insert(fields.tags, vim.trim(tag))
          end
        else
          in_tags = true -- block style: the "- tag" lines follow
        end
      end
    elseif in_tags then
      local tag = line:match("^%s*%-%s*(.+)$")
      if tag then
        table.insert(fields.tags, vim.trim(tag))
      end
    end
  end

  -- Drop the blank lines the fence leaves behind.
  while body[1] == "" do
    table.remove(body, 1)
  end
  return front, body, fields
end

-- Replaces `key` in the frontmatter lines, appending it when missing.
local function set_front(front, key, value)
  for i, line in ipairs(front) do
    if line:match("^" .. key .. ":") then
      front[i] = key .. ": " .. value
      return
    end
  end
  table.insert(front, key .. ": " .. value)
end

-- ---------------------------------------------------------------- reading

local function ignored(name)
  for _, pattern in ipairs(M.config.ignore) do
    if name:match("^" .. pattern .. "$") then
      return true
    end
  end
  return name:sub(1, 1) == "."
end

local function relative_age(mtime)
  local days = math.floor((os.time() - mtime) / 86400)
  if days <= 0 then
    return "today"
  elseif days == 1 then
    return "yesterday"
  elseif days < 7 then
    return days .. " days ago"
  elseif days < 30 then
    local weeks = math.floor(days / 7)
    return weeks == 1 and "1 week ago" or weeks .. " weeks ago"
  elseif days < 365 then
    local months = math.floor(days / 30)
    return months == 1 and "1 month ago" or months .. " months ago"
  end
  return math.floor(days / 365) .. "y ago"
end

local function humanize(filename)
  return (filename:gsub("[-_]", " "):gsub("^%l", string.upper))
end

local function read_note(path, notebook)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return nil
  end
  local front, body, fields = split_note(lines)
  local stat = vim.uv.fs_stat(path) or { mtime = { sec = os.time() } }

  local title = fields.title
  if not title then
    for _, line in ipairs(body) do
      title = line:match("^#%s+(.+)$")
      if title then
        break
      end
    end
  end

  return {
    path = path,
    id = path,
    title = title or humanize(vim.fn.fnamemodify(path, ":t:r")),
    notebook = notebook,
    tags = fields.tags or {},
    status = fields.status or "none",
    pinned = fields.pinned or false,
    note_id = fields.id,
    unread = false,
    mtime = stat.mtime.sec,
    -- Seconds are too coarse to tell two writes apart: your save and an
    -- agent's write land inside the same second all the time. The nanosecond
    -- half is what the conflict check and the watcher sweep actually read.
    mtime_ns = stat.mtime.nsec or 0,
    date = relative_age(stat.mtime.sec),
    front = front,
    body = #body > 0 and body or { "" },
  }
end

-- Walks the notes directory once and rebuilds notes, notebooks and tags.
function M.load()
  M.notes, M.notebooks, M.tags = {}, {}, {}
  local root = M.config.dir
  if vim.fn.isdirectory(root) == 0 then
    return
  end

  local tag_set, templates = {}, {}

  local function walk(dir, relative, depth)
    local entries = vim.fn.readdir(dir) or {}
    table.sort(entries)
    for _, name in ipairs(entries) do
      local path = dir .. "/" .. name
      if vim.fn.isdirectory(path) == 1 then
        if not ignored(name) then
          local rel = relative == "" and name or (relative .. "/" .. name)
          if rel ~= M.config.templates_dir then
            table.insert(M.notebooks, { name = rel, label = name, depth = depth })
          end
          walk(path, rel, depth + 1)
        end
      elseif name:match("%.md$") and not ignored(name) then
        local note = read_note(path, relative)
        if note then
          if relative == M.config.templates_dir then
            table.insert(templates, note)
          else
            table.insert(M.notes, note)
            for _, tag in ipairs(note.tags) do
              tag_set[tag] = true
            end
          end
        end
      end
    end
  end

  walk(root, "", 0)
  M.templates = templates

  table.sort(M.notes, function(a, b)
    return a.mtime > b.mtime
  end)
  for tag in pairs(tag_set) do
    table.insert(M.tags, tag)
  end
  table.sort(M.tags)
end

-- Re-reads a single file after something outside the UI touched it, and
-- returns the refreshed note (nil if the file is gone, in which case the note
-- is dropped from the list).
function M.reload_note(path)
  local relative = path:sub(#M.config.dir + 2)
  local dir = vim.fn.fnamemodify(relative, ":h")
  local notebook = dir == "." and "" or dir

  local fresh = vim.uv.fs_stat(path) and read_note(path, notebook) or nil
  for i, note in ipairs(M.notes) do
    if note.path == path then
      if not fresh then
        table.remove(M.notes, i)
        return nil
      end
      fresh.unread = note.unread
      M.notes[i] = fresh
      return fresh
    end
  end
  if fresh then
    table.insert(M.notes, 1, fresh)
  end
  return fresh
end

-- ---------------------------------------------------------------- writing

local function slug(title)
  local s = title:lower():gsub("[^%w%s-]", ""):gsub("%s+", "-"):gsub("%-+", "-")
  return (s:gsub("^-", ""):gsub("-$", ""))
end

-- Serializes a note back to its file, preserving every frontmatter field it
-- did not come to change.
-- Timestamp of the file as it is on disk right now: seconds plus nanoseconds.
local function stamp(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return nil
  end
  return stat.mtime.sec, stat.mtime.nsec or 0
end

-- Has the file moved since we read it? `nil` means it is gone.
function M.disk_changed(note)
  local sec, nsec = stamp(note.path)
  if not sec then
    return nil
  end
  return sec ~= note.mtime or nsec ~= (note.mtime_ns or 0)
end

-- Stricter: the file is *newer*, so writing our copy would erase someone
-- else's work.
function M.disk_newer(note)
  local sec, nsec = stamp(note.path)
  if not sec then
    return false
  end
  return sec > note.mtime or (sec == note.mtime and nsec > (note.mtime_ns or 0))
end

-- Writes the note. Returns false — and writes nothing — when the file moved
-- on disk since we last read it: that is an agent (or a sync client) having
-- written into the note, and the panel's pending save would erase the whole
-- thing. The disk wins; the caller reloads and says so.
function M.save(note)
  if note.mtime and M.disk_newer(note) then
    return false
  end
  local front = vim.deepcopy(note.front or {})
  set_front(front, "status", note.status or "none")
  set_front(front, "pinned", tostring(note.pinned or false))
  if note.note_id then
    set_front(front, "id", note.note_id)
  end

  local lines = { "---" }
  vim.list_extend(lines, front)
  table.insert(lines, "---")
  table.insert(lines, "")
  vim.list_extend(lines, note.body or { "" })

  vim.fn.mkdir(vim.fn.fnamemodify(note.path, ":h"), "p")
  require("notes-ui.agents").claim(note.path) -- so the watcher ignores the echo
  vim.fn.writefile(lines, note.path)
  -- From the file, not the clock: the watcher sweep compares timestamps, and
  -- a drift here would flag our own save as an agent's write.
  local sec, nsec = stamp(note.path)
  note.mtime, note.mtime_ns = sec or os.time(), nsec or 0
  note.date = relative_age(note.mtime)
  return true
end

-- Creates an empty note in `notebook` (a path relative to the notes dir, or
-- "" for the root) and returns it. Never overwrites: a clashing name gets a
-- numeric suffix.
function M.create(title, notebook)
  local dir = M.config.dir .. (notebook ~= "" and ("/" .. notebook) or "")
  vim.fn.mkdir(dir, "p")

  local base = slug(title)
  if base == "" then
    base = "untitled"
  end
  local path = dir .. "/" .. base .. ".md"
  local n = 2
  while vim.uv.fs_stat(path) do
    path = ("%s/%s-%d.md"):format(dir, base, n)
    n = n + 1
  end

  local note = {
    path = path,
    id = path,
    title = title,
    notebook = notebook,
    tags = {},
    status = "none",
    pinned = false,
    unread = false,
    mtime = os.time(),
    date = "today",
    note_id = M.new_id(),
    front = { "title: " .. title, "tags: []" },
    body = { "" },
  }
  M.save(note)
  table.insert(M.notes, 1, note)
  return note
end

-- A notebook is just a directory, so creating one is a mkdir and deleting one
-- is an rmdir. Deleting refuses unless the directory is empty: notes are
-- never destroyed here, that is what the trash is for.
function M.create_notebook(name)
  local dir = M.config.dir .. "/" .. name
  if vim.uv.fs_stat(dir) then
    return false, "that notebook already exists"
  end
  vim.fn.mkdir(dir, "p")
  return true
end

function M.delete_notebook(name)
  local dir = M.config.dir .. "/" .. name
  if vim.fn.isdirectory(dir) == 0 then
    return false, "no such notebook"
  end
  local entries = vim.fn.readdir(dir) or {}
  if #entries > 0 then
    return false, ("%s is not empty — move or trash its %d item%s first")
      :format(name, #entries, #entries == 1 and "" or "s")
  end
  if vim.fn.delete(dir, "d") ~= 0 then
    return false, "could not remove the directory"
  end
  return true
end

-- Moves a note to .trash/ instead of deleting it. Nothing is ever removed.
function M.trash(note)
  local relative = note.path:sub(#M.config.dir + 2)
  local target = M.config.dir .. "/.trash/" .. relative
  vim.fn.mkdir(vim.fn.fnamemodify(target, ":h"), "p")
  if vim.uv.fs_stat(target) then
    target = target:gsub("%.md$", "-" .. os.time() .. ".md")
  end
  os.rename(note.path, target)
  for i, n in ipairs(M.notes) do
    if n.path == note.path then
      table.remove(M.notes, i)
      break
    end
  end
  return target
end

-- Moves a note to another notebook: the notebook *is* the directory, so this
-- is a rename on disk.
function M.move(note, notebook)
  local dir = M.config.dir .. (notebook ~= "" and ("/" .. notebook) or "")
  vim.fn.mkdir(dir, "p")
  local target = dir .. "/" .. vim.fn.fnamemodify(note.path, ":t")
  if target == note.path then
    return note
  end
  os.rename(note.path, target)
  note.path, note.id, note.notebook = target, target, notebook
  return note
end

-- Changes the displayed title. The file name is left alone on purpose: links
-- to the note keep working, and the title lives in the frontmatter anyway.
function M.rename(note, title)
  note.title = title
  local front = vim.deepcopy(note.front or {})
  set_front(front, "title", title)
  note.front = front
  M.save(note)
end

function M.set_tags(note, tags)
  note.tags = tags
  local front = {}
  local skipping = false
  for _, line in ipairs(note.front or {}) do
    if line:match("^tags:") then
      skipping = true
    elseif skipping and line:match("^%s*%-%s") then
      -- sigue siendo parte de la lista de tags en bloque
    else
      skipping = false
      table.insert(front, line)
    end
  end
  table.insert(front, "tags: [" .. table.concat(tags, ", ") .. "]")
  note.front = front
  M.save(note)
end

-- ── Agent grants ───────────────────────────────────────────────────────────
-- The grant file is the shared state between this panel and the MCP server.
-- Shape:  { ["3f9a2c71"] = { client = "Claude Code" | vim.NIL, at = 1797… } }
-- A grant with no client yet is pending: the next client to present the
-- reference claims it.

local function grants_path()
  return M.config.dir .. "/.agent-grants.json"
end

function M.grants()
  local path = grants_path()
  if not vim.uv.fs_stat(path) then
    return {}
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  return (ok and type(decoded) == "table") and decoded or {}
end

local function write_grants(grants)
  vim.fn.mkdir(M.config.dir, "p")
  vim.fn.writefile(vim.split(vim.json.encode(grants), "\n"), grants_path())
end

-- Eight hex characters: short enough to paste into a chat, wide enough that
-- guessing one is not a way in.
function M.new_id()
  return ("%08x"):format(math.random(0, 0xFFFFFFFF))
end

-- Gives the note an id if it has none. Ids are only minted when a note is
-- handed over, so an untouched vault carries no identifiers at all.
local function ensure_id(note)
  if not note.note_id then
    note.note_id = M.new_id()
    M.save(note)
  end
  return note.note_id
end

--- Hands a note to whichever agent uses the reference first.
--- @return string the reference to paste into the agent's chat
function M.share(note)
  local id = ensure_id(note)
  local grants = M.grants()
  grants[id] = { client = vim.NIL, at = os.time() }
  write_grants(grants)
  return "note:" .. id
end

--- Takes the note back from whoever holds it.
function M.revoke(note)
  if not note.note_id then
    return
  end
  local grants = M.grants()
  grants[note.note_id] = nil
  write_grants(grants)
end

--- nil when nobody holds it, "pending" while waiting for the first client, or
--- the client's name once claimed.
--- @param grants table|nil las concesiones ya leídas, para no releer el
---   archivo una vez por nota al repintar la lista
function M.holder(note, grants)
  if not note.note_id then
    return nil
  end
  local grant = (grants or M.grants())[note.note_id]
  if not grant then
    return nil
  end
  if grant.client == nil or grant.client == vim.NIL then
    return "pending"
  end
  return grant.client
end

-- All tags in use, with how many notes carry each one.
function M.tag_counts()
  local counts = {}
  for _, note in ipairs(M.notes) do
    for _, tag in ipairs(note.tags) do
      counts[tag] = (counts[tag] or 0) + 1
    end
  end
  return counts
end

-- ---------------------------------------------------------------- querying

function M.count(filter)
  if filter and filter.kind == "agent" and not filter.grants then
    filter = vim.tbl_extend("force", filter, { grants = M.grants() })
  end
  local n = 0
  for _, note in ipairs(M.notes) do
    if M.matches(note, filter) then
      n = n + 1
    end
  end
  return n
end

-- Matches a written query against a note. Same language as the MCP server:
--
--   tag:godot status:active "doble salto" -tag:archivo
--
-- A bare term searches title and body; a leading `-` negates any term.
-- Splits a query into terms, honouring quotes, so `title:"double jump"` or
-- `"no comments"` count as a single term.
local function tokenize(query)
  local terms, i = {}, 1
  while i <= #query do
    local char = query:sub(i, i)
    if char:match("%s") then
      i = i + 1
    else
      local term = ""
      while i <= #query and not query:sub(i, i):match("%s") do
        if query:sub(i, i) == '"' then
          local close = query:find('"', i + 1, true) or #query + 1
          term = term .. query:sub(i + 1, close - 1)
          i = close + 1
        else
          term = term .. query:sub(i, i)
          i = i + 1
        end
      end
      if term ~= "" then
        table.insert(terms, term)
      end
    end
  end
  return terms
end

local function matches_query(note, query)
  for _, raw in ipairs(tokenize(query)) do
    local negated = raw:sub(1, 1) == "-"
    local term = negated and raw:sub(2) or raw
    local key, value = term:match("^(%w+):(.+)$")
    local hit

    if key == "tag" then
      hit = vim.tbl_contains(note.tags, value)
    elseif key == "book" or key == "notebook" then
      hit = note.notebook == value or vim.startswith(note.notebook, value .. "/")
    elseif key == "status" then
      hit = note.status == value
    elseif key == "title" then
      hit = note.title:lower():find(value:lower(), 1, true) ~= nil
    elseif key == "pinned" then
      hit = note.pinned == (value == "true")
    else
      local needle = term:lower()
      hit = note.title:lower():find(needle, 1, true) ~= nil
        or table.concat(note.body, "\n"):lower():find(needle, 1, true) ~= nil
    end

    if hit == negated then
      return false
    end
  end
  return true
end

-- A filter is { kind = "all"|"notebook"|"status"|"tag"|"query"|"templates", value = ... }.
-- A notebook matches its sub-notebooks too, the way a collapsed notebook does
-- in Inkdrop.
function M.matches(note, filter)
  if not filter or filter.kind == "all" then
    return true
  elseif filter.kind == "notebook" then
    return note.notebook == filter.value or vim.startswith(note.notebook, filter.value .. "/")
  elseif filter.kind == "status" then
    return note.status == filter.value
  elseif filter.kind == "tag" then
    return vim.tbl_contains(note.tags, filter.value)
  elseif filter.kind == "query" then
    return matches_query(note, filter.value)
  elseif filter.kind == "agent" then
    return M.holder(note, filter.grants) ~= nil
  end
  return false
end

-- Pinned first; within each group, most recently modified first.
function M.list(filter)
  if filter and filter.kind == "agent" and not filter.grants then
    filter = vim.tbl_extend("force", filter, { grants = M.grants() })
  end
  if filter and filter.kind == "templates" then
    return M.templates or {}
  end
  local pinned, rest = {}, {}
  for _, note in ipairs(M.notes) do
    if M.matches(note, filter) then
      table.insert(note.pinned and pinned or rest, note)
    end
  end
  return vim.list_extend(pinned, rest)
end

function M.status_of(key)
  for _, s in ipairs(M.statuses) do
    if s.key == key then
      return s
    end
  end
end

return M
