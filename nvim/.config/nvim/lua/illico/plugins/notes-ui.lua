-- A three-pane notes app (sidebar · list · editor) inside Neovim, over plain
-- markdown files. The code lives in local-plugins/notes-ui.
--
-- Self-check:
--   nvim --headless -c 'luafile ~/.config/nvim/local-plugins/notes-ui/test.lua' -c 'qa!'
return {
  dir = vim.fn.stdpath("config") .. "/local-plugins/notes-ui",
  name = "notes-ui",
  cmd = "Notes",
  keys = { { "<leader>nn", "<cmd>Notes<cr>", desc = "Notes (mockup)" } },
  config = function()
    require("notes-ui").setup({
      -- animate = false,  -- if the fade-in gets in the way
    })
    -- The notes directory. Deliberately NOT ~/notes: the panel writes to
    -- whatever it is pointed at, so it gets a dedicated tree of its own.
    require("notes-ui.data").config.dir = vim.fn.expand("~/notes-ui")
  end,
}
