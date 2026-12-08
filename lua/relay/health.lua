-- :checkhealth relay

local M = {}

---Whether Claude Code's settings run the reply hook on Stop (docs/replies.md).
---@return boolean? nil when the settings cannot be read
local function claude_hook_installed()
  local path = vim.fs.joinpath(vim.env.CLAUDE_CONFIG_DIR or vim.fs.joinpath(vim.uv.os_homedir(), ".claude"), "settings.json")
  local ok, settings = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
  end)
  if not ok or type(settings) ~= "table" then
    return nil
  end
  for _, group in ipairs(type(settings.hooks) == "table" and settings.hooks.Stop or {}) do
    for _, hook in ipairs(type(group) == "table" and group.hooks or {}) do
      if type(hook) == "table" and type(hook.command) == "string" and hook.command:find("nvim-relay-reply", 1, true) then
        return true
      end
    end
  end
  return false
end

local function replies(health)
  health.start("relay.nvim: replies")
  local relay = require("relay")
  local state = relay.replies_state()
  if state == nil then
    health.info("replies are off (replies.enabled = false)")
    return
  end
  if state.error then
    health.error("not listening for replies: " .. state.error)
    return
  end
  health.ok("listening as " .. state.listener)
  if state.watching then
    health.ok("watching for reply files")
  else
    health.warn("not watching the replies directory: replies arrive when Neovim regains focus")
  end
  local heard = #relay.replies()
  health.info(("%d repl%s heard this session"):format(heard, heard == 1 and "y" or "ies"))
  if #state.skipped > 0 then
    local shown = vim.list_slice(state.skipped, 1, 5)
    health.warn(("%d reply file(s) did not match docs/replies.md and were skipped: %s"):format(#state.skipped, table.concat(shown, "; ")))
  end
  local hook = claude_hook_installed()
  if hook then
    health.ok("Claude Code runs the reply hook on Stop")
  elseif hook == false then
    health.info("Claude Code has no nvim-relay-reply Stop hook: replies come from Pi only (see docs/replies.md)")
  else
    health.info("no readable Claude Code settings.json: cannot tell whether Claude replies are wired")
  end
end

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

  if require("relay").picker_backend() == "telescope" then
    health.ok("pickers: Telescope")
  else
    health.ok('pickers: vim.ui.select (install telescope.nvim, or set ui.picker = "telescope", for previews)')
  end

  replies(health)
end

return M
