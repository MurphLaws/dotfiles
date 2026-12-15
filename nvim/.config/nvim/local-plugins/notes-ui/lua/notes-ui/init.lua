-- notes-ui: a navigable mockup of a three-pane notes app, Inkdrop style,
-- inside Neovim.
--
-- Five stacked floating windows pretend to be a single application window:
--
--   ╭──────────────── Notes ─────────────────╮
--   │ sidebar │ list       │ header          │   <- header: title + metadata
--   │         │            ├─────────────────┤
--   │         │            │ body (writable) │
--   ╰────────────── key hints ───────────────╯
--
-- The outer frame carries the rounded border, the title and the key hints.
-- The panes have no border of their own: the vertical dividers are drawn by
-- the frame, in the columns the panes leave free.
--
-- The body is a plain markdown buffer: you type in it, it is written back to
-- the note as you go, and render-markdown decorates it like any other file.

local data = require("notes-ui.data")
local theme = require("notes-ui.theme")
local icons = require("notes-ui.icons")
local agents = require("notes-ui.agents")

local M = {}

M.config = {
  width = 170, -- maximum width of the app window
  height = 44, -- maximum height
  sidebar_width = 26,
  list_width = 46,
  animate = true, -- staggered fade-in
}

local ns = vim.api.nvim_create_namespace("notes_ui")
local augroup = vim.api.nvim_create_augroup("notes_ui", { clear = true })

-- State of the open session. An empty `wins` means closed.
local S = {
  wins = {},
  bufs = {},
  filter = { kind = "all" },
  sidebar_idx = 1,
  sidebar_items = {},
  note_idx = 1,
  notes = {},
  focus = "list",
  agents_open = true, -- the agent activity section at the bottom of the sidebar
  geo = nil,
  saved_guicursor = nil,
}

local PANES = { "sidebar", "list", "body" }

-- ----------------------------------------------------------------- helpers

local function is_open()
  return S.wins.frame and vim.api.nvim_win_is_valid(S.wins.frame)
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

-- Highlight a slice of a line. Ranges are in bytes, as the API expects.
local function hl(buf, line, col, len, group)
  local text = vim.api.nvim_buf_get_lines(buf, line, line + 1, false)[1] or ""
  local end_col = math.min(col + len, #text)
  if end_col <= col then
    return
  end
  vim.api.nvim_buf_set_extmark(buf, ns, line, col, { end_col = end_col, hl_group = group })
end

local function right_text(buf, line, text, group)
  vim.api.nvim_buf_set_extmark(buf, ns, line, 0, {
    virt_text = { { text .. " ", group } },
    virt_text_pos = "right_align",
  })
end

-- Mark a row (or a block of rows) as selected: a faint background across the
-- full width plus an accent bar in the first column.
local function mark_selected(buf, from, to, focused)
  for l = from, to do
    vim.api.nvim_buf_set_extmark(buf, ns, l, 0, { line_hl_group = "NotesSel" })
  end
  vim.api.nvim_buf_set_extmark(buf, ns, from, 0, {
    virt_text = { { "▎", focused and "NotesSelBar" or "NotesSelBarDim" } },
    virt_text_pos = "overlay",
    virt_text_win_col = 0,
  })
end

local function truncate(s, width)
  if vim.fn.strdisplaywidth(s) <= width then
    return s
  end
  return vim.fn.strcharpart(s, 0, width - 1) .. "…"
end

-- ------------------------------------------------------------------ sidebar

-- Build the sidebar rows and, alongside them, the list of selectable rows
-- with the filter each one applies.
local function sidebar_model()
  local rows, items = {}, {}

  local function row(text, opts)
    table.insert(rows, { text = text, opts = opts or {} })
    if opts and opts.filter then
      table.insert(items, { line = #rows - 1, filter = opts.filter })
      rows[#rows].item = #items
    end
    return #rows - 1
  end

  local function section(label)
    row("")
    row("  " .. label, { section = true })
  end

  row("")
  row(("  %s All Notes"):format(icons.all), {
    icon = 2,
    count = #data.notes,
    filter = { kind = "all" },
  })
  row(("  %s Templates"):format(icons.template), { icon = 2, filter = { kind = "templates" } })

  if #data.notebooks > 0 then
    section("NOTEBOOKS")
  end
  for _, nb in ipairs(data.notebooks) do
    row(("  %s%s %s"):format(("  "):rep(nb.depth), icons.notebook, nb.label), {
      icon = 2 + nb.depth * 2,
      count = data.count({ kind = "notebook", value = nb.name }),
      filter = { kind = "notebook", value = nb.name },
    })
  end

  section("STATUS")
  for _, st in ipairs(data.statuses) do
    row(("  %s %s"):format(st.icon, st.label), {
      icon = 2,
      icon_hl = st.hl,
      count = data.count({ kind = "status", value = st.key }),
      filter = { kind = "status", value = st.key },
    })
  end

  if #data.tags > 0 then
    section("TAGS")
  end
  for _, tag in ipairs(data.tags) do
    row(("  %s %s"):format(icons.dot, tag), {
      icon = 2,
      icon_hl = theme.tag_hl(tag),
      count = data.count({ kind = "tag", value = tag }),
      filter = { kind = "tag", value = tag },
    })
  end

  row("")
  row(("  %s Trash"):format(icons.trash), { icon = 2, filter = { kind = "trash" } })

  -- Agent activity, docked at the bottom of the sidebar the way Inkdrop does
  -- it. Blank rows push it down; if the sidebar is too short it just follows
  -- the content instead of overlapping it.
  local block = {}
  local function agent_row(text, opts)
    table.insert(block, { text = text, opts = opts or {} })
  end

  local sessions = agents.sessions
  local n = #sessions
  if n == 0 then
    return rows, items
  end
  agent_row("", { rule = true })
  agent_row(("  %s %s  %d agent%s connected"):format(
    S.agents_open and icons.chevron_down or icons.chevron_right,
    icons.agent,
    n,
    n == 1 and "" or "s"
  ), { agents = true })
  if S.agents_open then
    local width = S.geo and S.geo.sidebar.width or 26
    for _, agent in ipairs(sessions) do
      agent_row("     " .. agent.label, { agent = true, when = agent.last })
      for _, ev in ipairs(agent.events) do
        -- The timestamp is right-aligned virtual text, so the title has to be
        -- cut short enough to leave room for it.
        local room = width - 8 - #ev.when - 1
        agent_row(("      %s %s"):format(icons.dot, truncate(ev.note, room)), { event = ev })
      end
    end
  end

  local height = S.geo and S.geo.sidebar.height or (#rows + #block)
  for _ = 1, height - #rows - #block do
    row("")
  end
  for _, r in ipairs(block) do
    table.insert(rows, r)
  end

  return rows, items
end

-- The frame buffer is mostly spaces: it only carries the two vertical
-- dividers, in the columns the panes leave free.
local function render_frame()
  local buf = S.bufs.frame
  local g = S.geo
  -- Columns (in cells) where the dividers go: the gaps between panes.
  local gaps = { g.sidebar.width, g.sidebar.width + 1 + g.list.width }

  -- The line is built cell by cell rather than with sub(): "│" is three bytes
  -- wide, so slicing by bytes would misplace the second divider.
  local cells, byte_cols, at = {}, {}, 0
  for i = 0, g.frame.width - 1 do
    if vim.tbl_contains(gaps, i) then
      cells[#cells + 1] = "│"
      byte_cols[#byte_cols + 1] = at
      at = at + #"│"
    else
      cells[#cells + 1] = " "
      at = at + 1
    end
  end
  local row = table.concat(cells)

  local lines = {}
  for _ = 1, g.frame.height do
    lines[#lines + 1] = row
  end
  set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for line = 0, g.frame.height - 1 do
    for _, col in ipairs(byte_cols) do
      hl(buf, line, col, #"│", "NotesDivider")
    end
  end
end

local function render_sidebar()
  local buf = S.bufs.sidebar
  local rows, items = sidebar_model()
  S.sidebar_items = items

  local lines = {}
  for _, r in ipairs(rows) do
    table.insert(lines, r.text)
  end
  set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  local selected_line = items[S.sidebar_idx] and items[S.sidebar_idx].line
  for i, r in ipairs(rows) do
    local line = i - 1
    local sel = line == selected_line
    if r.opts.rule then
      vim.api.nvim_buf_set_extmark(buf, ns, line, 0, {
        virt_text = { { ("─"):rep(S.geo and S.geo.sidebar.width or 26), "NotesDivider" } },
        virt_text_pos = "overlay",
        virt_text_win_col = 0,
      })
    elseif r.opts.agents then
      hl(buf, line, 0, #r.text, "NotesAgentCount")
    elseif r.opts.agent then
      hl(buf, line, 0, #r.text, "NotesItem")
      right_text(buf, line, r.opts.when, "NotesCount")
    elseif r.opts.event then
      hl(buf, line, 0, #r.text, "NotesItemDim")
      local col = r.text:find(icons.dot, 1, true)
      if col then
        hl(buf, line, col - 1, #icons.dot, r.opts.event.action == "write" and "NotesAgentWrite" or "NotesAgentRead")
      end
      right_text(buf, line, r.opts.event.when, "NotesCount")
    elseif r.opts.section then
      hl(buf, line, 0, #r.text, "NotesSection")
    elseif r.text ~= "" then
      local icon = r.text:sub(r.opts.icon + 1):match("^%S*") or ""
      local icon_len = #icon
      hl(buf, line, r.opts.icon, icon_len, r.opts.icon_hl or (sel and "NotesIconActive" or "NotesIcon"))
      hl(buf, line, r.opts.icon + icon_len, #r.text - r.opts.icon - icon_len, sel and "NotesSelText" or "NotesItem")
      if r.opts.count then
        right_text(buf, line, tostring(r.opts.count), sel and "NotesSelDim" or "NotesCount")
      end
    end
    if sel then
      mark_selected(buf, line, line, S.focus == "sidebar")
    end
  end
end

-- --------------------------------------------------------------------- list

local function list_header_text()
  local f = S.filter
  if f.kind == "all" then
    return "All Notes"
  elseif f.kind == "notebook" then
    return f.value
  elseif f.kind == "status" then
    return data.status_of(f.value).label
  elseif f.kind == "tag" then
    return "#" .. f.value
  end
  return f.kind == "templates" and "Templates" or "Trash"
end

-- Status icon of a note (blank when it has no status).
local function st_icon(note)
  local st = data.status_of(note.status)
  return st and st.icon or " "
end

local function render_list()
  local buf = S.bufs.list
  S.notes = data.list(S.filter)
  S.note_idx = math.max(1, math.min(S.note_idx, #S.notes))

  local width = M.config.list_width
  local lines = { "", "  " .. list_header_text(), "" }
  local header_count = #lines
  local blocks = {}

  for i, note in ipairs(S.notes) do
    local start = #lines
    local pin = note.pinned and ("  " .. icons.pin) or ""
    local unread = note.unread and (" " .. icons.dot) or ""
    local book = note.notebook ~= "" and note.notebook:match("[^/]+$") or ""
    table.insert(lines, ("  %s %s%s%s"):format(st_icon(note), book, unread, pin))
    table.insert(lines, "  " .. truncate(note.title, width - 4))
    local tags = {}
    for _, t in ipairs(note.tags) do
      table.insert(tags, icons.dot .. t)
    end
    table.insert(lines, ("  %s   %s"):format(note.date, table.concat(tags, " ")))
    table.insert(lines, "")
    blocks[i] = { from = start, to = start + 2, note = note }
  end

  if #S.notes == 0 then
    table.insert(lines, "  No notes yet.")
  end

  set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  hl(buf, 1, 0, #lines[2], "NotesTitle")
  right_text(buf, 1, tostring(#S.notes), "NotesCount")
  vim.api.nvim_buf_set_extmark(buf, ns, header_count - 1, 0, {
    virt_text = { { ("─"):rep(width), "NotesDivider" } },
    virt_text_pos = "overlay",
    virt_text_win_col = 0,
  })

  for i, b in ipairs(blocks) do
    local sel = i == S.note_idx
    local note = b.note
    hl(buf, b.from, 0, #lines[b.from + 1], sel and "NotesSelDim" or "NotesItemDim")
    local st = data.status_of(note.status)
    if st then
      hl(buf, b.from, 2, #st.icon, st.hl)
    end
    if note.pinned then
      hl(buf, b.from, #lines[b.from + 1] - #icons.pin, #icons.pin, "NotesPin")
    end
    if note.unread then
      local col = lines[b.from + 1]:find(icons.dot, 1, true)
      if col then
        hl(buf, b.from, col - 1, #icons.dot, "NotesUnread")
      end
    end
    hl(buf, b.from + 1, 0, #lines[b.from + 2], sel and "NotesSelText" or "NotesItem")

    -- Date in grey, every tag in its own color.
    local meta = lines[b.from + 3]
    hl(buf, b.from + 2, 0, #note.date + 2, sel and "NotesSelDim" or "NotesItemDim")
    local search_from = #note.date + 2
    for _, t in ipairs(note.tags) do
      local col = meta:find(icons.dot .. t, search_from, true)
      if col then
        hl(buf, b.from + 2, col - 1, #(icons.dot .. t), theme.tag_hl(t))
        search_from = col + #t
      end
    end

    if note.flash then
      for l = b.from, b.to do
        vim.api.nvim_buf_set_extmark(buf, ns, l, 0, {
          line_hl_group = note.flash == "write" and "NotesFlashWrite" or "NotesFlashRead",
        })
      end
    end
    if sel then
      mark_selected(buf, b.from, b.to, S.focus == "list")
    end
  end
end

-- -------------------------------------------------------------- open note

local function current_note()
  return S.notes[S.note_idx]
end

local function render_header()
  local buf = S.bufs.header
  local note = current_note()
  if not note then
    set_lines(buf, { "—", "", ("─"):rep(200) })
    return
  end

  local st = data.status_of(note.status)
  local meta = ("%s %s    %s %s   "):format(
    icons.notebook,
    note.notebook ~= "" and note.notebook or vim.fn.fnamemodify(data.config.dir, ":t"),
    st and st.icon or "○",
    st and st.label or "No status"
  )
  for _, t in ipairs(note.tags) do
    meta = meta .. "#" .. t .. " "
  end

  local width = vim.api.nvim_win_get_width(S.wins.header)
  set_lines(buf, { note.title, meta, ("─"):rep(width) })
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

  hl(buf, 0, 0, #note.title, "NotesTitle")
  hl(buf, 1, 0, #meta, "NotesItemDim")
  if st then
    local col = meta:find(st.icon, 1, true)
    if col then
      hl(buf, 1, col - 1, #st.icon + #st.label + 1, st.hl)
    end
  end
  for _, t in ipairs(note.tags) do
    local col = meta:find("#" .. t, 1, true)
    if col then
      hl(buf, 1, col - 1, #t + 1, theme.tag_hl(t))
    end
  end
  hl(buf, 2, 0, #("─") * width, "NotesDivider")
end

-- Load the note body into the writable buffer. `loading` keeps the save
-- autocmd from mistaking the load for an edit by the user.
local loading = false
local function load_body()
  local note = current_note()
  local buf = S.bufs.body
  loading = true
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, note and note.body or { "" })
  vim.bo[buf].modified = false
  loading = false
  if S.wins.body and vim.api.nvim_win_is_valid(S.wins.body) then
    pcall(vim.api.nvim_win_set_cursor, S.wins.body, { 1, 0 })
  end
end

-- Edits land in the note immediately and on disk shortly after: writing on
-- every keystroke would hammer the filesystem, writing only on close would
-- lose work if nvim died.
local save_timer = nil
local function flush()
  if save_timer then
    save_timer:stop()
    if not save_timer:is_closing() then
      save_timer:close()
    end
    save_timer = nil
  end
  if S.dirty_note then
    data.save(S.dirty_note)
    S.dirty_note = nil
  end
end

local function save_body()
  local note = current_note()
  if not note or loading then
    return
  end
  note.body = vim.api.nvim_buf_get_lines(S.bufs.body, 0, -1, false)
  if S.dirty_note and S.dirty_note ~= note then
    flush()
  end
  S.dirty_note = note
  if save_timer then
    save_timer:stop()
  else
    save_timer = assert(vim.uv.new_timer())
  end
  save_timer:start(800, 0, vim.schedule_wrap(flush))
end

local function show_note()
  flush()
  local note = current_note()
  if note then
    note.unread = nil -- opening a note clears its agent dot
  end
  render_header()
  load_body()
end

-- ------------------------------------------------------------------ layout

local function geometry()
  local cols, rows = vim.o.columns, vim.o.lines
  local w = math.min(M.config.width, cols - 6)
  local h = math.min(M.config.height, rows - 6)
  local col = math.floor((cols - w) / 2)
  local row = math.floor((rows - h) / 2) - 1

  -- On narrow screens the panes give up width before the editor does: a tight
  -- list is still readable, a 10-column editor is not.
  local sw = math.max(16, math.min(M.config.sidebar_width, math.floor(w * 0.2)))
  local lw = math.max(22, math.min(M.config.list_width, math.floor(w * 0.32)))
  local ew = w - sw - lw - 2 -- the two divider columns
  if ew < 24 then
    return nil
  end

  -- Careful: on a float WITH a border, row/col place the outer box (border
  -- included); on a float WITHOUT one they place the text. That is why the
  -- panes sit one row and one column inside the frame.
  local irow, icol = row + 1, col + 1

  -- The editor gets padding of its own: its text comes from the note and
  -- cannot carry baked-in indentation, so the window provides the breathing
  -- room instead.
  local pad = 2
  local ecol = icol + sw + lw + 2 + pad
  local ewidth = ew - pad - 1

  return {
    frame = { row = row, col = col, width = w, height = h },
    sidebar = { row = irow, col = icol, width = sw, height = h },
    list = { row = irow, col = icol + sw + 1, width = lw, height = h },
    header = { row = irow, col = ecol, width = ewidth, height = 3 },
    body = { row = irow + 3, col = ecol, width = ewidth, height = h - 3 },
  }
end

local function float(buf, geo, opts)
  return vim.api.nvim_open_win(buf, false, vim.tbl_extend("force", {
    relative = "editor",
    row = geo.row,
    col = geo.col,
    width = geo.width,
    height = geo.height,
    style = "minimal",
    zindex = 31,
  }, opts or {}))
end

local function dress(win)
  vim.wo[win].winhighlight = "NormalFloat:Normal,CursorLine:NotesSel,Search:NotesSel"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false
  vim.wo[win].sidescrolloff = 0
  vim.wo[win].scrolloff = 2
end

local function scratch(name, ft)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].minianimate_disable = true
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = ft or "notes-ui"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, "notes://" .. name)
  return buf
end

-- --------------------------------------------------------- cursor and focus

local function hide_cursor()
  if S.saved_guicursor then
    return
  end
  S.saved_guicursor = vim.o.guicursor
  vim.api.nvim_set_hl(0, "NotesHiddenCursor", { blend = 100, nocombine = true })
  vim.o.guicursor = "a:NotesHiddenCursor/lCursor"
end

local function restore_cursor()
  if S.saved_guicursor then
    vim.o.guicursor = S.saved_guicursor
    S.saved_guicursor = nil
  end
end

-- The focused pane keeps a bright selection bar while the others dim theirs.
-- That is the only focus cue: the real cursor is hidden inside the panes.
local function update_focus()
  if not is_open() then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  local before = S.focus
  for _, pane in ipairs(PANES) do
    if S.wins[pane] == cur then
      S.focus = pane
    end
  end
  if S.focus ~= before then
    render_sidebar()
    render_list()
  end
  -- The body is editable, so the cursor has to be visible there.
  if cur == S.wins.body then
    restore_cursor()
  elseif cur == S.wins.sidebar or cur == S.wins.list then
    hide_cursor()
  end
end

local function focus(pane)
  local win = S.wins[pane]
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
    update_focus()
  end
end

local function cycle(step)
  local cur = vim.api.nvim_get_current_win()
  local at = 1
  for i, pane in ipairs(PANES) do
    if S.wins[pane] == cur then
      at = i
    end
  end
  focus(PANES[(at - 1 + step) % #PANES + 1])
end

-- ------------------------------------------------------------- interaction

-- Clicking (or any stray cursor move) snaps to the nearest item and syncs the
-- dependent pane. Keyboard navigation goes through move_list/move_sidebar.
local function snap_sidebar()
  local line = vim.api.nvim_win_get_cursor(S.wins.sidebar)[1] - 1
  local best, bestd = S.sidebar_idx, math.huge
  for i, item in ipairs(S.sidebar_items) do
    local d = math.abs(item.line - line)
    if d < bestd then
      best, bestd = i, d
    end
  end
  if best ~= S.sidebar_idx then
    S.sidebar_idx = best
    S.filter = S.sidebar_items[best].filter
    S.note_idx = 1
    render_sidebar()
    render_list()
    show_note()
  end
  pcall(vim.api.nvim_win_set_cursor, S.wins.sidebar, { S.sidebar_items[S.sidebar_idx].line + 1, 0 })
end

local function snap_list()
  if #S.notes == 0 then
    return
  end
  local line = vim.api.nvim_win_get_cursor(S.wins.list)[1] - 1
  local idx = math.max(1, math.min(#S.notes, math.floor((line - 3) / 4) + 1))
  if idx ~= S.note_idx then
    S.note_idx = idx
    render_list()
    show_note()
  end
  pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 3 + (S.note_idx - 1) * 4 + 1, 0 })
end

-- Move the selection by items, not by lines: a note takes four lines and the
-- sidebar entries are separated by blank rows.
local function move_list(delta)
  if #S.notes == 0 then
    return
  end
  local idx = math.max(1, math.min(#S.notes, S.note_idx + delta))
  if idx ~= S.note_idx then
    S.note_idx = idx
    render_list()
    show_note()
  end
  pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 3 + (S.note_idx - 1) * 4 + 1, 0 })
end

local function move_sidebar(delta)
  local idx = math.max(1, math.min(#S.sidebar_items, S.sidebar_idx + delta))
  if idx ~= S.sidebar_idx then
    S.sidebar_idx = idx
    S.filter = S.sidebar_items[idx].filter
    S.note_idx = 1
    render_sidebar()
    render_list()
    show_note()
  end
  pcall(vim.api.nvim_win_set_cursor, S.wins.sidebar, { S.sidebar_items[S.sidebar_idx].line + 1, 0 })
end

-- Redraw everything and keep note `id` selected (when it is still visible).
local function rerender_keeping(id)
  render_sidebar()
  render_list()
  for i, note in ipairs(S.notes) do
    if note.id == id then
      S.note_idx = i
      break
    end
  end
  S.note_idx = math.max(1, math.min(S.note_idx, math.max(1, #S.notes)))
  render_list()
  show_note()
  if #S.notes > 0 then
    pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 3 + (S.note_idx - 1) * 4 + 1, 0 })
  end
end

-- The notebook a new note belongs to: whatever the sidebar is filtered to,
-- otherwise the root of the notes directory.
local function target_notebook()
  return S.filter.kind == "notebook" and S.filter.value or ""
end

local function new_note()
  vim.ui.input({ prompt = "New note: " }, function(title)
    if not title or vim.trim(title) == "" then
      return
    end
    local note = data.create(vim.trim(title), target_notebook())
    render_sidebar()
    render_list()
    for i, n in ipairs(S.notes) do
      if n.id == note.id then
        S.note_idx = i
        break
      end
    end
    render_list()
    show_note()
    pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 3 + (S.note_idx - 1) * 4 + 1, 0 })
    focus("body")
    vim.cmd("startinsert")
  end)
end

local function reload()
  flush()
  agents.refresh(data.config.dir)
  local keep = current_note() and current_note().id
  data.load()
  render_sidebar()
  render_list()
  if keep then
    for i, n in ipairs(S.notes) do
      if n.id == keep then
        S.note_idx = i
        break
      end
    end
  end
  render_list()
  show_note()
end

local function map(buf, lhs, fn, desc)
  vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = desc })
end

local function setup_keymaps()
  for _, pane in ipairs(PANES) do
    local buf = S.bufs[pane]
    map(buf, "<Tab>", function()
      cycle(1)
    end, "Next pane")
    map(buf, "<S-Tab>", function()
      cycle(-1)
    end, "Previous pane")
    map(buf, "<C-c>", M.close, "Close notes")
    map(buf, "n", new_note, "New note")
    map(buf, "R", reload, "Reload from disk")

    -- Floating windows are outside the window layout tree, so the built-in
    -- <C-w>h/j/k/l do not reach them. These stand in for them.
    local at = pane == "sidebar" and 1 or pane == "list" and 2 or 3
    for lhs, step in pairs({ ["<C-w>h"] = -1, ["<C-h>"] = -1, ["<C-w>l"] = 1, ["<C-l>"] = 1 }) do
      map(buf, lhs, function()
        focus(PANES[math.max(1, math.min(#PANES, at + step))])
      end, "Move between panes")
    end
    map(buf, "<C-w>w", function()
      cycle(1)
    end, "Next pane")
    map(buf, "<C-w>W", function()
      cycle(-1)
    end, "Previous pane")
    -- There is a single row of panes: swallow the vertical moves so they do
    -- not drop focus out of the app (which closes it).
    map(buf, "<C-w>j", function() end, "No pane below")
    map(buf, "<C-w>k", function() end, "No pane above")
  end

  for lhs, delta in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1 }) do
    map(S.bufs.sidebar, lhs, function()
      move_sidebar(delta)
    end, "Move in the sidebar")
    map(S.bufs.list, lhs, function()
      move_list(delta)
    end, "Move in the list")
  end

  for _, buf in ipairs({ S.bufs.sidebar, S.bufs.list }) do
    map(buf, "a", function()
      S.agents_open = not S.agents_open
      render_sidebar()
    end, "Toggle agent activity")
  end

  map(S.bufs.sidebar, "q", M.close, "Close notes")
  map(S.bufs.sidebar, "<CR>", function()
    focus("list")
  end, "Go to the list")
  map(S.bufs.sidebar, "<Right>", function()
    focus("list")
  end, "Go to the list")
  map(S.bufs.sidebar, "l", function()
    focus("list")
  end, "Go to the list")

  map(S.bufs.list, "q", M.close, "Close notes")
  map(S.bufs.list, "<CR>", function()
    focus("body")
  end, "Edit the note")
  map(S.bufs.list, "h", function()
    focus("sidebar")
  end, "Back to the sidebar")
  map(S.bufs.list, "<Left>", function()
    focus("sidebar")
  end, "Back to the sidebar")
  map(S.bufs.list, "l", function()
    focus("body")
  end, "Edit the note")
  map(S.bufs.list, "p", function()
    local note = current_note()
    if note then
      note.pinned = not note.pinned
      data.save(note)
      rerender_keeping(note.id)
    end
  end, "Pin / unpin")
  map(S.bufs.list, "s", function()
    local note = current_note()
    if not note then
      return
    end
    local order = { "none", "active", "onHold", "completed", "dropped" }
    local at = 1
    for i, k in ipairs(order) do
      if k == note.status then
        at = i
      end
    end
    note.status = order[at % #order + 1]
    data.save(note)
    rerender_keeping(note.id)
  end, "Cycle status")

  map(S.bufs.body, "<Esc>", function()
    focus("list")
  end, "Back to the list")
end

local function setup_autocmds()
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = S.bufs.sidebar,
    callback = snap_sidebar,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = S.bufs.list,
    callback = snap_list,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup,
    buffer = S.bufs.body,
    callback = save_body,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = augroup,
    callback = function()
      if is_open() then
        update_focus()
      end
    end,
  })
  -- Close when focus leaves the app (another window, another tab): an orphan
  -- float covering the editor is worse than no app at all.
  vim.api.nvim_create_autocmd("WinLeave", {
    group = augroup,
    callback = function()
      vim.schedule(function()
        if not is_open() then
          return
        end
        local cur = vim.api.nvim_get_current_win()
        for _, win in pairs(S.wins) do
          if win == cur then
            return
          end
        end
        M.close()
      end)
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      if is_open() then
        M.relayout()
      end
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    callback = theme.apply,
  })
end

-- An external write (an agent, a git pull, a sync client) refreshes the note
-- in place: amber dot in the list, a brief flash on the row, and the body
-- reloaded when it is the note on screen.
local flash_timer = nil
local function on_external_change(kind, path)
  if not is_open() then
    return
  end
  if kind == "log" then
    render_sidebar()
    return
  end

  local note = data.reload_note(path)
  if note then
    note.unread = true
    note.flash = "write"
    if flash_timer and not flash_timer:is_closing() then
      flash_timer:stop()
      flash_timer:close()
    end
    flash_timer = assert(vim.uv.new_timer())
    flash_timer:start(1200, 0, vim.schedule_wrap(function()
      note.flash = nil
      if is_open() then
        render_list()
      end
    end))
  end

  local open_note = current_note()
  render_sidebar()
  render_list()
  if open_note and note and open_note.path == note.path then
    show_note()
  end
end

-- ---------------------------------------------------------------- animation

-- Staggered fade-in: each pane goes from winblend 100 to 0 in five steps. It
-- is the only animation; with the dividers and the frame that is enough for
-- the opening to read as a window appearing rather than a jump cut.
--
-- The timer is closed exactly once: with `schedule_wrap` several callbacks can
-- still be queued after the window is gone.
local function fade(win, delay)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  vim.wo[win].winblend = 100
  local step = 0
  local timer = assert(vim.uv.new_timer())
  local function stop()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end
  timer:start(delay, 16, vim.schedule_wrap(function()
    step = step + 1
    if not vim.api.nvim_win_is_valid(win) then
      return stop()
    end
    vim.wo[win].winblend = math.max(0, 100 - step * 20)
    if step >= 5 then
      stop()
    end
  end))
end

local function fade_in()
  for _, entry in ipairs({ { "frame", 0 }, { "sidebar", 30 }, { "list", 55 }, { "header", 75 }, { "body", 75 } }) do
    fade(S.wins[entry[1]], entry[2])
  end
end

-- -------------------------------------------------------------------- API

function M.relayout()
  local g = geometry()
  if not g then
    return
  end
  S.geo = g
  for pane, geo in pairs(g) do
    local win = S.wins[pane]
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, {
        relative = "editor",
        row = geo.row,
        col = geo.col,
        width = geo.width,
        height = geo.height,
      })
    end
  end
  render_frame()
  render_sidebar()
  render_list()
  show_note()
end

function M.close()
  pcall(flush)
  pcall(agents.stop)
  pcall(vim.api.nvim_clear_autocmds, { group = augroup })
  restore_cursor()
  for _, win in pairs(S.wins) do
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  S.wins = {}
  S.bufs = {}
end

function M.open()
  if is_open() then
    focus("list")
    return
  end

  theme.apply()
  data.load()
  agents.refresh(data.config.dir)
  local g = geometry()
  if not g then
    vim.notify("notes-ui: the window is too narrow", vim.log.levels.WARN)
    return
  end
  S.geo = g

  S.bufs.frame = scratch("frame")
  S.bufs.sidebar = scratch("sidebar")
  S.bufs.list = scratch("list")
  S.bufs.header = scratch("header")
  S.bufs.body = scratch("body", "markdown")

  S.wins.frame = float(S.bufs.frame, g.frame, {
    border = "rounded",
    title = (" %s  Notes "):format(icons.app),
    title_pos = "center",
    footer = "  j k  move    ⏎  open    n  new    p  pin    s  status    R  reload    q  close  ",
    footer_pos = "center",
    zindex = 30,
    focusable = false,
  })
  vim.wo[S.wins.frame].winhighlight = "NormalFloat:Normal,FloatBorder:NotesFrame,FloatTitle:NotesFrameTitle,FloatFooter:NotesFrameFooter"

  -- No border on the panes: the frame draws the vertical dividers in the two
  -- columns left free between them. A border with empty entries would reserve
  -- a ring of blank cells that paints over the frame underneath.
  S.wins.sidebar = float(S.bufs.sidebar, g.sidebar)
  S.wins.list = float(S.bufs.list, g.list)
  S.wins.header = float(S.bufs.header, g.header, { focusable = false })
  S.wins.body = float(S.bufs.body, g.body)

  for _, pane in ipairs({ "sidebar", "list", "header", "body" }) do
    dress(S.wins[pane])
  end
  vim.wo[S.wins.body].wrap = true
  vim.wo[S.wins.body].linebreak = true
  vim.bo[S.bufs.body].modifiable = true

  S.filter = { kind = "all" }
  S.sidebar_idx = 1
  S.note_idx = 1
  S.focus = "list"
  render_frame()
  render_sidebar()
  render_list()
  show_note()

  setup_keymaps()
  setup_autocmds()

  focus("list")
  pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 4, 0 })

  agents.start(data.config.dir, on_external_change)

  if M.config.animate then
    fade_in()
  end
end

function M.toggle()
  if is_open() then
    M.close()
  else
    M.open()
  end
end

function M.setup(opts)
  M.config = vim.tbl_extend("force", M.config, opts or {})
end

vim.api.nvim_create_user_command("Notes", M.toggle, { desc = "Notes (three-pane mockup)" })

return M
