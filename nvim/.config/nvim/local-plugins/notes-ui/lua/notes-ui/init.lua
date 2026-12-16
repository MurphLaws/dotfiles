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
local workbooks = require("notes-ui.workbooks")
local refs = require("notes-ui.refs")
local codemap = require("notes-ui.map")

local M = {}

M.config = {
  width = 170, -- maximum width of the app window
  height = 44, -- maximum height
  sidebar_width = 26,
  list_width = 46,
  animate = true, -- staggered fade-in
  -- How faded the panes you are not in look. The focused pane is the only
  -- one at full strength, which is the whole cue. 0 turns it off.
  dim_unfocused = 18,
  map_churn = 15, -- rows in the "what changes most" section of a repo map
  home = nil, -- the personal vault; filled from data.config.dir on first open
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
  trail = nil, -- { idx = <row left behind>, step = 1..theme.TRAIL_STEPS }
  workbook = nil, -- registered workbook in use; nil is the personal vault
  origin = nil, -- the window the panel was opened from, where files open
}

local PANES = { "sidebar", "list", "body" }

-- ----------------------------------------------------------------- helpers

local function is_open()
  return S.wins.frame and vim.api.nvim_win_is_valid(S.wins.frame)
end

-- Every animation here is the same loop: `steps` frames of 16 ms, an ease-out
-- curve, and one guarded close. Returning false from `frame` ends it early,
-- which is how a window closing mid-flight stops its own animation.
--
-- The timer is closed exactly once: with `schedule_wrap` several callbacks can
-- still be queued after the window is already gone.
local function animate(steps, delay, frame)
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
    -- Ease-out cubic: most of the distance in the first frames, then it
    -- settles. Linear motion is what makes an animation look cheap.
    local t = math.min(1, step / steps)
    if frame(1 - (1 - t) ^ 3, step) == false or step >= steps then
      stop()
    end
  end))
  return stop
end

M._animate = animate

-- Fade a float in from transparent. Used by the panes and by the help panel.
local function fade(win, delay, steps)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  vim.wo[win].winblend = 100
  animate(steps or 7, delay, function(t)
    if not vim.api.nvim_win_is_valid(win) then
      return false
    end
    vim.wo[win].winblend = math.floor(100 * (1 - t))
  end)
end

M._fade = fade

-- Fade a float out and close it when it is gone. Closing a menu instantly is
-- what makes a nice one feel abrupt.
local function fade_out(win, done)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  animate(5, 0, function(t)
    if not vim.api.nvim_win_is_valid(win) then
      return false
    end
    vim.wo[win].winblend = math.floor(100 * t)
    if t >= 1 then
      pcall(vim.api.nvim_win_close, win, true)
      if done then
        done()
      end
    end
  end)
end

-- Raise a float into place: it starts `lift` rows lower and eases up while it
-- fades in. Position only, so nothing reflows mid-flight.
local function rise(win, lift)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  local base = vim.api.nvim_win_get_config(win)
  animate(10, 0, function(t)
    if not vim.api.nvim_win_is_valid(win) then
      return false
    end
    local cfg = vim.tbl_extend("force", base, { row = base.row + math.floor(lift * (1 - t) + 0.5) })
    pcall(vim.api.nvim_win_set_config, win, cfg)
  end)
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
      icon_hl = theme.tag_hl(tag, true),
      text_hl = theme.tag_hl(tag, true),
      count = data.count({ kind = "tag", value = tag }),
      filter = { kind = "tag", value = tag },
    })
  end

  row("")
  row(("  %s Shared with agents"):format(icons.unlocked), {
    icon = 2,
    icon_hl = "NotesShared",
    count = data.count({ kind = "agent" }),
    filter = { kind = "agent" },
  })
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
    n == 1 and icons.client(sessions[1].client) or icons.agent,
    n,
    n == 1 and "" or "s"
  ), { agents = true })
  if S.agents_open then
    local width = S.geo and S.geo.sidebar.width or 26
    for _, agent in ipairs(sessions) do
      agent_row(("     %s %s"):format(icons.client(agent.client), agent.label), {
        agent = true,
        client = agent.client,
        when = agent.last,
      })
      for _, ev in ipairs(agent.events) do
        -- The timestamp is right-aligned virtual text, so the title has to be
        -- cut short enough to leave room for it.
        local room = width - 8 - #ev.when - 1
        -- The glyph says what happened; the colour only reinforces it.
        local glyph = ev.action == "write" and icons.write or icons.read
        agent_row(("      %s %s"):format(glyph, truncate(ev.note, room)), { event = ev })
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
-- The frame buffer is mostly spaces: it carries the seams between panes and,
-- around the pane you are in, a box. The box is the focus cue — a shade of
-- background is too quiet to find at a glance, and an edge is what the eye
-- uses to tell panels apart anyway.
--
-- Only the focused pane gets a box. Drawing all three would put a second ring
-- right inside the frame's own border and the window would read as a grid of
-- cells instead of three panes.
local SEAM = "│"
local BOX = { h = "━", v = "┃", tl = "┏", tr = "┓", bl = "┗", br = "┛" }

local function render_frame()
  local buf = S.bufs.frame
  local g = S.geo
  local W, H = g.frame.width, g.frame.height

  -- One cell per column, so the three-byte glyphs never get sliced by byte.
  local grid = {}
  for r = 0, H - 1 do
    grid[r] = {}
    for c = 0, W - 1 do
      grid[r][c] = { " " }
    end
  end

  local function put(r, c, char, group)
    if grid[r] and grid[r][c] then
      grid[r][c] = { char, group }
    end
  end

  -- Seams: the plain line between two panes, full height.
  for _, box in ipairs({ g.boxes.list, g.boxes.body }) do
    for r = 1, H - 2 do
      put(r, box.from, SEAM, "NotesDivider")
    end
  end

  -- ...and the box of the focused pane on top of them. It shares its seam
  -- columns with its neighbours, so being drawn last is what makes the line
  -- between two panes belong to the one you are in.
  local box = g.boxes[S.focus == "sidebar" and "sidebar" or S.focus == "list" and "list" or "body"]
  if box then
    for c = box.from, box.to do
      put(0, c, BOX.h, "NotesBorderFocus")
      put(H - 1, c, BOX.h, "NotesBorderFocus")
    end
    for r = 1, H - 2 do
      put(r, box.from, BOX.v, "NotesBorderFocus")
      put(r, box.to, BOX.v, "NotesBorderFocus")
    end
    put(0, box.from, BOX.tl, "NotesBorderFocus")
    put(0, box.to, BOX.tr, "NotesBorderFocus")
    put(H - 1, box.from, BOX.bl, "NotesBorderFocus")
    put(H - 1, box.to, BOX.br, "NotesBorderFocus")
  end

  local lines, marks = {}, {}
  for r = 0, H - 1 do
    local cells, at = {}, 0
    for c = 0, W - 1 do
      local char, group = grid[r][c][1], grid[r][c][2]
      cells[#cells + 1] = char
      if group then
        marks[#marks + 1] = { row = r, col = at, len = #char, hl = group }
      end
      at = at + #char
    end
    lines[#lines + 1] = table.concat(cells)
  end

  set_lines(buf, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    hl(buf, mark.row, mark.col, mark.len, mark.hl)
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
      local glyph = icons.client(r.opts.client)
      local col = r.text:find(glyph, 1, true)
      if col then
        hl(buf, line, col - 1, #glyph, theme.client_hl(r.opts.client or ""))
      end
      right_text(buf, line, r.opts.when, "NotesCount")
    elseif r.opts.event then
      hl(buf, line, 0, #r.text, "NotesItemDim")
      local glyph = r.opts.event.action == "write" and icons.write or icons.read
      local col = r.text:find(glyph, 1, true)
      if col then
        hl(buf, line, col - 1, #glyph, r.opts.event.action == "write" and "NotesAgentWrite" or "NotesAgentRead")
      end
      right_text(buf, line, r.opts.event.when, "NotesCount")
    elseif r.opts.section then
      hl(buf, line, 0, #r.text, "NotesSection")
    elseif r.text ~= "" then
      local icon = r.text:sub(r.opts.icon + 1):match("^%S*") or ""
      local icon_len = #icon
      hl(buf, line, r.opts.icon, icon_len, r.opts.icon_hl or (sel and "NotesIconActive" or "NotesIcon"))
      hl(
        buf,
        line,
        r.opts.icon + icon_len,
        #r.text - r.opts.icon - icon_len,
        sel and "NotesSelText" or r.opts.text_hl or "NotesItem"
      )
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
  elseif f.kind == "query" then
    return "/" .. f.value
  end
  if f.kind == "agent" then
    return "Shared with agents"
  end
  return f.kind == "templates" and "Templates" or "Trash"
end

-- Status icon of a note (blank when it has no status).
local function st_icon(note)
  local st = data.status_of(note.status)
  return st and st.icon or " "
end

local render_list

-- The spinner only turns while an agent is actually working on something, so
-- an idle panel costs nothing: `render_list` starts the timer when it finds
-- work and stops it when there is none left.
local spin_frame, spin_timer = 1, nil

local function spin_stop()
  if spin_timer and not spin_timer:is_closing() then
    spin_timer:stop()
    spin_timer:close()
  end
  spin_timer = nil
end

local function spin_sync(busy)
  if busy and not spin_timer then
    spin_timer = assert(vim.uv.new_timer())
    spin_timer:start(90, 90, vim.schedule_wrap(function()
      if not is_open() then
        return spin_stop()
      end
      spin_frame = spin_frame % #icons.spinner + 1
      render_list()
    end))
  elseif not busy then
    spin_stop()
  end
end

function render_list()
  local buf = S.bufs.list
  S.notes = data.list(S.filter)
  S.note_idx = math.max(1, math.min(S.note_idx, #S.notes))

  -- Las concesiones se leen una vez por repintado, no una por nota.
  local grants = data.grants()
  -- Idem: who is being worked on right now, read once for the whole list.
  local working = agents.working()
  local busy_any = false
  local width = M.config.list_width
  local lines = { "", "  " .. list_header_text(), "" }
  local header_count = #lines
  local blocks = {}

  for i, note in ipairs(S.notes) do
    local start = #lines
    local pin = note.pinned and ("  " .. icons.pin) or ""
    -- One slot, two states: an agent at work spins there, and when it is
    -- done the bell stays until you open the note.
    local busy = working[note.path]
    busy_any = busy_any or busy ~= nil
    local marker = busy and icons.spinner[spin_frame] or (note.unread and icons.bell) or nil
    local unread = marker and (" " .. marker) or ""
    -- An open padlock marks the notes an agent is allowed to read and write.
    -- Its absence is the default: a note is private until you grant access.
    local shared = grants and data.holder(note, grants) and ("  " .. icons.unlocked) or ""
    local book = note.notebook ~= "" and note.notebook:match("[^/]+$") or ""
    table.insert(lines, ("  %s %s%s%s%s"):format(st_icon(note), book, unread, shared, pin))
    table.insert(lines, "  " .. truncate(note.title, width - 4))
    -- Tags render as chips — a space either side plus the tag's own
    -- background — so they stand out in a list that is otherwise grey text.
    local tags = {}
    for _, t in ipairs(note.tags) do
      table.insert(tags, " " .. t .. " ")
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
    -- The row the selection just left, drawn one shade weaker per frame.
    if S.trail and S.trail.idx == i and not sel then
      for l = b.from, b.to do
        vim.api.nvim_buf_set_extmark(buf, ns, l, 0, {
          line_hl_group = "NotesTrail" .. S.trail.step,
        })
      end
      vim.api.nvim_buf_set_extmark(buf, ns, b.from, 0, {
        virt_text = { { "\xe2\x96\x8e", "NotesTrailBar" .. S.trail.step } },
        virt_text_pos = "overlay",
        virt_text_win_col = 0,
      })
    end
    hl(buf, b.from, 0, #lines[b.from + 1], sel and "NotesSelDim" or "NotesItemDim")
    local st = data.status_of(note.status)
    if st then
      hl(buf, b.from, 2, #st.icon, st.hl)
    end
    if note.pinned then
      hl(buf, b.from, #lines[b.from + 1] - #icons.pin, #icons.pin, "NotesPin")
    end
    local busy = working[note.path]
    local marker = busy and icons.spinner[spin_frame] or (note.unread and icons.bell) or nil
    if marker then
      local col = lines[b.from + 1]:find(marker, 1, true)
      if col then
        -- Orange while the agent is in there, green once it is your turn.
        hl(buf, b.from, col - 1, #marker, busy and "NotesWorking" or "NotesUnread")
      end
    end
    if data.holder(note, grants) then
      local col = lines[b.from + 1]:find(icons.unlocked, 1, true)
      if col then
        hl(buf, b.from, col - 1, #icons.unlocked, "NotesShared")
      end
    end
    hl(buf, b.from + 1, 0, #lines[b.from + 2], sel and "NotesSelText" or "NotesItem")

    -- Date in grey, every tag in its own color.
    local meta = lines[b.from + 3]
    hl(buf, b.from + 2, 0, #note.date + 2, sel and "NotesSelDim" or "NotesItemDim")
    local search_from = #note.date + 2
    for _, t in ipairs(note.tags) do
      local chip = " " .. t .. " "
      local col = meta:find(chip, search_from, true)
      if col then
        hl(buf, b.from + 2, col - 1, #chip, theme.tag_hl(t))
        search_from = col + #chip - 1
      end
    end

    -- The row's own tint says what is going on with it: an agent is working
    -- here right now, or it left something you have not read.
    local tint = busy and "NotesFlashWrite" or note.unread and "NotesTintUnread" or nil
    if sel then
      mark_selected(buf, b.from, b.to, S.focus == "list")
    end
    -- After the selection, and above it: on the selected row the state is
    -- what you need to see, and the accent bar still says which row it is.
    if tint then
      for l = b.from, b.to do
        vim.api.nvim_buf_set_extmark(buf, ns, l, 0, { line_hl_group = tint, priority = 5000 })
      end
    end
  end

  spin_sync(busy_any)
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
    -- In a workbook the vault is the repo's `.notes`, and ".notes" is a
    -- useless thing to read: show the repo instead.
    note.notebook ~= "" and note.notebook
      or (S.workbook and S.workbook.label or vim.fn.fnamemodify(data.config.dir, ":t")),
    st and st.icon or "○",
    st and st.label or "No status"
  )
  for _, t in ipairs(note.tags) do
    meta = meta .. " " .. t .. "  "
  end

  local holder = data.holder(note)
  if holder then
    -- Who holds the note is a glyph, not a sentence: the padlock says it is
    -- shared, the icon next to it says with whom.
    -- Who holds the note is a glyph, not a sentence: the padlock says it is
    -- shared, the icon next to it says with whom. Nobody has claimed it yet?
    -- Then the padlock on its own is the whole story.
    meta = meta .. "   " .. icons.unlocked
    if holder ~= "pending" then
      meta = meta .. " " .. (icons.client(holder))
    end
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
  local at = 1
  for _, t in ipairs(note.tags) do
    local chip = " " .. t .. " "
    local col = meta:find(chip, at, true)
    if col then
      hl(buf, 1, col - 1, #chip, theme.tag_hl(t))
      at = col + #chip - 1
    end
  end
  if holder then
    local col = meta:find(icons.unlocked, 1, true)
    if col then
      hl(buf, 1, col - 1, #icons.unlocked, "NotesShared")
      -- The client's own glyph keeps the client's own colour.
      if holder ~= "pending" then
        hl(buf, 1, col - 1 + #icons.unlocked, #meta - col + 1 - #icons.unlocked, theme.client_hl(holder))
      end
    end
  end
  hl(buf, 2, 0, #("─") * width, "NotesDivider")
end

-- Load the note body into the writable buffer. `loading` keeps the save
-- autocmd from mistaking the load for an edit by the user.
local loading = false
-- Tags look the same everywhere they appear. The frontmatter is stripped from
-- the body, so inside a note a tag is written inline as `#godot`; without this
-- it would be the one place in the app where a tag reads as plain text.
--
-- Its own namespace, so repainting as you type does not wipe anything else.
local body_ns = vim.api.nvim_create_namespace("notes_ui_body")

local function highlight_body_tags(buf)
  vim.api.nvim_buf_clear_namespace(buf, body_ns, 0, -1)
  local in_code = false
  for row, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:match("^%s*```") then
      in_code = not in_code
    elseif not in_code then
      -- Only a `#tag` with a letter after the hash: `#` on its own is a
      -- markdown heading and `#1` is an issue number.
      local at = 1
      while true do
        local from, to, tag = line:find("#(%a[%w_%-/]*)", at)
        if not from then
          break
        end
        -- Not in the middle of a word (a URL fragment, a colour).
        local before = from > 1 and line:sub(from - 1, from - 1) or " "
        if before:match("[%s%(%[]") or from == 1 then
          pcall(vim.api.nvim_buf_set_extmark, buf, body_ns, row - 1, from - 1, {
            end_col = to,
            hl_group = theme.tag_hl(tag),
          })
        end
        at = to + 1
      end

      -- `@path` — what the note hands to an agent as context. Marked so it
      -- reads as a reference and not as prose.
      for _, path in ipairs(refs.contexts(line)) do
        local from = line:find("@" .. path, 1, true)
        if from then
          pcall(vim.api.nvim_buf_set_extmark, buf, body_ns, row - 1, from - 1, {
            end_col = from + #path,
            hl_group = "NotesContext",
            -- The glyph is virtual: the file on disk stays plain markdown.
            virt_text = { { (path:sub(-1) == "/" and icons.notebook or icons.context) .. " ", "NotesContext" } },
            virt_text_pos = "inline",
          })
        end
      end
    end
  end
end

local function load_body()
  local note = current_note()
  local buf = S.bufs.body
  loading = true
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, note and note.body or { "" })
  vim.bo[buf].modified = false
  loading = false
  highlight_body_tags(buf)
  if S.wins.body and vim.api.nvim_win_is_valid(S.wins.body) then
    pcall(vim.api.nvim_win_set_cursor, S.wins.body, { 1, 0 })
  end
end

-- Edits land in the note immediately and on disk shortly after: writing on
-- every keystroke would hammer the filesystem, writing only on close would
-- lose work if nvim died.
local save_timer = nil
-- Declared here and defined further down: switching workbook has to restart
-- the filesystem watcher, and that lives with the rest of the agent code.
local on_external_change
-- Same reason: a refused save (the file moved under us) has to repaint the
-- note, and `show_note` is defined just below.
local show_note

local function flush()
  if save_timer then
    save_timer:stop()
    if not save_timer:is_closing() then
      save_timer:close()
    end
    save_timer = nil
  end
  local note = S.dirty_note
  S.dirty_note = nil
  if note and data.save(note) == false then
    -- An agent wrote into the note while we were holding an edit. Writing
    -- ours would have erased its whole write, so the disk wins and we say so
    -- out loud: the edit of the last second or so is gone.
    local fresh = data.reload_note(note.path)
    if fresh then
      fresh.unread = true
    end
    vim.notify(
      ("%s changed on disk — your last edit was not saved"):format(note.title),
      vim.log.levels.WARN
    )
    if is_open() then
      render_list()
      show_note()
    end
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

function show_note()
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

  -- Everything below is in frame-buffer coordinates: cell (0,0) of the frame
  -- buffer is the one just inside the frame's own border, at (row+1, col+1).
  --
  -- Across the width: a padding column, the sidebar, a seam, the list, a
  -- seam, the editor, a padding column. Top and bottom keep a spare row the
  -- same way. Those padding cells and seams are not decoration for its own
  -- sake: they are where the box around the focused pane is drawn, and the
  -- only free cells there are — the panes are floats and paint over the
  -- frame everywhere else.
  local inner = w - 2
  local sw = math.max(16, math.min(M.config.sidebar_width, math.floor(inner * 0.2)))
  local lw = math.max(22, math.min(M.config.list_width, math.floor(inner * 0.32)))
  -- Two seams and one padding column of breathing room for the note text,
  -- which comes from the file and cannot carry indentation of its own.
  local ew = inner - sw - lw - 3
  if ew < 24 then
    return nil
  end

  local prow, ph = 1, h - 2 -- the panes live between the spare rows
  local sidebar_x, list_x, editor_x = 1, sw + 2, sw + lw + 4
  local function screen(x, y)
    return { row = row + 1 + y, col = col + 1 + x }
  end

  local sidebar, list = screen(sidebar_x, prow), screen(list_x, prow)
  local header, body = screen(editor_x, prow), screen(editor_x, prow + 3)

  return {
    frame = { row = row, col = col, width = w, height = h },
    sidebar = { row = sidebar.row, col = sidebar.col, width = sw, height = ph },
    list = { row = list.row, col = list.col, width = lw, height = ph },
    header = { row = header.row, col = header.col, width = ew, height = 3 },
    body = { row = body.row, col = body.col, width = ew, height = ph - 3 },
    -- The box of each pane, in frame-buffer columns. Adjacent boxes share
    -- their seam column on purpose: the focused one is drawn last and wins
    -- it, so the line between two panes belongs to whichever you are in.
    boxes = {
      sidebar = { from = 0, to = sw + 1 },
      list = { from = sw + 1, to = sw + lw + 2 },
      body = { from = sw + lw + 2, to = w - 1 },
    },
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
-- Which pane you are in, said by fading the others. `winblend` is the right
-- lever here and not a highlight group: the panes are painted with extmarks,
-- so changing Normal would leave every coloured thing — tags, icons, titles —
-- just as bright as before. The blend takes the whole window down at once.
local function dim_unfocused()
  local amount = M.config.dim_unfocused or 0
  -- The header belongs to the body: they are one editor in two windows.
  for _, pane in ipairs({ "sidebar", "list", "header", "body" }) do
    local win = S.wins[pane]
    if win and vim.api.nvim_win_is_valid(win) then
      local active = pane == S.focus or (pane == "header" and S.focus == "body")
      vim.wo[win].winblend = active and 0 or amount
    end
  end
  -- The edges are the cue; they live in the frame, so it has to be repainted.
  if S.bufs.frame and S.geo then
    render_frame()
  end
end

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
    dim_unfocused()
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

-- The row the selection just left keeps a ghost of it for three frames. It
-- costs three repaints of the list, which is cheaper than it sounds and is
-- what makes j and k feel like movement instead of a cut.
local trail_timer = nil

local function leave_trail(from)
  if not M.config.animate or from == S.note_idx then
    return
  end
  if trail_timer then
    trail_timer()
  end
  S.trail = { idx = from, step = 1 }
  trail_timer = animate(theme.TRAIL_STEPS, 28, function(_, step)
    if not is_open() then
      S.trail = nil
      return false
    end
    S.trail = step < theme.TRAIL_STEPS and { idx = from, step = step + 1 } or nil
    render_list()
  end)
end

-- Move the selection by items, not by lines: a note takes four lines and the
-- sidebar entries are separated by blank rows.
local function move_list(delta)
  if #S.notes == 0 then
    return
  end
  local idx = math.max(1, math.min(#S.notes, S.note_idx + delta))
  if idx ~= S.note_idx then
    local from = S.note_idx
    S.note_idx = idx
    leave_trail(from)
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

-- The notebook under the sidebar cursor, or nil when the selection is not a
-- notebook row.
local function selected_notebook()
  local item = S.sidebar_items[S.sidebar_idx]
  local f = item and item.filter
  return f and f.kind == "notebook" and f.value or nil
end

-- A notebook is a directory. New ones are nested under the selected notebook,
-- so the tree can be built from the sidebar without leaving it.
local function new_notebook()
  local parent = selected_notebook()
  vim.ui.input({ prompt = ("New notebook%s: "):format(parent and (" in " .. parent) or "") }, function(name)
    name = name and vim.trim(name) or ""
    if name == "" then
      return
    end
    local ok, why = data.create_notebook(parent and (parent .. "/" .. name) or name)
    if not ok then
      return vim.notify(why, vim.log.levels.WARN)
    end
    data.load()
    render_sidebar()
    render_list()
  end)
end

local function delete_notebook()
  local name = selected_notebook()
  if not name then
    return vim.notify("Select a notebook in the sidebar first", vim.log.levels.INFO)
  end
  vim.ui.select({ "No", "Yes" }, { prompt = ("Delete the notebook \"%s\"?"):format(name) }, function(answer)
    if answer ~= "Yes" then
      return
    end
    local ok, why = data.delete_notebook(name)
    if not ok then
      return vim.notify(why, vim.log.levels.WARN)
    end
    if S.filter.kind == "notebook" and S.filter.value == name then
      S.filter = { kind = "all" }
      S.sidebar_idx = 1
    end
    data.load()
    render_sidebar()
    render_list()
    show_note()
  end)
end

-- ------------------------------------------------------- context (@path)

-- What there is to hand to an agent, from the workbook root: every tracked
-- file plus the folders they live in. `git ls-files` is the right list in a
-- repo — it already skips build output and everything in .gitignore. Outside
-- a repo we walk the tree instead, with a cap, because a notes folder is
-- small and a home directory is not.
-- ponytail: 2000 entries is the cap; a repo bigger than that wants a real
-- fuzzy finder fed lazily, not a list.
local function context_candidates(root)
  local files = vim.fn.systemlist({ "git", "-C", root, "ls-files" })
  if vim.v.shell_error ~= 0 then
    files = {}
    for name, kind in vim.fs.dir(root, { depth = 4 }) do
      if kind == "file" and not name:match("^%.") and #files < 2000 then
        table.insert(files, name)
      end
    end
  end

  local dirs, seen, out = {}, {}, {}
  for _, file in ipairs(files) do
    local dir = vim.fn.fnamemodify(file, ":h")
    while dir ~= "." and dir ~= "/" and not seen[dir] do
      seen[dir] = true
      table.insert(dirs, dir .. "/")
      dir = vim.fn.fnamemodify(dir, ":h")
    end
  end
  table.sort(dirs)
  vim.list_extend(out, dirs)
  vim.list_extend(out, files)
  return out
end

-- Where a `@path` is resolved from: the workbook root while the panel is on a
-- repo, the repo of the file being edited outside it, the vault otherwise.
function M.context_root(buf)
  if S.workbook then
    return S.workbook.root
  end
  local name = buf and vim.api.nvim_buf_get_name(buf) or ""
  if name ~= "" then
    local repo = workbooks.git_root(vim.fs.dirname(name))
    if repo then
      return repo
    end
  end
  return data.config.dir
end

-- Candidates, cached: a completion menu asks on every keystroke and
-- `git ls-files` is not free.
local candidate_cache = {}
function M.context_candidates(root)
  local hit = candidate_cache[root]
  if hit and vim.uv.now() - hit.at < 10000 then
    return hit.items
  end
  local items = context_candidates(root)
  candidate_cache[root] = { items = items, at = vim.uv.now() }
  return items
end

-- Pick a file or a folder and drop it into the note as `@path`. That is all
-- an agent needs: it already holds the note, and it reads the files itself.
local function insert_context()
  local root = S.workbook and S.workbook.root or data.config.dir
  local items = context_candidates(root)
  if #items == 0 then
    return vim.notify("Nothing to hand over in " .. root, vim.log.levels.WARN)
  end
  vim.ui.select(items, {
    prompt = ("Context from %s:"):format(vim.fn.fnamemodify(root, ":t")),
    format_item = function(item)
      return (item:sub(-1) == "/" and icons.notebook or icons.context) .. " " .. item
    end,
  }, function(choice)
    if not choice then
      return
    end
    local buf, win = S.bufs.body, S.wins.body
    if not (buf and win and vim.api.nvim_win_is_valid(win)) then
      return
    end
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    -- A space in front unless the line is empty or already ends in one.
    local lead = (col == 0 or line:sub(col, col):match("%s")) and "" or " "
    local text = lead .. "@" .. choice
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_text(buf, row - 1, col, row - 1, col, { text })
    pcall(vim.api.nvim_win_set_cursor, win, { row, col + #text })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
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

-- ───────────────────────────────────────────────────────────────── commands

-- One table drives both the keymaps and the help panel, so the two cannot
-- drift apart.
local COMMANDS = {
  {
    group = "Move",
    items = {
      { "j  k", "Previous / next note" },
      { "gg  G", "First / last note" },
      { "⇥  ⇧⇥", "Next / previous pane" },
      { "⏎", "Edit the note" },
      { "⎋", "Back to the list" },
      { "^h  ^l", "Pane left / right" },
    },
  },
  {
    group = "Filter",
    items = {
      { "t", "Filter by tag" },
      { "b", "Filter by notebook" },
      { "/", "Filter by query (tag: book: status: title:)" },
      { "a", "Show or hide agent activity" },
    },
  },
  {
    group = "Notes",
    items = {
      { "n", "New note" },
      { "T", "Edit the note's tags" },
      { "r", "Rename the title" },
      { "m", "Move to another notebook" },
      { "p", "Pin or unpin" },
      { "s", "Cycle status" },
      { "d", "Trash (nothing is deleted: moves to .trash/)" },
      { "@", "Pick a file or folder as context for the agent (@path)" },
      { "y", "Copy the note reference — hands it to one agent" },
      { "x", "Take it back from the agent holding it" },
      { "O", "Open the note in a buffer, outside the panel" },
      { "g...", "The same from inside the note: gT, gp, gs, gy" },
    },
  },
  {
    group = "Notebooks",
    items = {
      { "N", "New notebook (nested under the selected one)" },
      { "D", "Delete the selected notebook — only if it is empty" },
      { "m", "Move the note to another notebook" },
    },
  },
  {
    group = "Code",
    items = {
      { "w", "Switch workbook (a repo with its notes inside it)" },
      { "W", "Make a folder a workbook" },
      { "M", "Map this repo (entry points, mass, churn)" },
      { "gd", "Jump to the `path:line` under the cursor" },
    },
  },
  {
    group = "Other",
    items = {
      { "R", "Reload from disk" },
      { "?", "This help" },
      { "q", "Close" },
    },
  },
}

-- Help panel: a float above everything else, built from the same table that
-- defines the keymaps. Closes with ?, q or Esc.
local function toggle_help()
  if S.wins.help and vim.api.nvim_win_is_valid(S.wins.help) then
    local win = S.wins.help
    S.wins.help = nil
    -- Focus goes back first: the window is still on screen while it fades,
    -- and the WinLeave guard must not read that as leaving the app.
    focus(S.focus)
    if M.config.animate then
      fade_out(win)
    else
      vim.api.nvim_win_close(win, true)
    end
    return
  end

  -- Each group becomes a block of lines plus the highlight spans for its keys,
  -- so the blocks can be laid out in one column or two without rebuilding them.
  local function build(section)
    local block = { lines = { "  " .. section.group:upper() }, keys = {}, width = 0 }
    block.heading = true
    for _, item in ipairs(section.items) do
      local key, desc = item[1], item[2]
      -- Pad by display width, not bytes: ⇥, ⏎ and ⎋ are multi-byte and a
      -- %-8s would knock the column out of line.
      local text = "   " .. key .. (" "):rep(math.max(0, 9 - vim.fn.strdisplaywidth(key))) .. " " .. desc
      table.insert(block.lines, text)
      table.insert(block.keys, { row = #block.lines - 1, from = 3, len = #key })
      block.width = math.max(block.width, vim.fn.strdisplaywidth(text))
    end
    block.width = math.max(block.width, vim.fn.strdisplaywidth(block.lines[1]))
    return block
  end

  local blocks = vim.tbl_map(build, COMMANDS)
  local tall = 0
  for i, b in ipairs(blocks) do
    tall = tall + #b.lines + (i > 1 and 1 or 0)
  end

  local g = S.geo or geometry()
  local avail = g.frame.height - 6

  -- Two columns when a single one would be clipped. The split point is the
  -- one that leaves the two columns closest in height.
  local columns = { blocks }
  if tall > avail and #blocks > 1 then
    local best, best_diff = 1, math.huge
    for split = 1, #blocks - 1 do
      local a, b = 0, 0
      for i, blk in ipairs(blocks) do
        local h = #blk.lines + 1
        if i <= split then
          a = a + h
        else
          b = b + h
        end
      end
      if math.abs(a - b) < best_diff then
        best, best_diff = split, math.abs(a - b)
      end
    end
    columns = { vim.list_slice(blocks, 1, best), vim.list_slice(blocks, best + 1, #blocks) }
  end

  -- Render column by column into a grid of lines, remembering where each key
  -- landed so the highlights can be applied afterwards.
  -- `lines` is filled out of order and the blank rows between groups are
  -- never assigned, so the tallest row has to be tracked by hand: a table
  -- with holes has no usable length, and nvim_buf_set_lines rejects a nil.
  local lines, marks, offset, bottom = {}, {}, 0, 0
  for ci, column in ipairs(columns) do
    local col_width = 0
    for _, b in ipairs(column) do
      col_width = math.max(col_width, b.width)
    end
    local row = 0
    for bi, b in ipairs(column) do
      if bi > 1 then
        row = row + 1
      end
      for li, text in ipairs(b.lines) do
        local at = row + li - 1
        bottom = math.max(bottom, at + 1)
        lines[at + 1] = lines[at + 1] or ""
        local pad = offset - vim.fn.strdisplaywidth(lines[at + 1])
        lines[at + 1] = lines[at + 1] .. (" "):rep(math.max(0, pad)) .. text
        local group = (li == 1) and "NotesHelpGroup" or "NotesHelpText"
        table.insert(marks, { at, #lines[at + 1] - #text, #text, group })
      end
      for _, k in ipairs(b.keys) do
        local at = row + k.row
        local prefix = #lines[at + 1] - 0
        table.insert(marks, { at, nil, nil, "NotesHelpKey", block = b, key = k, column = ci })
      end
      row = row + #b.lines
    end
    offset = offset + col_width + 4
  end

  for i = 1, bottom do
    lines[i] = lines[i] or ""
  end

  -- Key spans are resolved by searching the rendered text, which is simpler
  -- and sturdier than threading column offsets through the layout.
  local buf = scratch("help")
  set_lines(buf, lines)
  for _, m in ipairs(marks) do
    if m[4] ~= "NotesHelpKey" then
      hl(buf, m[1], m[2], m[3], m[4])
    end
  end
  for _, section in ipairs(COMMANDS) do
    for _, item in ipairs(section.items) do
      local key = item[1]
      for row, text in ipairs(lines) do
        local at = text:find("   " .. key .. " ", 1, true)
        if at then
          hl(buf, row - 1, at + 2, #key, "NotesHelpKey")
        end
      end
    end
  end

  local width, height = 0, bottom
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  local w = math.min(width + 4, g.frame.width - 6)
  local h = math.min(height, avail)
  S.wins.help = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = g.frame.row + math.floor((g.frame.height - h) / 2),
    col = g.frame.col + math.floor((g.frame.width - w) / 2),
    width = w,
    height = h,
    style = "minimal",
    border = "rounded",
    title = ("  %s  Commands "):format(icons.app),
    title_pos = "center",
    zindex = 60,
  })
  vim.wo[S.wins.help].winhighlight =
    "NormalFloat:Normal,FloatBorder:NotesBorderFocus,FloatTitle:NotesFrameTitle"
  if M.config.animate then
    rise(S.wins.help, 2)
    fade(S.wins.help, 0, 6)
  end
  for _, key in ipairs({ "?", "q", "<Esc>" }) do
    map(buf, key, toggle_help, "Close help")
  end
end

-- ------------------------------------------------------------- workbooks

-- A workbook is a folder on disk whose notes live inside it, under `.notes/`.
-- Switching to one repoints the whole panel: the vault, the watcher and the
-- agent activity all follow, because they are all just that directory.

local MAP_TITLE = "Map"

local function workbook_label()
  if S.workbook then
    return S.workbook.label
  end
  return vim.fn.fnamemodify(M.config.home or data.config.dir, ":t")
end

-- The frame title doubles as the "where am I" indicator. Setting it means
-- re-sending the geometry: a bordered float will not take a partial config.
local function set_frame_title()
  local win, g = S.wins.frame, S.geo
  if not (win and vim.api.nvim_win_is_valid(win) and g) then
    return
  end
  pcall(vim.api.nvim_win_set_config, win, {
    relative = "editor",
    row = g.frame.row,
    col = g.frame.col,
    width = g.frame.width,
    height = g.frame.height,
    title = (" %s  %s "):format(icons.app, workbook_label()),
    title_pos = "center",
  })
end

local function use_workbook(entry)
  pcall(flush) -- a pending body write belongs to the vault we are leaving
  S.workbook = entry
  data.config.dir = entry and entry.notes or M.config.home or data.config.dir
  vim.fn.mkdir(data.config.dir, "p")
  data.load()
  S.filter = { kind = "all" }
  S.sidebar_idx, S.note_idx = 1, 1
  S.trail = nil

  if is_open() then
    pcall(agents.stop)
    agents.start(data.config.dir, on_external_change)
    set_frame_title()
    render_sidebar()
    render_list()
    show_note()
    pcall(vim.api.nvim_win_set_cursor, S.wins.list, { 4, 0 })
  end
end

M.use_workbook = use_workbook

--- Register a folder as a workbook and switch to it. Defaults to the repo the
--- panel was opened from, which is the answer nearly every time.
local function new_workbook()
  local origin = S.origin and vim.api.nvim_win_is_valid(S.origin) and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(S.origin))
  local default = (origin and origin ~= "" and workbooks.git_root(vim.fs.dirname(origin)))
    or workbooks.git_root(vim.uv.cwd())
    or vim.uv.cwd()

  vim.ui.input({ prompt = "Workbook folder: ", default = default .. "/", completion = "dir" }, function(dir)
    if not dir or vim.trim(dir) == "" then
      return
    end
    dir = vim.trim(dir):gsub("/$", "")
    if not vim.uv.fs_stat(dir) then
      vim.notify(dir .. " does not exist", vim.log.levels.ERROR)
      return
    end
    local entry = workbooks.add(dir)
    use_workbook(entry)
    vim.notify(("Workbook %s — notes in %s"):format(entry.label, entry.notes))
  end)
end

local function pick_workbook()
  local entries = {
    { label = vim.fn.fnamemodify(M.config.home or data.config.dir, ":t") .. "  (personal)", entry = nil },
  }
  for _, wb in ipairs(workbooks.list()) do
    table.insert(entries, { label = ("%s  %s"):format(wb.label, vim.fn.fnamemodify(wb.root, ":~")), entry = wb })
  end
  table.insert(entries, { label = "New workbook from a folder...", new = true })

  vim.ui.select(entries, {
    prompt = "Workbook",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.new then
      new_workbook()
    else
      use_workbook(choice.entry)
    end
  end)
end

-- --------------------------------------------------------------- the map

-- Generate (or regenerate) the map of the workbook's repository. The generated
-- sections are replaced wholesale and everything you wrote under "What I
-- understood" is kept: the churn and the sizes go stale, your notes do not.
local function build_map()
  if not S.workbook then
    vim.notify("The map is per workbook. Press W to make this repo one.", vim.log.levels.WARN)
    return
  end

  local existing
  for _, note in ipairs(data.notes) do
    if note.title == MAP_TITLE or note.title == ("Map of " .. S.workbook.label) then
      existing = note
      break
    end
  end

  -- Keep whatever is written under the last heading. The generated sections
  -- go stale every time the repo moves; your conclusions do not.
  local kept = {}
  if existing then
    existing = data.reload_note(existing.path) or existing
    local keeping = false
    for _, line in ipairs(existing.body or {}) do
      if line:match("^##%s+What I understood") then
        keeping = true
      elseif keeping then
        table.insert(kept, line)
      end
    end
  end

  vim.notify("Mapping " .. S.workbook.label .. "...")
  local lines = codemap.render(S.workbook.root, { churn = M.config.map_churn, label = S.workbook.label })
  if #kept > 0 then
    vim.list_extend(lines, kept)
  end

  local note = existing or data.create("Map of " .. S.workbook.label, "")
  note.body = lines
  note.pinned = true
  data.set_tags(note, { "map" }) -- writes the frontmatter and saves
  local fresh = data.reload_note(note.path) or note

  rerender_keeping(fresh.id)
  focus("body")
  vim.notify(("Mapped %s — annotate the rows, delete the ones that do not matter"):format(S.workbook.label))
end

-- ------------------------------------------------------------ references

-- Jump from a `path:line` in a note to the code it points at. Closes the
-- panel: you asked to go and read the file, not to peek at it.
local function goto_ref()
  local buf = vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  local ref = refs.parse(lines[row] or "")
  local root = S.workbook and S.workbook.root or data.config.dir

  -- No `path:line`? Then an `@path` on the line, which is the other way a
  -- note points at something: a whole file or folder, not one line of it.
  if not ref then
    local context = refs.contexts(lines[row] or "")[1]
    if not context then
      vim.notify("No `path:line` or @path reference on this line", vim.log.levels.WARN)
      return
    end
    local target = refs.resolve(root, context)
    if not vim.uv.fs_stat(target) then
      vim.notify(("@%s does not exist (looked in %s)"):format(context, root), vim.log.levels.ERROR)
      return
    end
    local origin = S.origin
    pcall(flush)
    M.close()
    if origin and vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
    vim.cmd.edit(vim.fn.fnameescape(target))
    return
  end

  local anchor = refs.anchor(lines, row)
  local origin = S.origin
  pcall(flush)
  M.close()

  local ok, reason = refs.open(root, ref, anchor, origin)
  if not ok then
    vim.notify(reason, vim.log.levels.ERROR)
  end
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
    map(buf, "N", new_notebook, "New notebook")
    map(buf, "D", delete_notebook, "Delete the selected notebook (must be empty)")
    map(buf, "R", reload, "Reload from disk")
    map(buf, "@", insert_context, "Hand a file or folder to the agent (@path)")
    map(buf, "O", function()
      M.open_in_buffer()
    end, "Open the note in a buffer, outside the panel")
    map(buf, "w", pick_workbook, "Switch workbook")
    map(buf, "W", new_workbook, "Make a folder a workbook")
    map(buf, "M", build_map, "Map this repo")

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

  -- ── Help, from any pane ─────────────────────────────────────────────────
  for _, pane in ipairs(PANES) do
    map(S.bufs[pane], "?", toggle_help, "Commands")
  end

  -- ── Filters ─────────────────────────────────────────────────────────────
  local function pick(items, prompt, on_choice)
    if #items == 0 then
      return vim.notify("Nothing to pick yet", vim.log.levels.INFO)
    end
    vim.ui.select(items, { prompt = prompt }, function(choice)
      if choice then
        on_choice(choice)
      end
    end)
  end

  local function apply_filter(filter)
    S.filter = filter
    S.note_idx = 1
    -- The sidebar selection follows the filter when a row represents it; for
    -- a typed query there is no such row, so it stays where it was.
    for i, item in ipairs(S.sidebar_items) do
      if vim.deep_equal(item.filter, filter) then
        S.sidebar_idx = i
        break
      end
    end
    render_sidebar()
    render_list()
    show_note()
    focus("list")
  end

  local function filter_by_tag()
    local counts = data.tag_counts()
    local tags = {}
    for tag, n in pairs(counts) do
      table.insert(tags, ("%s  (%d)"):format(tag, n))
    end
    table.sort(tags)
    pick(tags, "Tag:", function(choice)
      apply_filter({ kind = "tag", value = choice:match("^(.-)%s%s") })
    end)
  end

  local function filter_by_notebook()
    local books = { "All Notes" }
    for _, nb in ipairs(data.notebooks) do
      table.insert(books, nb.name)
    end
    pick(books, "Notebook:", function(choice)
      apply_filter(choice == "All Notes" and { kind = "all" } or { kind = "notebook", value = choice })
    end)
  end

  local function filter_by_query()
    vim.ui.input({ prompt = "Filter: " }, function(query)
      if query and vim.trim(query) ~= "" then
        apply_filter({ kind = "query", value = vim.trim(query) })
      elseif query then
        apply_filter({ kind = "all" })
      end
    end)
  end

  -- ── Note actions ────────────────────────────────────────────────────────
  local function edit_tags()
    local note = current_note()
    if not note then
      return
    end
    vim.ui.input({ prompt = "Tags: ", default = table.concat(note.tags, ", ") }, function(input)
      if not input then
        return
      end
      local tags = {}
      for tag in input:gmatch("[^,]+") do
        tag = vim.trim(tag)
        if tag ~= "" then
          table.insert(tags, tag)
        end
      end
      data.set_tags(note, tags)
      rerender_keeping(note.id)
    end)
  end

  local function rename_note()
    local note = current_note()
    if not note then
      return
    end
    vim.ui.input({ prompt = "Title: ", default = note.title }, function(title)
      if title and vim.trim(title) ~= "" then
        data.rename(note, vim.trim(title))
        rerender_keeping(note.id)
      end
    end)
  end

  local function move_note()
    local note = current_note()
    if not note then
      return
    end
    local books = { "(root)" }
    for _, nb in ipairs(data.notebooks) do
      table.insert(books, nb.name)
    end
    pick(books, "Move to:", function(choice)
      data.move(note, choice == "(root)" and "" or choice)
      data.load()
      rerender_keeping(note.id)
    end)
  end

  local function trash_note()
    local note = current_note()
    if not note then
      return
    end
    vim.ui.select({ "No", "Yes" }, { prompt = ("Trash \"%s\"?"):format(note.title) }, function(answer)
      if answer == "Yes" then
        data.trash(note)
        render_sidebar()
        render_list()
        show_note()
      end
    end)
  end

  for _, buf in ipairs({ S.bufs.sidebar, S.bufs.list }) do
    map(buf, "t", filter_by_tag, "Filter by tag")
    map(buf, "b", filter_by_notebook, "Filter by notebook")
    map(buf, "/", filter_by_query, "Filter by query")
  end
  local function toggle_pin()
    local note = current_note()
    if note then
      note.pinned = not note.pinned
      data.save(note)
      rerender_keeping(note.id)
    end
  end

  local function cycle_status()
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
  end

  -- Handing a note to an agent: `y` copies its reference, and that reference
  -- is the grant. Whichever client presents it first claims the note; the
  -- others are refused, so a note given to Copilot stays invisible to Claude.
  local function share_note()
    local note = current_note()
    if not note then
      return
    end
    local ref = data.share(note)
    vim.fn.setreg("+", ref)
    vim.notify(
      ("Copied %s — the first agent you paste it to gets this note"):format(ref),
      vim.log.levels.WARN
    )
    rerender_keeping(note.id)
  end

  local function revoke_note()
    local note = current_note()
    if not note then
      return
    end
    local holder = data.holder(note)
    if not holder then
      return vim.notify("No agent holds this note", vim.log.levels.INFO)
    end
    data.revoke(note)
    vim.notify(
      ("Taken back from %s: %s"):format(holder == "pending" and "whoever claimed it" or holder, note.title),
      vim.log.levels.INFO
    )
    rerender_keeping(note.id)
  end

  -- The actions act on the selected note, so they work from every pane. In
  -- the sidebar and the list they are the bare letter; in the body, where you
  -- are typing, they go behind `g` — a notes editor that eats `p`, `d`, `r`
  -- and `y` to pin and rename is worse than one you have to prefix.
  local NOTE_ACTIONS = {
    { "T", edit_tags, "Edit the note's tags" },
    { "r", rename_note, "Rename the title" },
    { "m", move_note, "Move to another notebook" },
    { "d", trash_note, "Trash the note" },
    { "p", toggle_pin, "Pin or unpin" },
    { "s", cycle_status, "Cycle status" },
    { "y", share_note, "Copy the note reference (hands it to one agent)" },
    { "x", revoke_note, "Take the note back from the agent holding it" },
  }

  for _, action in ipairs(NOTE_ACTIONS) do
    local key, fn, desc = action[1], action[2], action[3]
    map(S.bufs.list, key, fn, desc)
    map(S.bufs.sidebar, key, fn, desc)
    map(S.bufs.body, "g" .. key, fn, desc)
  end
  map(S.bufs.list, "gg", function()
    move_list(-#S.notes)
  end, "First note")
  map(S.bufs.list, "G", function()
    move_list(#S.notes)
  end, "Last note")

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

  map(S.bufs.body, "<Esc>", function()
    focus("list")
  end, "Back to the list")

  -- gd where it already means "go to the definition". The list gets it too,
  -- so a map note can be navigated without entering the body.
  for _, buf in ipairs({ S.bufs.body, S.bufs.list }) do
    map(buf, "gd", goto_ref, "Jump to the code the reference points at")
  end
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
    callback = function()
      save_body()
      highlight_body_tags(S.bufs.body)
    end,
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
        -- A float on top is a picker, a prompt or the help panel — part of
        -- the app's own flow. Only a move to a real window means the user
        -- left, and that is what closes it.
        local ok, config = pcall(vim.api.nvim_win_get_config, cur)
        if ok and config.relative ~= "" then
          return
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

-- An external write (an agent, a git pull, a sync client) refreshes the notes
-- in place: bell and amber tint in the list, and the body reloaded
-- when it is the note on screen.
--
-- The event's filename is NOT trusted. macOS coalesces filesystem events, so
-- a burst that touches both a note and the activity log can arrive as a
-- single notification naming only the log — which is exactly how an agent
-- writes. Every sweep therefore compares mtimes against what is in memory and
-- reloads whatever actually moved, including files the panel had never seen.
-- ponytail: one stat() per note per sweep. Fine for a vault of this size;
-- revisit if it ever holds thousands.
function on_external_change(kind, path)
  if not is_open() then
    return
  end

  -- Every known note whose file no longer matches the copy in memory, plus
  -- the path the watcher happened to name (which may be one we do not know
  -- about yet, i.e. a note an agent just created).
  local stale = {}
  for _, note in ipairs(data.notes) do
    if data.disk_changed(note) ~= false then -- true, or nil for a file that is gone
      stale[note.path] = true
    end
  end
  if kind == "note" and path then
    stale[path] = true
  end

  local changed = {}
  for p in pairs(stale) do
    local note = data.reload_note(p)
    if note then
      note.unread = true
      table.insert(changed, note)
    end
  end
  local open_note = current_note()
  render_sidebar()
  render_list()
  for _, note in ipairs(changed) do
    if open_note and open_note.path == note.path then
      show_note() -- clears `unread`: you are looking at the note...
      -- ...unless you are not. Reading it means being in the editor; with the
      -- focus anywhere else the note stays marked as needing a look.
      note.unread = S.focus ~= "body" or nil
      render_list()
      break
    end
  end
end

-- ---------------------------------------------------------------- animation

-- The opening: the whole window rises three rows into place while its panes
-- fade in one after another.
--
-- Only the position moves, never the size. The body wraps, so animating the
-- width would reflow the text on every frame and read as a glitch.
local function slide_in(lift)
  local g = S.geo
  if not g then
    return
  end
  animate(10, 0, function(t)
    if not is_open() then
      return false
    end
    local dy = math.floor(lift * (1 - t) + 0.5)
    for pane, geo in pairs(g) do
      local win = S.wins[pane]
      if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_set_config, win, {
          relative = "editor",
          row = geo.row + dy,
          col = geo.col,
          width = geo.width,
          height = geo.height,
        })
      end
    end
  end)
end

local function fade_in()
  slide_in(3)
  for _, entry in ipairs({ { "frame", 0 }, { "sidebar", 30 }, { "list", 55 }, { "header", 75 }, { "body", 75 } }) do
    fade(S.wins[entry[1]], entry[2])
  end
  -- The fade ends on winblend 0 for every pane, so the focus dim goes on
  -- after it, not before.
  vim.defer_fn(function()
    if is_open() then
      dim_unfocused()
    end
  end, 260)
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

  -- Where files opened from a reference will land, and the repo whose
  -- workbook this should be.
  S.origin = vim.api.nvim_get_current_win()
  M.config.home = M.config.home or data.config.dir

  -- Opening the panel from inside a registered workbook switches to it. The
  -- notes of a repo live in that repo, so that is where you meant to be; the
  -- frame title says which one you are in.
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= "" then
    local owner = workbooks.owning(name)
    if owner and (not S.workbook or S.workbook.root ~= owner.root) then
      S.workbook = owner
      data.config.dir = owner.notes
      S.filter = { kind = "all" }
      S.sidebar_idx, S.note_idx = 1, 1
    end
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
    title = (" %s  %s "):format(icons.app, workbook_label()),
    title_pos = "center",
    footer = "  ?  commands  ",
    footer_pos = "right",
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
  else
    dim_unfocused()
  end
end

function M.toggle()
  if is_open() then
    M.close()
  else
    M.open()
  end
end

--- @param opts table|nil
---   dir       ruta del vault (por defecto ~/notes-ui)
---   width     ancho máximo de la ventana
---   height    alto máximo
---   animate   fundido de entrada
function M.setup(opts)
  opts = opts or {}
  if opts.dir then
    data.config.dir = vim.fn.expand(opts.dir)
    opts = vim.tbl_extend("force", opts, { dir = nil })
  end
  M.config = vim.tbl_extend("force", M.config, opts)
  M.config.home = data.config.dir
  -- { kiro = "X" } — matched by substring against the client's name, newest
  -- first, so an entry here beats the built-in one.
  for name, glyph in pairs(opts.client_icons or {}) do
    table.insert(icons.clients, 1, { name:lower(), glyph })
  end
end

--- Append the cursor line (or a range) of the current buffer to the map of the
--- workbook it belongs to, as an annotatable reference, and open the panel on
--- it so the annotation is the next thing you type.
---
--- This is the whole loop: see something, keep where it is, say what it does.
--- @param opts table|nil { from = <line>, to = <line> }
function M.capture(opts)
  opts = opts or {}
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" then
    vim.notify("This buffer is not a file", vim.log.levels.WARN)
    return
  end

  local owner = workbooks.owning(path)
  if not owner then
    local root = workbooks.git_root(vim.fs.dirname(path))
    if not root then
      vim.notify("Not inside a workbook. Open the panel and press W.", vim.log.levels.WARN)
      return
    end
    owner = workbooks.add(root)
    vim.notify(("%s is a workbook now — notes in %s"):format(owner.label, owner.notes))
  end

  local lines = refs.capture(owner.root, opts)

  if S.workbook and S.workbook.root == owner.root and is_open() then
    pcall(flush)
  end
  S.workbook = owner
  data.config.dir = owner.notes
  data.load()

  local note
  for _, candidate in ipairs(data.notes) do
    if candidate.title == "Map of " .. owner.label then
      note = candidate
      break
    end
  end
  if not note then
    note = data.create("Map of " .. owner.label, "")
    note.body = codemap.render(owner.root, { churn = M.config.map_churn, label = owner.label })
  end

  -- At the end of the note, which is inside the section you annotate in.
  local body = vim.deepcopy(note.body or {})
  if #body > 0 and vim.trim(body[#body]) ~= "" then
    table.insert(body, "")
  end
  vim.list_extend(body, lines)
  note.body = body
  data.save(note)

  M.close()
  M.open()
  for i, candidate in ipairs(S.notes) do
    if candidate.path == note.path then
      S.note_idx = i
      break
    end
  end
  M.goto_capture(note)
end

--- Put the cursor at the end of the last reference of `note` in the body pane.
function M.goto_capture(note)
  render_list()
  show_note()
  focus("body")
  local buf = S.bufs.body
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = #lines, 1, -1 do
    if refs.parse(lines[i]) then
      pcall(vim.api.nvim_win_set_cursor, S.wins.body, { i, #lines[i] })
      vim.cmd("startinsert!")
      return
    end
  end
end

-- The selected note as an ordinary file, outside the app. The panel closes:
-- you asked for the buffer, not for a preview of it. A command rather than a
-- key — it is a way out of the app, not an action inside it.
function M.open_in_buffer()
  if not is_open() then
    return vim.notify("Open the notes panel first", vim.log.levels.INFO)
  end
  local note = current_note()
  if not note then
    return vim.notify("No note selected", vim.log.levels.INFO)
  end
  local path, origin = note.path, S.origin
  pcall(flush)
  M.close()
  if origin and vim.api.nvim_win_is_valid(origin) then
    vim.api.nvim_set_current_win(origin)
  end
  vim.cmd.edit(vim.fn.fnameescape(path))
end

vim.api.nvim_create_user_command("Notes", M.toggle, { desc = "Notes" })

vim.api.nvim_create_user_command(
  "NotesOpen",
  M.open_in_buffer,
  { desc = "Open the selected note in a buffer, outside the panel" }
)

-- Works from any buffer, with or without a range:
--
--     :NotesCapture          the cursor line
--     :'<,'>NotesCapture     the selection
vim.api.nvim_create_user_command("NotesCapture", function(cmd)
  M.capture(cmd.range > 0 and { from = cmd.line1, to = cmd.line2 } or nil)
end, { range = true, desc = "Capture this code location into the repo's map" })

vim.api.nvim_create_user_command("NotesWorkbook", function(cmd)
  local entry = workbooks.add(cmd.args ~= "" and cmd.args or (workbooks.git_root(vim.uv.cwd()) or vim.uv.cwd()))
  M.use_workbook(entry)
  vim.notify(("Workbook %s — notes in %s"):format(entry.label, entry.notes))
end, { nargs = "?", complete = "dir", desc = "Register a folder as a workbook" })

return M
