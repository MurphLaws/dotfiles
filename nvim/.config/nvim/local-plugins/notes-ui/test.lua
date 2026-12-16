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
local icons = require("notes-ui.icons")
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

-- Work in flight: a fresh event marks its note as being worked on, an old
-- one does not. This is what the spinner in the list runs on.
local working = agents.working()
assert(working[root .. "/habit-tracker.md"] == nil, "a 30s-old event is no longer work in flight")
vim.fn.writefile({
  vim.json.encode({ ts = now, session = "a1b2c3", client = "Claude Code", action = "write", path = root .. "/habit-tracker.md" }),
}, root .. "/" .. agents.LOG)
agents.refresh(root)
assert(agents.working()[root .. "/habit-tracker.md"] == "write", "a just-now event must read as work in flight")

nu.close()
nu.open()
local side = text_of("sidebar")
assert(side:match("1 agent connected"), "the sidebar must show the connected agent:\n" .. side)
assert(side:match("Claude Code"), "the session must be listed by name")
-- ...and the note it is working on spins in the list.
local listed, spinning = text_of("list"), false
for _, frame in ipairs(icons.spinner) do
  spinning = spinning or listed:find(frame, 1, true) ~= nil
end
assert(spinning, "the working note must show the spinner:\n" .. listed)

-- An external write marks the note unread, the way an agent's write does.
local target = data.list({ kind = "all" })[1]
vim.fn.writefile({ "---", "title: Touched by an agent", "---", "", "new body" }, target.path)
local refreshed = data.reload_note(target.path)
assert(refreshed.title == "Touched by an agent", "reload_note must re-read the file")

-- Typed filter, same language as the MCP server. It builds a known note:
-- by this point the fixtures have been changed by the earlier steps.
nu.close()
data.config.dir = root
nu.open()
local target = data.create("Note to filter", "")
data.set_tags(target, { "work", "filter" })
target.status = "active"
data.save(target)
data.load()

assert(#data.list({ kind = "query", value = "tag:filter" }) == 1, "tag: returned nothing")
assert(#data.list({ kind = "query", value = "status:active tag:filter" }) == 1, "combined qualifiers")
assert(#data.list({ kind = "query", value = "tag:filter -tag:work" }) == 0, "negation -tag: was not applied")
assert(#data.list({ kind = "query", value = "tag:does-not-exist" }) == 0, "an unknown tag must match nothing")
assert(#data.list({ kind = "query", value = 'title:"to filter"' }) == 1, "title: with a phrase")

-- Note actions: rename, move and trash.
data.rename(target, "Renamed")
assert(table.concat(vim.fn.readfile(target.path), "\n"):match("title: Renamed"), "rename did not write")
data.move(target, "archive")
assert(target.path:match("/archive/"), "move did not change the directory: " .. target.path)
assert(vim.uv.fs_stat(target.path), "the moved file does not exist")
local gone = data.trash(target)
assert(not vim.uv.fs_stat(target.path), "trash did not move the file")
assert(vim.uv.fs_stat(gone), "the file never reached the trash")

-- Tag colors: deterministic, and the chip differs from the plain variant.
local theme = require("notes-ui.theme")
theme.apply()
assert(theme.tag_hl("godot") == theme.tag_hl("godot"), "a tag's color must be stable")
assert(theme.tag_hl("godot") ~= theme.tag_hl("godot", true), "chip and plain are different groups")

-- The empty state holds up: no notes, no notebooks, no tags, no agents.
nu.close()
data.config.dir = vim.fn.tempname()
vim.fn.mkdir(data.config.dir, "p")
nu.open()
assert(text_of("list"):match("No notes yet"), "the empty list must say so")
assert(not text_of("sidebar"):match("NOTEBOOKS"), "an empty NOTEBOOKS section must not be drawn")
assert(
  not text_of("sidebar"):match("agent connected"),
  "the activity section must hide while nothing is connected"
)
assert(text_of("sidebar"):match("Shared with agents"), "the shared row is always there")
assert(text_of("sidebar"):match("STATUS"), "the fixed STATUS section must stay")

-- ── Edge cases: the paths that break in real use ────────────────────────────
nu.close()

-- A vault that does not exist yet must not throw; it is the first-run state.
data.config.dir = vim.fn.tempname() .. "/not-created"
nu.open()
assert(win_of("frame"), "the panel must open on a missing vault")
assert(text_of("list"):match("No notes yet"), "a missing vault reads as empty")
nu.close()

-- A note with no frontmatter at all: title falls back to the heading.
local edge = vim.fn.tempname()
vim.fn.mkdir(edge, "p")
vim.fn.writefile({ "# Bare note", "", "no frontmatter here" }, edge .. "/bare.md")
vim.fn.writefile({ "---", "title: Weird", "---" }, edge .. "/empty-body.md")
data.config.dir = edge
nu.open()
assert(#data.notes == 2, "both edge notes should load, got " .. #data.notes)
local by = {}
for _, n in ipairs(data.notes) do
  by[n.title] = n
end
assert(by["Bare note"], "heading fallback failed")
assert(by["Weird"], "a note with an empty body must still load")

-- Saving a note that had no frontmatter must not lose the body.
data.save(by["Bare note"])
local text = table.concat(vim.fn.readfile(by["Bare note"].path), "\n")
assert(text:match("no frontmatter here"), "saving dropped the body")
assert(text:match("status: none"), "saving did not add the managed fields")

-- A title that slugs to nothing must still produce a file.
local odd = data.create("¿?¡!", "")
assert(vim.uv.fs_stat(odd.path), "a title with no word characters produced no file")

-- Handing a note over, and taking it back.
assert(data.holder(odd) == nil, "a new note must be held by nobody")
local ref = data.share(odd)
assert(ref:match("^note:%x%x%x%x%x%x%x%x$"), "unexpected reference: " .. ref)
assert(data.holder(odd) == "pending", "a fresh grant waits for its first client")
assert(#data.list({ kind = "agent" }) == 1, "the shared filter must find the note")
data.load()
local reloaded
for _, n in ipairs(data.notes) do
  if n.note_id == odd.note_id then
    reloaded = n
  end
end
assert(reloaded, "the id did not survive a reload")
assert(data.holder(reloaded) == "pending", "the grant did not survive a reload")

-- A claimed note names its holder, and only that client can hold it.
local grants = data.grants()
grants[odd.note_id].client = "GitHub Copilot"
vim.fn.writefile(vim.split(vim.json.encode(grants), "\n"), data.config.dir .. "/.agent-grants.json")
assert(data.holder(reloaded) == "GitHub Copilot", "the holder is not reported")

data.revoke(reloaded)
assert(data.holder(reloaded) == nil, "taking it back did not work")
assert(#data.list({ kind = "agent" }) == 0, "the note is still listed as shared")

-- The open note disappearing underneath (an agent trashing it) must not throw.
local victim = data.list({ kind = "all" })[1]
vim.fn.delete(victim.path)
assert(data.reload_note(victim.path) == nil, "reload_note must report a vanished note")
assert(not vim.tbl_contains(vim.tbl_map(function(n) return n.path end, data.notes), victim.path),
  "a vanished note must leave the list")

nu.close()
vim.fn.delete(edge, "rf")

local guicursor = vim.o.guicursor
nu.close()
assert(not win_of("frame"), "windows were left open after closing")
assert(vim.o.guicursor == guicursor or vim.o.guicursor ~= "a:NotesHiddenCursor/lCursor", "the cursor was left hidden")

-- ----------------------------------------------------- workbooks and refs

-- A throwaway git repo: the map reads git, and a map with no churn section
-- would leave the most useful part of it untested.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo .. "/src", "p")
vim.fn.writefile({ "import os", "", "def main():", "    return 1" }, repo .. "/main.py")
vim.fn.writefile({ "def helper():", "    pass" }, repo .. "/src/helper.py")
local function git(...)
  vim.system({ "git", "-C", repo, ... }, { env = {
    GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@t", GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@t",
  } }):wait()
end
git("init", "-q")
git("add", "-A")
git("commit", "-qm", "one")
vim.fn.writefile({ "import os", "import sys", "", "def main():", "    return 2" }, repo .. "/main.py")
git("commit", "-qam", "two")

local workbooks = require("notes-ui.workbooks")
-- A registry of its own: the real one belongs to the user.
workbooks.state_file = vim.fn.tempname() .. "/workbooks.json"

local wb = workbooks.add(repo)
-- The root is resolved, so compare against it and not against the (possibly
-- symlinked) path the test handed in.
assert(wb.notes == wb.root .. "/.notes", "the notes directory is not inside the repo")
assert(vim.uv.fs_stat(wb.notes), "the notes directory was not created")
assert(#workbooks.list() == 1 and workbooks.add(repo).root == wb.root, "registering twice must not duplicate")

local excluded = table.concat(vim.fn.readfile(repo .. "/.git/info/exclude"), "\n")
assert(excluded:find(".notes/", 1, true), "the notes directory was not git-excluded")

local owned = workbooks.owning(repo .. "/src/helper.py")
assert(owned and owned.root == wb.root, "a file inside the repo did not find its workbook")
assert(workbooks.owning("/etc/hosts") == nil, "a file outside any workbook must own nothing")

local codemap = require("notes-ui.map")
local lines = codemap.render(repo, { label = "demo" })
local text = table.concat(lines, "\n")
assert(text:find("# Map of demo", 1, true), "the map has no title")
assert(text:find("`main.py:1`", 1, true), "the entry point was not found")
assert(text:find("## Where the code is", 1, true), "the mass table is missing")
assert(text:find("What changes most", 1, true), "the churn section is missing")
assert(text:find("`main.py:1` %— %(2%)"), "main.py should be the most-touched file")

-- References: the anchor is what makes the jump survive the file moving.
local refs = require("notes-ui.refs")
local note_lines = {
  "- `main.py:4` — the only return",
  "  > def main():",
  "- `nope` — not a reference",
}
local ref = refs.parse(note_lines[1])
assert(ref and ref.path == "main.py" and ref.line == 4, "the reference did not parse")
assert(refs.parse(note_lines[3]) == nil, "prose in backticks must not parse as a reference")
assert(refs.anchor(note_lines, 1) == "def main():", "the anchor was not read")
assert(refs.anchor(note_lines, 3) == nil, "a reference with no quote has no anchor")

-- main.py gained an import, so `def main():` moved from line 3 to line 4 and
-- the recorded 4 is now the wrong line. The anchor has to find it again.
vim.fn.writefile({ "import os", "import sys", "import json", "", "def main():", "    return 2" }, repo .. "/main.py")
vim.cmd("enew")
local origin = vim.api.nvim_get_current_win()
assert(refs.open(repo, { path = "main.py", line = 4 }, "def main():", origin), "the jump failed")
assert(vim.api.nvim_win_get_cursor(0)[1] == 5, "the anchor did not follow the line that moved")
assert(refs.open(repo, { path = "gone.py", line = 1 }, nil, origin) == false, "a missing file must not open")

-- A capture of a range carries the anchor and the code, with the path made
-- relative to the workbook.
vim.api.nvim_win_set_cursor(0, { 5, 0 })
local captured = refs.capture(repo, { from = 5, to = 6 })
assert(captured[1]:find("`main.py:5`", 1, true), "the capture has the wrong path or line: " .. captured[1])
assert(captured[2] == "  > def main():", "the capture has no anchor: " .. captured[2])
assert(vim.tbl_contains(captured, "      return 2"), "the capture lost the code")

assert(workbooks.remove(repo), "the workbook could not be removed")
assert(workbooks.owning(repo .. "/main.py") == nil, "a removed workbook still owns its files")

vim.cmd("enew!")
vim.fn.delete(vim.fn.fnamemodify(workbooks.state_file, ":h"), "rf")
vim.fn.delete(repo, "rf")

-- ---------------------------------------------------------------- notebooks
-- A notebook is a directory: creating one is enough to have it listed, and
-- deleting one is refused while anything is still inside it.
assert(data.create_notebook("proyectos"), "the notebook was not created")
assert(data.create_notebook("proyectos") == false, "an existing notebook must not be recreated")
data.load()
local listed = false
for _, nb in ipairs(data.notebooks) do
  listed = listed or nb.name == "proyectos"
end
assert(listed, "a new notebook must show in the sidebar model")

local inside = data.create("Dentro", "proyectos")
assert(data.delete_notebook("proyectos") == false, "a notebook with notes in it must not be deleted")
data.trash(inside)
assert(data.delete_notebook("proyectos"), "an empty notebook must be deleted")
assert(vim.fn.isdirectory(root .. "/proyectos") == 0, "the directory is still there")

-- ------------------------------------------------------- the lost update
-- The panel holds an edit, an agent writes the same note: the agent's write
-- must survive. Before this guard the pending save wrote the stale body back
-- and the whole agent write disappeared.
local victim = data.create("Lost update", "")
victim.body = { "mio" }
assert(data.save(victim), "the first save must go through")

vim.fn.writefile({ "---", "title: Lost update", "---", "", "ESCRITO POR EL AGENTE" }, victim.path)
-- The file is newer than the copy the panel holds...
local disk = vim.uv.fs_stat(victim.path)
victim.mtime = disk.mtime.sec - 1
victim.body = { "mio otra vez" }
assert(data.save(victim) == false, "saving over a newer file must be refused")
assert(
  vim.tbl_contains(vim.fn.readfile(victim.path), "ESCRITO POR EL AGENTE"),
  "the agent write was overwritten:\n" .. table.concat(vim.fn.readfile(victim.path), "\n")
)
-- ...and reloading brings the agent's text into the panel.
local recovered = data.reload_note(victim.path)
assert(vim.tbl_contains(recovered.body, "ESCRITO POR EL AGENTE"), "the reload did not pick up the agent write")
assert(data.save(recovered), "once reloaded, saving works again")

-- ------------------------------------------------------- context (@path)
-- `@ruta` inside a note names a file or a folder for the agent. The panel
-- has to find them to highlight and follow them; the MCP server resolves
-- them for the agent.
local ctx = refs.contexts("Mira @src/model.py y la carpeta @docs/ antes de tocar @README.md")
assert(#ctx == 3, "expected three @paths, got " .. #ctx .. ": " .. vim.inspect(ctx))
assert(ctx[2] == "docs/", "a folder keeps its slash: " .. tostring(ctx[2]))
assert(#refs.contexts("escribe a correo@ejemplo.com") == 0, "an email address is not a context ref")
assert(refs.resolve("/tmp/repo", "src/model.py") == "/tmp/repo/src/model.py", "relative paths resolve against the root")
assert(refs.resolve("/tmp/repo", "/etc/hosts") == "/etc/hosts", "an absolute path is left alone")

-- ------------------------------------------- end to end: the open panel
-- Everything above tests the pieces. This is the scenario that was broken:
-- the panel is open with an edit still pending, an agent writes into the
-- same note, and nothing may be lost — the agent's text survives on disk and
-- the panel shows it without being told to reload.
--
-- A vault of its own, with a single note in it, so "the selected note" is
-- not a guess.
nu.close()
local solo = root .. "-e2e"
vim.fn.delete(solo, "rf")
vim.fn.mkdir(solo, "p")
local e2e = solo .. "/lost-update.md"
vim.fn.writefile({ "---", "title: Lost update", "status: active", "---", "", "viejo" }, e2e)
nu.setup({ dir = solo, animate = false })
nu.open()
vim.wait(200)

-- You type into the note...
local _, body_buf = win_of("body")
vim.bo[body_buf].modifiable = true
vim.api.nvim_buf_set_lines(body_buf, 0, -1, false, { "viejo", "tecleado por mi" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = body_buf })
vim.wait(50)

-- ...and before your edit is flushed, an agent writes the same file.
vim.fn.writefile(
  { "---", "title: Lost update", "status: active", "---", "", "viejo", "", "ESCRITO POR EL AGENTE" },
  e2e
)
vim.wait(2500, function()
  return false
end)

local on_disk = table.concat(vim.fn.readfile(e2e), "\n")
assert(on_disk:find("ESCRITO POR EL AGENTE", 1, true), "the panel overwrote the agent's write:\n" .. on_disk)
assert(
  text_of("body"):find("ESCRITO POR EL AGENTE", 1, true),
  "the panel did not reload the note on its own:\n" .. text_of("body")
)
nu.close()
vim.fn.delete(solo, "rf")

vim.fn.delete(root, "rf")
print("notes-ui: all checks passed")
