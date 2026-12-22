return {
	"thePrimeagen/harpoon",
	enabled = true,
	branch = "harpoon2",
	dependencies = {
		"nvim-lua/plenary.nvim",
		"nvim-telescope/telescope.nvim",
	},
	config = function()
		local harpoon = require("harpoon")
		local conf = require("telescope.config").values

		harpoon:setup({
			global_settings = {
				save_on_toggle = true,
				save_on_change = true,
			},
		})

		-- NOTE: Experimenting
		-- Telescope into Harpoon function
		-- comment this function if you don't like it
		-- local function toggle_telescope(harpoon_files)
		-- 	local file_paths = {}
		-- 	for _, item in ipairs(harpoon_files.items) do
		-- 		table.insert(file_paths, item.value)
		-- 	end
		-- 	require("telescope.pickers")
		-- 		.new({}, {
		-- 			prompt_title = "Harpoon",
		-- 			finder = require("telescope.finders").new_table({
		-- 				results = file_paths,
		-- 			}),
		-- 			previewer = conf.file_previewer({}),
		-- 			sorter = conf.generic_sorter({}),
		-- 		})
		-- 		:find()
		-- end

		-- --Harpoon Nav Interface
		-- vim.keymap.set("n", "<leader>ha", function()	harpoon:list():add()
		-- end, { desc = "Harpoon add file" })
		-- vim.keymap.set("n", "<leader>hr", function()	harpoon:list():remove()
		-- end, { desc = "Harpoon remove file" })
		-- vim.keymap.set("n", "<leader>hh", function()
		-- 	harpoon.ui:toggle_quick_menu(harpoon:list())
		-- end)
		-- --Harpoon marked files
		-- vim.keymap.set("n", "<leader>1", function()
		-- 	harpoon:list():select(1)
		-- end)
		-- vim.keymap.set("n", "<leader>2", function()
		-- 	harpoon:list():select(2)
		-- end)
		-- vim.keymap.set("n", "<leader>3", function()
		-- 	harpoon:list():select(3)
		-- end)
		-- vim.keymap.set("n", "<leader>4", function()
		-- 	harpoon:list():select(4)
		-- end)
		-- vim.keymap.set("n", "<leader>5", function()
		-- 	harpoon:list():select(5)
		-- end)
		-- vim.keymap.set("n", "<leader>6", function()
		-- 	harpoon:list():select(6)
		-- end)
		-- vim.keymap.set("n", "<leader>7", function()
		-- 	harpoon:list():select(7)
		-- end)
		-- vim.keymap.set("n", "<leader>8", function()
		-- 	harpoon:list():select(8)
		-- end)
		-- vim.keymap.set("n", "<leader>9", function()
		-- 	harpoon:list():select(9)
		-- end)
		-- -- Toggle previous & next buffers stored within Harpoon list
		-- vim.keymap.set("n", "<leader>j", function()
		-- 	harpoon:list():prev()
		-- end)
		-- vim.keymap.set("n", "<leader>k", function()
		-- 	harpoon:list():next()
		-- end)


		-- Telescope inside Harpoon Window
		-- vim.keymap.set("n", "<C-f>", function()
		-- 	toggle_telescope(harpoon:list())
		-- end)
	end,
}
