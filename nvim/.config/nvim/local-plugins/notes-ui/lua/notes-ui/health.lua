-- :checkhealth notes-ui
--
-- Three things can be wrong and give no visible error at runtime: the vault
-- does not exist, the font has no glyphs, or the agent half (MCP server and
-- grants file) is not wired up. All three are checked here.

local M = {}

local function vault_report(dir)
  local stat = vim.uv.fs_stat(dir)
  if not stat then
    vim.health.warn(("The vault %s does not exist yet"):format(dir), {
      "It is created on the first note; `:Notes` then `n` is enough.",
      "To use a different directory: require('notes-ui').setup { dir = '~/elsewhere' }",
    })
    return false
  end
  if stat.type ~= "directory" then
    vim.health.error(("%s exists and is not a directory"):format(dir))
    return false
  end
  if not vim.uv.fs_access(dir, "W") then
    vim.health.error(("The vault %s is not writable"):format(dir))
    return false
  end
  return true
end

function M.check()
  local data = require("notes-ui.data")
  local dir = data.config.dir

  vim.health.start("notes-ui")

  if vim.fn.has("nvim-0.10") == 0 then
    vim.health.error("Neovim 0.10 or newer is required (vim.uv, vim.health, extmark overlays)")
  else
    vim.health.ok("Neovim " .. tostring(vim.version()))
  end

  vim.health.start("Vault")
  if vault_report(dir) then
    local ok, notes = pcall(data.load)
    if not ok then
      vim.health.error("The vault could not be read: " .. tostring(notes))
    else
      vim.health.ok(("%s — %d notes, %d notebooks, %d tags"):format(
        dir, #data.notes, #data.notebooks, vim.tbl_count(data.tag_counts())
      ))
      local without_id = 0
      for _, note in ipairs(data.notes) do
        if not note.id then
          without_id = without_id + 1
        end
      end
      if without_id > 0 then
        vim.health.info(("%d notes have no id yet — one is written the first time you hand the note over with `y`"):format(without_id))
      end
    end
  end

  vim.health.start("Agents")
  local grants = data.grants()
  local pending, held = 0, {}
  for _, grant in pairs(grants) do
    if grant.client == nil or grant.client == vim.NIL then
      pending = pending + 1
    else
      held[grant.client] = (held[grant.client] or 0) + 1
    end
  end
  if vim.tbl_isempty(grants) then
    vim.health.ok("No note is handed over to any agent")
  else
    for client, n in pairs(held) do
      vim.health.ok(("%s holds %d notes"):format(client, n))
    end
    if pending > 0 then
      vim.health.info(("%d references copied and not yet used — the first agent you paste one to gets that note"):format(pending))
    end
  end

  local server = vim.fn.expand("~/.local/bin/notes-mcp.py")
  if vim.uv.fs_stat(server) then
    vim.health.ok("MCP server installed: " .. server)
    if vim.fn.executable("uv") == 1 then
      vim.health.ok("uv found (the server runs as a PEP 723 script)")
    else
      vim.health.warn("uv not found: the MCP server cannot start", {
        "brew install uv",
      })
    end
  else
    vim.health.warn("The MCP server is not installed (stow the `notes` package of the dotfiles)", {
      "Without it the agents cannot read a note even if you hand them the reference.",
    })
  end

  local log = dir .. "/.agent-activity.jsonl"
  if vim.uv.fs_stat(log) then
    vim.health.ok("Activity log: " .. log)
  else
    vim.health.info("No activity log yet: no agent has touched the vault")
  end

  vim.health.start("Appearance")
  if vim.g.have_nerd_font or vim.env.TERM_PROGRAM == "ghostty" then
    vim.health.ok("Nerd Font assumed present")
  else
    vim.health.info("Set `vim.g.have_nerd_font = true` if your font has glyphs; the icons degrade to boxes otherwise")
  end
  if vim.o.termguicolors then
    vim.health.ok("termguicolors is on")
  else
    vim.health.warn("termguicolors is off: the tag colours and the fade-in will not show", {
      "vim.o.termguicolors = true",
    })
  end
end

return M
