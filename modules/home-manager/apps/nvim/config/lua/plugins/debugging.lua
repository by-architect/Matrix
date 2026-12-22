return {
	"mfussenegger/nvim-dap",
	dependencies = {
		"nvim-neotest/nvim-nio",
		"rcarriga/nvim-dap-ui",
		"leoluz/nvim-dap-go",
	},
	config = function()
		local dap = require("dap")
		local dapui = require("dapui")

		-- Setup Go debugging
		require("dap-go").setup()

		-- Setup DAP UI
		require("dapui").setup()

		-- Configure C/C++ debugging with cpptools (provided via Nix, see nvim/default.nix)
		dap.adapters.cppdbg = {
			id = "cppdbg",
			type = "executable",
			command = "OpenDebugAD7",
		}

		dap.configurations.c = {
			{
				name = "Launch file",
				type = "cppdbg",
				request = "launch",
				program = function()
					return vim.fn.input("Path to executable: ", vim.fn.getcwd() .. "/", "file")
				end,
				cwd = "${workspaceFolder}",
				stopAtEntry = true,
				setupCommands = {
					{
						text = "-enable-pretty-printing",
						description = "enable pretty printing",
						ignoreFailures = false,
					},
				},
			},
			{
				name = "Attach to gdbserver :1234",
				type = "cppdbg",
				request = "launch",
				MIMode = "gdb",
				miDebuggerServerAddress = "localhost:1234",
				cwd = "${workspaceFolder}",
				program = function()
					return vim.fn.input("Path to executable: ", vim.fn.getcwd() .. "/", "file")
				end,
				setupCommands = {
					{
						text = "-enable-pretty-printing",
						description = "enable pretty printing",
						ignoreFailures = false,
					},
				},
			},
		}

		-- Use the same configuration for C++
		dap.configurations.cpp = dap.configurations.c

		-- DAP UI listeners
		dap.listeners.before.attach.dapui_config = function()
			dapui.open()
		end
		dap.listeners.before.launch.dapui_config = function()
			dapui.open()
		end
		dap.listeners.before.event_terminated.dapui_config = function()
			dapui.close()
		end
		dap.listeners.before.event_exited.dapui_config = function()
			dapui.close()
		end

		-- Keymaps
		-- vim.keymap.set("n", "<Leader>db", dap.toggle_breakpoint, { desc = "Toggle breakpoint" })
		-- vim.keymap.set("n", "<Leader>dc", dap.continue, { desc = "Continue/Start debugging" })
		-- vim.keymap.set("n", "<Leader>di", dap.step_into, { desc = "Step into" })
		-- vim.keymap.set("n", "<Leader>do", dap.step_over, { desc = "Step over" })
		-- vim.keymap.set("n", "<Leader>dO", dap.step_out, { desc = "Step out" })
		-- vim.keymap.set("n", "<Leader>dr", dap.repl.toggle, { desc = "Toggle REPL" })
		-- vim.keymap.set("n", "<Leader>dl", dap.run_last, { desc = "Run last" })
		-- vim.keymap.set("n", "<Leader>dt", dap.terminate, { desc = "Terminate" })
		-- vim.keymap.set("n", "<Leader>du", dapui.toggle, { desc = "Toggle DAP UI" })
	end,
}
