-- Delivers to a Pi session through the socket its nvim-relay extension serves:
-- one request line, one response line, then close.

local protocol = require("relay.core.protocol")
local result = require("relay.core.result")

local M = {}

local counter = 0

---A request id unique to this Neovim process and moment.
---@return string
function M.next_id()
  counter = counter + 1
  return ("%d-%d-%d"):format(vim.uv.os_getpid(), vim.uv.hrtime(), counter)
end

---@param target relay.Target pi-socket target
---@param request relay.Request
---@param config { timeout_ms: integer }
---@param cb fun(r: relay.Result) called on the main loop
function M.deliver(target, request, config, cb)
  local pipe = assert(vim.uv.new_pipe(false))
  local timer = assert(vim.uv.new_timer())
  local finished = false

  local function finish(r)
    if finished then
      return
    end
    finished = true
    timer:stop()
    timer:close()
    if not pipe:is_closing() then
      pipe:close()
    end
    vim.schedule(function()
      cb(r)
    end)
  end

  timer:start(config.timeout_ms, 0, function()
    finish(result.err({ kind = "transport_failed", message = ("no answer from %s within %d ms"):format(target.label, config.timeout_ms) }))
  end)

  pipe:connect(target.socket, function(connect_err)
    if connect_err then
      -- ENOENT / ECONNREFUSED: the session ended between discovery and delivery.
      return finish(result.err({ kind = "target_gone", label = target.label }))
    end
    local buffered = ""
    pipe:read_start(function(read_err, chunk)
      if read_err then
        return finish(result.err({ kind = "transport_failed", message = read_err }))
      elseif chunk == nil then
        return finish(result.err({ kind = "transport_failed", message = "the session closed without answering" }))
      end
      buffered = buffered .. chunk
      local line = buffered:match("^([^\n]*)\n")
      if line then
        finish(protocol.parse_response(line, request.id))
      end
    end)
    pipe:write(vim.json.encode(request) .. "\n", function(write_err)
      if write_err then
        finish(result.err({ kind = "transport_failed", message = write_err }))
      end
    end)
  end)
end

return M
