-- notes-ui palette, derived from the active colorscheme. Nothing is
-- hardcoded: it is recomputed on the ColorScheme autocmd.
--
-- Oxide runs with transparent=true so ghostty's translucency shows through,
-- which means the panes paint NO background of their own: the hierarchy comes
-- from dividers, color and weight instead of blocks of fill.

local M = {}

local function hexof(group, attr, fallback)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
  if ok and hl and hl[attr] then
    return string.format("#%06x", hl[attr])
  end
  return fallback
end

-- Blend two hex colors, `amount` 0 = a, 1 = b.
local function blend(a, b, amount)
  local function parts(h)
    return tonumber(h:sub(2, 3), 16), tonumber(h:sub(4, 5), 16), tonumber(h:sub(6, 7), 16)
  end
  local ar, ag, ab = parts(a)
  local br, bg, bb = parts(b)
  return string.format(
    "#%02x%02x%02x",
    math.floor(ar + (br - ar) * amount),
    math.floor(ag + (bg - ag) * amount),
    math.floor(ab + (bb - ab) * amount)
  )
end

-- How many frames the selection trail lasts. The highlight groups and the
-- timer that walks them both read this.
M.TRAIL_STEPS = 3
local TRAIL_STEPS = M.TRAIL_STEPS

function M.palette()
  local text = hexof("Normal", "fg", "#e6e6e6")
  local muted = hexof("Comment", "fg", "#6b7280")
  return {
    text = text,
    muted = muted,
    faint = blend(muted, "#000000", 0.35), -- dividers: dimmer than a comment
    accent = hexof("Function", "fg", "#8aadf4"),
    red = hexof("DiagnosticError", "fg", "#ed8796"),
    green = hexof("DiagnosticOk", "fg", "#a6da95"),
    yellow = hexof("DiagnosticWarn", "fg", "#eed49f"),
    blue = hexof("DiagnosticInfo", "fg", "#8aadf4"),
    purple = hexof("DiagnosticHint", "fg", "#c6a0f6"),
    -- Background of the selected row and of the focused pane.
    -- CursorLine is usually tuned per theme; Visual is the fallback.
    sel_bg = hexof("CursorLine", "bg", hexof("Visual", "bg", "#2a2e36")),
  }
end

-- Groups are set unconditionally so they override anything left behind by a
-- previous load of the theme.
-- A flash has to read as a tint, not a slab of color: the accent is pulled
-- most of the way down towards the selection background.
local function blend_hl(accent, base)
  return blend(base, accent, 0.28)
end

function M.apply()
  local p = M.palette()
  local hl = vim.api.nvim_set_hl
  local function set(name, opts)
    hl(0, "Notes" .. name, opts)
  end

  set("Title", { fg = p.accent, bold = true })
  set("Section", { fg = p.faint, bold = true })
  set("Item", { fg = p.text })
  set("ItemDim", { fg = p.muted })
  set("Count", { fg = p.faint })
  set("Divider", { fg = p.faint })
  set("Icon", { fg = p.muted })
  set("IconActive", { fg = p.accent })

  -- Selection: accent bar on the left plus a faint background across the row.
  set("Sel", { bg = p.sel_bg })
  set("SelText", { fg = p.text, bg = p.sel_bg, bold = true })
  set("SelDim", { fg = p.muted, bg = p.sel_bg })
  set("SelBar", { fg = p.accent, bg = p.sel_bg })
  -- Unfocused pane: the selection stays, but its bar dims. That is the app's
  -- focus cue, since the real cursor is hidden.
  set("SelBarDim", { fg = p.faint, bg = p.sel_bg })

  -- Frame chrome: border, title and key hints.
  set("Border", { fg = p.faint })
  set("BorderFocus", { fg = p.accent, bold = true })
  set("Frame", { fg = p.muted })
  set("FrameTitle", { fg = p.accent, bold = true })
  set("FrameFooter", { fg = p.faint })

  set("HelpKey", { fg = p.accent, bold = true })
  set("HelpGroup", { fg = p.faint, bold = true })
  set("HelpText", { fg = p.text })

  set("StatusActive", { fg = p.blue })
  set("StatusOnHold", { fg = p.yellow })
  set("StatusCompleted", { fg = p.green })
  set("StatusDropped", { fg = p.red })
  set("Pin", { fg = p.yellow })

  -- Agent activity: teal for reads, amber for writes and unread notes. Same
  -- code Inkdrop uses, so the colors mean the same thing here.
  set("AgentRead", { fg = p.green })
  set("AgentWrite", { fg = p.yellow })
  -- The bell: green, same as the tint of the row it sits on.
  set("Unread", { fg = p.green })
  -- Agent access: the one thing in the panel worth noticing at a glance.
  set("Shared", { fg = p.purple, bold = true })
  -- `@path` in a note body: a pointer at a file, so it reads like a link.
  set("Context", { fg = p.blue, underline = true })
  set("AgentCount", { fg = p.text, bold = true })
  -- The row is tinted for as long as the state lasts, not for a moment, and
  -- the two states read at a glance: orange means an agent is in there right
  -- now, green means it finished and left you something to look at. Reads and
  -- writes share the orange — while it is happening the distinction does not
  -- change what you do about it.
  local orange = blend(p.yellow, p.red, 0.45)
  set("Working", { fg = orange })
  set("FlashRead", { bg = blend_hl(orange, p.sel_bg) })
  set("FlashWrite", { bg = blend_hl(orange, p.sel_bg) })
  set("TintUnread", { bg = blend(p.sel_bg, p.green, 0.16) })

  -- Selection trail: the row you just left keeps a fading ghost of the
  -- selection for three frames, so a jump reads as movement instead of a cut.
  -- Trail1 is the freshest, Trail3 the faintest.
  local ground = hexof("Normal", "bg", "#1e2030")
  for i = 1, TRAIL_STEPS do
    local amount = (TRAIL_STEPS + 1 - i) / (TRAIL_STEPS + 1)
    set("Trail" .. i, { bg = blend(ground, p.sel_bg, amount) })
    set("TrailBar" .. i, {
      fg = blend(ground, p.accent, amount),
      bg = blend(ground, p.sel_bg, amount),
    })
  end

  -- Tags are declared nowhere, so the color comes from the name itself: same
  -- name, same color, always. Each is drawn as a chip (a faint background of
  -- the same hue) so it stands out in a list full of grey text.
  M._tag_palette = { p.blue, p.green, p.yellow, p.purple, p.red, p.accent }
  M._tag_base = p.sel_bg
  M._tag_made = {}
end

-- One highlight group per client, in its own brand colour, made on first use
-- the same way tag chips are.
function M.client_hl(name)
  local icons = require("notes-ui.icons")
  local _, color = icons.client(name)
  if not color then
    return "NotesShared"
  end
  local group = "NotesClient" .. (name:gsub("%W", "_"))
  M._clients = M._clients or {}
  if not M._clients[group] then
    vim.api.nvim_set_hl(0, group, { fg = color, bold = true })
    M._clients[group] = true
  end
  return group
end

-- Sum of the name's bytes: cheap, stable across sessions, and spreads well
-- over a small palette.
local function tag_index(tag)
  local sum = 0
  for i = 1, #tag do
    sum = sum + tag:byte(i) * i
  end
  return (sum % #M._tag_palette) + 1
end

local function sanitize(tag)
  return (tag:gsub("%W", "_"))
end

-- Returns a tag's chip highlight group, creating it on first use. `plain`
-- gives the background-less variant used in the sidebar.
function M.tag_hl(tag, plain)
  if not M._tag_palette then
    M.apply()
  end
  local key = (plain and "p:" or "c:") .. tag
  if M._tag_made[key] then
    return M._tag_made[key]
  end
  local color = M._tag_palette[tag_index(tag)]
  local name = "NotesTag" .. (plain and "Dot" or "Chip") .. sanitize(tag)
  if plain then
    vim.api.nvim_set_hl(0, name, { fg = color, bold = true })
  else
    vim.api.nvim_set_hl(0, name, { fg = color, bg = blend(M._tag_base, color, 0.22), bold = true })
  end
  M._tag_made[key] = name
  return name
end

return M
