return {
	"CRAG666/code_runner.nvim",
	config = function()
		-- Use login shell to properly load PATH
		vim.o.shell = "/bin/zsh"
		vim.o.shellcmdflag = "-lc"

		require("code_runner").setup({
			mode = "term",
			focus = true,
			startinsert = false,
			term = {
				position = "bot",
				size = 15,
			},
			filetype = {
				-- C/C++
				c = "g++ -g $file -o $fileNameWithoutExt && ./$fileNameWithoutExt",
				cpp = "g++ -g -std=c++17 $file -o $fileNameWithoutExt && ./$fileNameWithoutExt",

				-- JavaScript/TypeScript
				javascript = "node $file",
				typescript = "ts-node $file",

				-- Python
				python = "python3 $file",

				-- Go
				go = "go run $file",

				-- Lua
				lua = "lua $file",

				-- HTML/CSS (open in browser)
				html = "open $file", -- macOS, use "xdg-open $file" for Linux

				-- PHP
				php = "php $file",

				-- Dart
				dart = "dart run $file",

				-- Kotlin
				kotlin = "kotlinc $file -include-runtime -d $fileNameWithoutExt.jar && java -jar $fileNameWithoutExt.jar",

				-- Nix
				nix = "nix-instantiate --eval $file",

				-- Markdown (preview)
				markdown = "glow $file", -- requires glow to be installed

				-- Shell
				sh = "bash $file",
			},
		})
	end,
}
