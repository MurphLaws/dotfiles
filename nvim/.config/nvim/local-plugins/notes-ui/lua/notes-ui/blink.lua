-- A blink.cmp source for `@path`: type `@` in a note and the files and
-- folders of the repo show up in the completion menu.
--
-- Why a source and not just the picker on a key: because `@` is something you
-- type in the middle of a sentence, in insert mode, and stopping to open a
-- picker breaks the sentence. The picker (`@` in normal mode) stays for when
-- you do not remember the path at all.
--
-- Register it in the blink config:
--
--     sources = {
--       default = { "lsp", "path", "notes_context" },
--       providers = {
--         notes_context = { name = "@path", module = "notes-ui.blink" },
--       },
--     }

local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:get_trigger_characters()
  return { "@" }
end

function M:enabled()
  -- Notes only. In code `@` means a decorator, an annotation or an email.
  return vim.bo.filetype == "markdown"
end

function M:get_completions(ctx, callback)
  local line = ctx.line:sub(1, ctx.cursor[2])
  local at = line:match(".*()@[^%s`]*$")
  if not at then
    callback({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false })
    return function() end
  end
  -- An `@` glued to a word is an email address, not a reference.
  local before = at > 1 and line:sub(at - 1, at - 1) or " "
  if before:match("[%w_]") then
    callback({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false })
    return function() end
  end

  local notes = require("notes-ui")
  local icons = require("notes-ui.icons")
  local root = notes.context_root(ctx.bufnr)
  local start = at - 1 -- 0-based column of the `@`

  local items = {}
  for _, path in ipairs(notes.context_candidates(root)) do
    local dir = path:sub(-1) == "/"
    table.insert(items, {
      label = "@" .. path,
      kind = dir and vim.lsp.protocol.CompletionItemKind.Folder or vim.lsp.protocol.CompletionItemKind.File,
      kind_icon = dir and icons.notebook or icons.context,
      detail = root,
      -- Replace from the `@` so what you already typed is not duplicated.
      textEdit = {
        newText = "@" .. path,
        range = {
          start = { line = ctx.cursor[1] - 1, character = start },
          ["end"] = { line = ctx.cursor[1] - 1, character = ctx.cursor[2] },
        },
      },
    })
  end

  callback({ items = items, is_incomplete_forward = false, is_incomplete_backward = false })
  return function() end
end

return M
