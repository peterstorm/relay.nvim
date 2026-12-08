-- Ids unique to this Neovim process: Pi request ids and tmux paste-buffer names.

local M = {}

local counter = 0

---@return string
function M.next()
  counter = counter + 1
  return ("%d-%d-%d"):format(vim.uv.os_getpid(), vim.uv.hrtime(), counter)
end

return M
