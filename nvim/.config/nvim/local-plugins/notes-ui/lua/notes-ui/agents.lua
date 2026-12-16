-- Agent activity: who touched your notes, and when.
--
-- Inkdrop learns this from its own MCP server, because its notes live in a
-- database no one else can reach. Over plain files there is nothing to serve:
-- Claude Code already reads and writes them. What is missing is the
-- *observability*, and that comes from two sources:
--
--   1. The filesystem. A recursive watcher on the notes directory catches
--      every write the panel did not make itself — an agent, a git pull, a
--      sync client. Those notes get the amber dot and a flash in the list.
--
--   2. An activity log, for attribution. A Claude Code PostToolUse hook
--      appends one JSON object per tool call to <dir>/.agent-activity.jsonl:
--
--        {"ts":1765831200,"session":"a1b2c3","client":"Claude Code",
--         "action":"write","path":"/abs/path/note.md"}
--
--      That is what fills the "N agents connected" section in the sidebar.
--      Without the hook the watcher still works; you just lose the names.
--
-- The hook script ships with the plugin: see hooks/agent-activity.sh.

local M = {}

M.LOG = ".agent-activity.jsonl"
M.SESSION_TIMEOUT = 30 * 60 -- a session with no activity for 30 min is gone
M.MAX_EVENTS = 5 -- events kept per session, newest first

M.sessions = {}

local watcher, log_watcher, on_change
local claimed = {} -- path -> timestamp of a write we made ourselves

-- Called right before the panel writes a file, so the watcher can tell our
-- own echo apart from an agent's write.
function M.claim(path)
  claimed[path] = vim.uv.now()
end

local function is_ours(path)
  local at = claimed[path]
  if at and vim.uv.now() - at < 2000 then
    return true
  end
  claimed[path] = nil
  return false
end

-- ------------------------------------------------------------- activity log

local function read_log(dir)
  local path = dir .. "/" .. M.LOG
  if not vim.uv.fs_stat(path) then
    return {}
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return {}
  end

  -- Only the tail matters; the log is append-only and can grow forever.
  local from = math.max(1, #lines - 500)
  local now, by_session, order = os.time(), {}, {}
  for i = from, #lines do
    local decoded, entry = pcall(vim.json.decode, lines[i])
    if decoded and type(entry) == "table" and entry.session and entry.ts then
      if now - entry.ts <= M.SESSION_TIMEOUT then
        local session = by_session[entry.session]
        if not session then
          session = { client = entry.client or "agent", label = entry.client or "Agent", events = {} }
          by_session[entry.session] = session
          table.insert(order, session)
        end
        session.last_ts = math.max(session.last_ts or 0, entry.ts)
        table.insert(session.events, 1, {
          action = entry.action == "write" and "write" or "read",
          note = vim.fn.fnamemodify(entry.path or "", ":t:r"),
          path = entry.path,
          ts = entry.ts,
        })
      end
    end
  end

  local function ago(ts)
    local secs = os.time() - ts
    if secs < 60 then
      return "now"
    elseif secs < 3600 then
      return math.floor(secs / 60) .. "m"
    end
    return math.floor(secs / 3600) .. "h"
  end

  local sessions = {}
  for _, session in ipairs(order) do
    while #session.events > M.MAX_EVENTS do
      table.remove(session.events)
    end
    for _, ev in ipairs(session.events) do
      ev.when = ago(ev.ts)
    end
    session.last = ago(session.last_ts)
    table.insert(sessions, session)
  end
  table.sort(sessions, function(a, b)
    return (a.last_ts or 0) > (b.last_ts or 0)
  end)
  return sessions
end

-- Notes an agent touched in the last few seconds, as path -> "read"|"write".
-- A tool call is instantaneous, so there is no "started / finished" to read:
-- a recent event is the only honest signal that work is happening, and it is
-- what the spinner in the list runs on.
-- ponytail: a time window, not real progress. If the MCP server ever sends a
-- start/end pair, switch to that.
M.WORKING = 6

function M.working()
  local now, out = os.time(), {}
  for _, session in ipairs(M.sessions) do
    for _, ev in ipairs(session.events) do
      if ev.path and now - ev.ts <= M.WORKING then
        -- A write outranks a read in the same window: it is the louder event.
        if ev.action == "write" or not out[ev.path] then
          out[ev.path] = ev.action
        end
      end
    end
  end
  return out
end

function M.refresh(dir)
  M.sessions = read_log(dir)
  return M.sessions
end

-- ---------------------------------------------------------------- watching

-- `callback(kind, path)` with kind "note" (a markdown file changed under the
-- notes directory) or "log" (the activity log grew).
function M.start(dir, callback)
  M.stop()
  on_change = callback
  if vim.fn.isdirectory(dir) == 0 then
    return
  end

  M.refresh(dir)

  -- macOS coalesces filesystem events, so a burst can arrive as a single
  -- notification naming only one of the files that changed. Rather than trust
  -- the name, every event schedules one debounced sweep: refresh the sessions
  -- and replay whichever markdown paths we did see.
  local pending = {}
  local debounce = assert(vim.uv.new_timer())

  local function sweep()
    local paths = pending
    pending = {}
    M.refresh(dir)
    if on_change then
      on_change("log")
      for path in pairs(paths) do
        on_change("note", path)
      end
    end
  end

  watcher = vim.uv.new_fs_event()
  watcher:start(dir, { recursive = true }, function(err, filename)
    if err then
      return
    end
    if filename and filename:match("%.md$") then
      local path = filename:sub(1, 1) == "/" and filename or (dir .. "/" .. filename)
      if not is_ours(path) then
        pending[path] = true
      end
    end
    debounce:stop()
    debounce:start(150, 0, vim.schedule_wrap(sweep))
  end)

  log_watcher = debounce -- closed together with the watcher
end

function M.stop()
  for _, handle in ipairs({ watcher, log_watcher }) do
    if handle and not handle:is_closing() then
      handle:stop()
      handle:close()
    end
  end
  watcher, log_watcher, on_change = nil, nil, nil
  claimed = {}
end

return M
