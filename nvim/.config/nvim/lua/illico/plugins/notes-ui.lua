-- A three-pane notes app (sidebar · list · editor) inside Neovim, over plain
-- markdown files, plus the workbooks and maps used to read a cloned repo.
-- The code lives in local-plugins/notes-ui.
--
-- Self-check:
--   nvim --headless -c 'luafile ~/.config/nvim/local-plugins/notes-ui/test.lua' -c 'qa!'
--   :checkhealth notes-ui
return {
  dir = vim.fn.stdpath("config") .. "/local-plugins/notes-ui",
  name = "notes-ui",
  cmd = { "Notes", "NotesCapture", "NotesWorkbook", "NotesOpen" },
  keys = {
    { "<leader>nn", "<cmd>Notes<cr>", desc = "Notes" },
    -- Capture the code under the cursor (or the selection) into the map of
    -- the repo it belongs to, and land on the line where the note goes.
    { "<leader>nc", ":NotesCapture<cr>", mode = { "n", "x" }, silent = true, desc = "Capture into the repo map" },
    { "<leader>nw", "<cmd>NotesWorkbook<cr>", desc = "Make this repo a workbook" },
    -- Take the selected note out of the panel and into an ordinary buffer.
    { "<leader>no", "<cmd>NotesOpen<cr>", desc = "Open the selected note in a buffer" },
  },
  config = function()
    require("notes-ui").setup({
      -- The notes directory. Deliberately NOT ~/notes: the panel writes to
      -- whatever it is pointed at, so it gets a dedicated tree of its own.
      -- A repo's notes do not live here; they live inside the repo (`W`).
      dir = "~/notes-ui",
      -- animate = false,  -- if the fade-in gets in the way
    })
  end,
}
