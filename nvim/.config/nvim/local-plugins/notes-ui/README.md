# notes-ui

A three-pane notes app inside Neovim, over plain markdown files. Built to
replace Inkdrop, down to the agent panel — without the subscription and
without a database.

```
╭──────────────────────────── Notes ─────────────────────────────╮
│ notebooks  │ notes          │ # The note                       │
│ statuses   │ ● title        │                                  │
│ tags       │   date  tags   │ written straight to disk         │
│ agents     │                │                                  │
╰─────────────────────────────────────────  ?  commands  ────────╯
```

- **The directory is the state.** Notebooks are directories, metadata lives in
  YAML frontmatter, nothing else is stored anywhere. Edit a note with any other
  tool and the panel picks it up.
- **The body pane is a real buffer.** You type in it, it is written back after
  a moment, and render-markdown (or anything else) decorates it as usual.
- **The agents are part of the app.** An MCP server reads and writes the same
  files, and the sidebar shows which session touched what and when.
- **Nothing is shared with an agent by default.** A note reaches an agent only
  when you hand it over, one note at a time.

## Install

Any plugin manager, or none. With lazy.nvim, pointing it at a directory of
your own:

```lua
{
  dir = vim.fn.stdpath("config") .. "/local-plugins/notes-ui",
  opts = { dir = "~/notes-ui" },
  keys = { { "<leader>nn", "<cmd>Notes<cr>", desc = "Notes" } },
}
```

`dir` has no sensible default beyond `~/notes-ui`, and that is deliberate:
pointing it at an existing vault makes every note in it editable and
auto-saved from the panel, which is not a plugin's decision to make.

Requires Neovim 0.10+. A Nerd Font for the icons. `:checkhealth notes-ui`
reports on the vault, the agent side and the font.

## Options

| Option | Default | |
|---|---|---|
| `dir` | `~/notes-ui` | the vault |
| `width` / `height` | `170` / `44` | maximum size of the app window |
| `sidebar_width` / `list_width` | `26` / `46` | pane widths, clamped to the window |
| `animate` | `true` | fade and slide on open, trail on the selection |

## Commands

`:Notes` opens and closes it. Inside, `?` lists every key — that panel is
generated from the same table that defines the keymaps, so it cannot go stale.

## The note format

```yaml
---
title: Fixing the double jump
tags: [godot, bug]
status: active        # active | onHold | completed | dropped
pinned: false
id: 3f9a2c71          # written the first time you hand the note over
---
```

Fields the panel does not know about are preserved on save: only the managed
ones are rewritten.

## Handing a note to an agent

`y` on a note copies a reference — `note:3f9a2c71` — to the clipboard. Paste it
to Claude Code, to Copilot, to whatever speaks MCP. **The first client that
uses it keeps the note**, and from then on no other client can read it: a note
handed to Copilot does not exist for Claude, and the other way round. `x` takes
it back.

Grants live in `<vault>/.agent-grants.json`, agent activity in
`<vault>/.agent-activity.jsonl`. The server (`notes-mcp.py`, in the `notes`
package of the dotfiles) enforces them; the panel only shows them.

The point is that the vault can hold notes that must not pass through a model.
There is no "allow everything" switch, and the server resolves references only
— a path is never a valid argument.

## Layout, for whoever touches the drawing code

Three things are easy to get wrong and were each a bug once:

1. **A bordered float positions its outer box; a borderless one positions its
   text.** The frame and the panes therefore do not share a coordinate origin.
2. **The dividers are painted in the frame buffer**, cell by cell, in the
   columns the panes leave free. A border made of empty strings paints blank
   cells over the frame instead.
3. **Those lines are built cell by cell with their byte offsets tracked
   separately.** `string.sub` arithmetic over multi-byte box-drawing glyphs
   puts the divider in the wrong column.

## Tests

```
nvim --headless -c 'luafile local-plugins/notes-ui/test.lua' -c 'qa!'
```

A temporary vault, never a real one. Covers the frontmatter round-trip,
write-through, the query language, rename/move/trash, the grants, and the
edge cases that have broken it before (no vault, no frontmatter, a title that
slugs to nothing, a note that vanished from disk).
