-- blink.cmp: completado con defaults de fábrica (menú, docs, cmdline, snippets
-- vía friendly-snippets).
return {
	"saghen/blink.cmp",
	version = "1.*",
	event = "InsertEnter",
	dependencies = { "rafamadriz/friendly-snippets" },
	opts = {
		keymap = { preset = "super-tab" },
		sources = {
			default = { "lsp", "path", "snippets", "buffer" },
			per_filetype = {
				-- En notas solo interesan links (LSP), rutas y el `@ruta` que
				-- entrega archivos del repo al agente; snippets/buffer meten
				-- fechas y palabras sueltas en el menú de [[.
				markdown = { "lsp", "path", "notes_context" },
			},
			providers = {
				notes_context = { name = "@path", module = "notes-ui.blink" },
			},
		},
	},
}
