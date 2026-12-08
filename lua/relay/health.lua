-- :checkhealth relay

local M = {}

function M.check()
  local health = vim.health
  health.start("relay.nvim")

  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("Neovim 0.10+ is required (vim.fn.getregion, vim.system, vim.iter)")
  end

  local probe = require("relay.shell.probe")
  local tmux = probe.tmux_panes({ "tmux" })
  if tmux.kind == "panes" then
    health.ok("tmux answers: Claude sessions in tmux panes are reachable")
  elseif tmux.kind == "failed" then
    health.error("tmux is installed but could not list panes: " .. tmux.reason)
  elseif vim.fn.executable("tmux") == 1 then
    health.info("tmux found, no tmux server running right now")
  else
    health.warn("tmux not found: only Pi sessions and Claude in a Neovim :terminal are reachable")
  end

  local dir = probe.registry_dir()
  local regs = vim.fn.glob(dir .. "/pi-*.json", false, true)
  if vim.uv.fs_stat(dir) then
    health.ok(("Pi registry %s (%d registration file(s))"):format(dir, #regs))
  else
    health.info(("Pi registry %s does not exist yet; it appears when a Pi session with the nvim-relay extension starts"):format(dir))
  end
end

return M
