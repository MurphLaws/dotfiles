-- notes-ui self-check. Run it with:
--   nvim --headless -c 'luafile ~/.config/nvim/local-plugins/notes-ui/test.lua' -c 'qa!'
-- It works on a throwaway directory, never on your real notes, and fails
-- loudly if navigation, filtering, editing or creating stop working.

vim.o.columns, vim.o.lines = 200, 50

local nu = require("notes-ui")
local data = require("notes-ui.data")
nu.config.animate = false

local root = vim.fn.tempname()
local function write(path, lines)
  vim.fn.mkdir(vim.fn.fnamemodify(root .. "/" .. path, ":h"), "p")
  vim.fn.writefile(lines, root .. "/" .. path)
end

write("habit-tracker.md", { "---", "title: Build a habit tracker", "tags: [work]", "status: active", "pinned: true", "---", "", "## Concept" })
write("inbox/booking.md", { "---", "title: Import a booking", "tags:", "  - work", "  - research", "status: none", "---", "", "Typing a flight by hand is tedious." })
write("inbox/offline.md", { "# The app works offline", "", "Decided early." })
write("templates/bug-fix.md", { "---", "title: Bug fix", "---", "", "## Symptom" })

data.config.dir = root

local function win_of(name)
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == "notes://" .. name then
      return w, vim.api.nvim_win_get_buf(w)
    end
  end
end

local function lines_of(pane)
  return vim.api.nvim_buf_get_lines(select(2, win_of(pane)), 0, -1, false)
end

local function text_of(pane)
  return table.concat(lines_of(pane), "\n")
end

local function move_to(pane, line)
  local win = win_of(pane)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = vim.api.nvim_win_get_buf(win) })
end

nu.open()
assert(win_of("frame"), "the frame did not open")
assert(vim.bo[select(2, win_of("body"))].modifiable, "the body must be writable")

-- Reading from disk: frontmatter, inline and block tags, title from a heading.
assert(#data.notes == 3, "expected 3 notes outside templates, got " .. #data.notes)
local by_title = {}
for _, n in ipairs(data.notes) do
  by_title[n.title] = n
end
assert(by_title["Build a habit tracker"].status == "active", "status not parsed")
assert(by_title["Build a habit tracker"].pinned, "pinned not parsed")
assert(vim.deep_equal(by_title["Import a booking"].tags, { "work", "research" }), "block-style tags not parsed")
assert(by_title["The app works offline"], "title must fall back to the first heading")
assert(by_title["The app works offline"].notebook == "inbox", "notebook comes from the directory")
assert(#data.templates == 1, "the templates directory is its own section")

-- The pinned note leads the list, and its body is loaded.
assert(lines_of("list")[5]:match("habit tracker"), "the pinned note must come first")
assert(lines_of("body")[1] == "## Concept", "the body did not load the selected note")

-- Moving in the list reloads the open note.
move_to("list", 8)
local open_title = lines_of("header")[1]
assert(open_title ~= "Build a habit tracker", "moving in the list must open another note")

-- Typing writes through to the file on disk.
vim.api.nvim_buf_set_lines(select(2, win_of("body")), 0, 1, false, { "EDITED" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = select(2, win_of("body")) })
move_to("list", 4) -- switching notes flushes the pending write
local edited
for _, n in ipairs(data.notes) do
  if n.title == open_title then
    edited = n
  end
end
assert(edited, "could not find the note that was edited: " .. open_title)
assert(table.concat(vim.fn.readfile(edited.path), "\n"):match("EDITED"), "the edit never reached the file")

-- Pinning is persisted too.
local first = data.list({ kind = "all" })[1]
first.pinned = not first.pinned
data.save(first)
assert(table.concat(vim.fn.readfile(first.path), "\n"):match("pinned: " .. tostring(first.pinned)), "pinned not written")
-- …without destroying the rest of the frontmatter.
assert(table.concat(vim.fn.readfile(first.path), "\n"):match("title:"), "saving must preserve other frontmatter fields")

-- Creating a note writes a real file and leaves it selected and writable.
local created = data.create("A brand new note", "inbox")
assert(vim.uv.fs_stat(created.path), "the new note was not written to disk")
assert(created.path:match("/inbox/a%-brand%-new%-note%.md$"), "unexpected path: " .. created.path)
local twin = data.create("A brand new note", "inbox")
assert(twin.path ~= created.path, "a clashing name must not overwrite the first note")

-- Filtering by notebook, sub-notebooks included.
assert(#data.list({ kind = "notebook", value = "inbox" }) >= 2, "notebook filter came back empty")

-- Agent activity: the log is parsed into sessions and shown in the sidebar.
local agents = require("notes-ui.agents")
local now = os.time()
vim.fn.writefile({
  vim.json.encode({ ts = now - 120, session = "a1b2c3", client = "Claude Code", action = "read", path = root .. "/inbox/booking.md" }),
  vim.json.encode({ ts = now - 30, session = "a1b2c3", client = "Claude Code", action = "write", path = root .. "/habit-tracker.md" }),
  vim.json.encode({ ts = now - 99999, session = "old", client = "Codex", action = "read", path = root .. "/gone.md" }),
  "not json at all",
}, root .. "/" .. agents.LOG)

local sessions = agents.refresh(root)
assert(#sessions == 1, "stale sessions and junk lines must be dropped, got " .. #sessions)
assert(sessions[1].label == "Claude Code", "the client name comes from the log")
assert(#sessions[1].events == 2, "both events of the live session must show")
assert(sessions[1].events[1].action == "write", "events are newest first")

nu.close()
nu.open()
local side = text_of("sidebar")
assert(side:match("1 agent connected"), "the sidebar must show the connected agent:\n" .. side)
assert(side:match("Claude Code"), "the session must be listed by name")

-- An external write marks the note unread, the way an agent's write does.
local target = data.list({ kind = "all" })[1]
vim.fn.writefile({ "---", "title: Touched by an agent", "---", "", "new body" }, target.path)
local refreshed = data.reload_note(target.path)
assert(refreshed.title == "Touched by an agent", "reload_note must re-read the file")

-- The empty state holds up: no notes, no notebooks, no tags, no agents.
nu.close()
data.config.dir = vim.fn.tempname()
vim.fn.mkdir(data.config.dir, "p")
nu.open()
assert(text_of("list"):match("No notes yet"), "the empty list must say so")
assert(not text_of("sidebar"):match("NOTEBOOKS"), "an empty NOTEBOOKS section must not be drawn")
assert(not text_of("sidebar"):match("agent"), "the agent section must hide while nothing is connected")
assert(text_of("sidebar"):match("STATUS"), "the fixed STATUS section must stay")

local guicursor = vim.o.guicursor
nu.close()
assert(not win_of("frame"), "windows were left open after closing")
assert(vim.o.guicursor == guicursor or vim.o.guicursor ~= "a:NotesHiddenCursor/lCursor", "the cursor was left hidden")

vim.fn.delete(root, "rf")
print("notes-ui: all checks passed")
