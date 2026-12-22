return {
  {
    'kristijanhusak/vim-dadbod-ui',
    dependencies = {
      { 'tpope/vim-dadbod', lazy = true },
      { 'kristijanhusak/vim-dadbod-completion', ft = { 'sql', 'mysql', 'plsql' }, lazy = true },
    },
    cmd = {
      'DBUI',
      'DBUIToggle',
      'DBUIAddConnection',
      'DBUIFindBuffer',
    },
    init = function()
      vim.g.db_ui_use_nerd_fonts = 1
    end,
  },
}


--add connection
--sqlite:/path/to/your/database.db
--or 
--vim.g.dbs = {
--   dbname = 'sqlite:/path/to/your/database.db'
-- }
-- vim.g.dbs = {
--     { name = 'dev', url = 'postgres://postgres:mypassword@localhost:5432/my-dev-db' },
--     { name = 'staging', url = 'postgres://postgres:mypassword@localhost:5432/my-staging-db' },
--     { name = 'wp', url = 'mysql://root@localhost/wp_awesome' },
--     {
--       name = 'production',
--       url = function()
--         return vim.fn.system('get-prod-url')
--       end
--     },
-- }
