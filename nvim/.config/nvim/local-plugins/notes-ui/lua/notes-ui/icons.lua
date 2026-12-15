-- Nerd Font glyphs written as byte escapes, so the file stays ASCII and
-- survives editors and tools that strip the Private Use Area. Same trick as
-- local-plugins/taskwarrior-notes.
return {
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
  dot = "\xE2\x97\x8F", -- U+25CF  ● (not PUA, kept here for symmetry)
}
