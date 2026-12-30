-- :checkhealth relay

local M = {}

---Whether Claude Code's user settings run the reply hook (docs/replies.md): through relay's plugin, or
---as a Stop hook of their own.
---@return boolean? nil when the settings cannot be read
function M.claude_hook_installed()
  local path = vim.fs.joinpath(vim.env.CLAUDE_CONFIG_DIR or vim.fs.joinpath(vim.uv.os_homedir(), ".claude"), "settings.json")
  local ok, settings = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
  end)
  -- Settings are a JSON object; anything else (a list, a scalar) is not settings we can read.
  if not ok or type(settings) ~= "table" or (vim.islist(settings) and next(settings) ~= nil) then
    return nil
  end
  for id, enabled in pairs(type(settings.enabledPlugins) == "table" and settings.enabledPlugins or {}) do
    if enabled == true and tostring(id):find("^nvim%-relay@") then
      return true
    end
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
    health.warn(("not watching the replies directory (%s): replies arrive when Neovim regains focus"):format(state.watch_error or "unknown"))
  end
  local heard = #relay.replies()
  health.info(("%d repl%s heard this session"):format(heard, heard == 1 and "y" or "ies"))
  if #state.skipped > 0 then
    local shown = vim.list_slice(state.skipped, 1, 5)
    health.warn(("%d reply file(s) did not match docs/replies.md and were skipped: %s"):format(#state.skipped, table.concat(shown, "; ")))
  end
  local stray = relay.stray_replies()
  if #stray > 0 then
    health.warn(
      ("%d Claude repl%s from this Neovim's terminals matched no tab: pin that terminal with :RelayTarget"):format(
        #stray,
        #stray == 1 and "y" or "ies"
      )
    )
  end
  local hook = M.claude_hook_installed()
  if hook then
    health.ok("Claude Code runs the reply hook")
  elseif hook == false then
    health.info("Claude Code's answers do not reach Neovim: install its nvim-relay plugin (:help relay-agents)")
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
  local command = require("relay").config().tmux
  local tmux = probe.tmux_panes(command)
  if tmux.kind == "panes" then
    health.ok("tmux answers: Claude sessions in tmux panes are reachable")
  elseif tmux.kind == "failed" then
    health.error("tmux is installed but could not list panes: " .. tmux.reason)
  elseif vim.fn.executable(command[1]) == 1 then
    health.info("tmux found, no tmux server running right now")
  else
    health.warn("tmux not found: only Pi sessions and Claude in a Neovim :terminal are reachable")
  end

  local dir = probe.registry_dir()
  local regs = vim.fn.glob(dir .. "/pi-*.json", false, true)
  if vim.uv.fs_stat(dir) then
    health.ok(("Pi registry %s (%d registration file(s))"):format(dir, #regs))
  else
    health.info(("Pi registry %s does not exist yet; it appears when a Pi session with relay's extension starts (:help relay-agents)"):format(dir))
  end

  local backend, chosen = require("relay").picker_backend()
  local when = chosen and "" or ", from the first picker on"
  if backend == "telescope" then
    health.ok(("pickers: Telescope%s"):format(when))
  else
    health.ok(('pickers: vim.ui.select%s (install telescope.nvim, or set ui.picker = "telescope", for previews)'):format(when))
  end

  local names = require("relay.shell.sources").names()
  if #names > 0 then
    health.info("plugins that say what their own buffers send: " .. table.concat(names, ", "))
  end

  replies(health)
end

return M
