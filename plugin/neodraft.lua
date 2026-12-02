if vim.g.loaded_neodraft then
  return
end
vim.g.loaded_neodraft = true

vim.api.nvim_create_user_command("NeoDraft", function(cmd)
  require("neodraft").command(cmd)
end, {
  nargs = "*",
  range = true,
  desc = "Edit text with an AI: :NeoDraft [instruction] | accept | reject | cancel | reset | yank | claude [last|all]",
  complete = function(lead, line)
    return require("neodraft").complete(lead, line)
  end,
})

local group = vim.api.nvim_create_augroup("neodraft_highlights", { clear = true })
vim.api.nvim_create_autocmd("ColorScheme", {
  group = group,
  callback = function()
    require("neodraft.review").set_highlights()
  end,
})
require("neodraft.review").set_highlights()
