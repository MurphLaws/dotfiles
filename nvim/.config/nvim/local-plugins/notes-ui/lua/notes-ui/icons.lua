-- Nerd Font glyphs written as byte escapes, so the file stays ASCII and
-- survives editors and tools that strip the Private Use Area. Same trick as
-- local-plugins/taskwarrior-notes.
local M = {
  app = "\xEF\x85\x9C", -- U+F15C  file-text-o
  all = "\xEF\x80\xAD", -- U+F02D  book
  template = "\xEF\x89\x8D", -- U+F24D  clone
  notebook = "\xEF\x81\xBB", -- U+F07B  folder
  trash = "\xEF\x87\xB8", -- U+F1F8  trash
  pin = "\xEF\x82\x8D", -- U+F08D  thumb-tack
  tag = "\xEF\x80\xAB", -- U+F02B  tag
  active = "\xEF\x81\x8B", -- U+F04B  play
  on_hold = "\xEF\x81\x8C", -- U+F04C  pause
  completed = "\xEF\x80\x8C", -- U+F00C  check
  dropped = "\xEF\x80\x8D", -- U+F00D  times
  agent = "\xEF\x84\xA0", -- U+F120  terminal; stands in for the client icon
  chevron_down = "\xEF\x81\xB8", -- U+F078  chevron-down
  chevron_right = "\xEF\x81\x94", -- U+F054  chevron-right
  unlocked = "\xEF\x82\x9C", -- U+F09C  unlock-alt: the note is visible to agents
  write = "\xEF\x81\x80", -- U+F040  pencil: an agent wrote the note
  read = "\xEF\x81\xAE", -- U+F06E  eye: an agent only read it
  context = "\xEF\x83\x81", -- U+F0C1  link: an @path handed to the agent
  bell = "\xEF\x83\xB3", -- U+F0F3  bell: an agent wrote here and you have not looked
  -- Braille spinner, the frame an agent is working on a note. Not PUA, so it
  -- renders without a Nerd Font too.
  spinner = {
    "\xE2\xA0\x8B",
    "\xE2\xA0\x99",
    "\xE2\xA0\xB9",
    "\xE2\xA0\xB8",
    "\xE2\xA0\xBC",
    "\xE2\xA0\xB4",
    "\xE2\xA0\xA6",
    "\xE2\xA0\xA7",
    "\xE2\xA0\x87",
    "\xE2\xA0\x8F",
  },
  dot = "\xE2\x97\x8F", -- U+25CF  ● (not PUA, kept here for symmetry)
}

-- Who is holding a note, by glyph. The name is a sentence; the glyph is a
-- thing you recognise at a glance, which is what a header wants. Matched by
-- substring against the client name the agent reported, lowercased, so
-- "Claude Code (CLI)" and "claude-code" both land on the same icon.
--
-- The glyphs and the colours are the ones already used for the tab icons in
-- ~/.tmux.conf: the same tool should not look like two different things
-- depending on which window you are in.
--
-- Add your own with `setup({ client_icons = { kiro = { "X", "#9046ff" } } })`;
-- a client with no entry gets the terminal.
M.clients = {
  { "claude", "\xEE\xB2\x82", "#d77757" }, -- U+EC82
  { "copilot", "\xEE\xB0\x9E", "#bf68d9" }, -- U+EC1E
  { "kiro", "\xF3\xB0\x8A\xA0", "#9046ff" }, -- U+F02A0
  { "cursor", "\xEF\x89\x86", "#4fa6ed" }, -- U+F246  i-beam
  { "codex", "\xEF\x81\xA9", "#10a37f" }, -- U+F069  asterisk
  { "openai", "\xEF\x81\xA9", "#10a37f" },
  { "gemini", "\xEF\x80\x85", "#4285f4" }, -- U+F005  star
}

-- The glyph and brand colour for a client name. Falls back to the terminal
-- and no colour of its own.
function M.client(name)
  local lower = (name or ""):lower()
  for _, entry in ipairs(M.clients) do
    if lower:find(entry[1], 1, true) then
      return entry[2], entry[3]
    end
  end
  return M.agent, nil
end

return M
