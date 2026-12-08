-- Delivers to a Pi session through the socket its nvim-relay extension serves:
-- one request line, one response line, then close.

local id = require("relay.shell.id")
local protocol = require("relay.core.protocol")
local result = require("relay.core.result")

local M = {}

---Connect errors that mean nobody serves the socket any more: the session ended between
---discovery and delivery. Any other connect error (EACCES, …) is a failure, not a departure.
---@param err string libuv error, e.g. "ENOENT: no such file or directory"
---@return boolean
local function session_gone(err)
  return err:match("^ENOENT") ~= nil or err:match("^ECONNREFUSED") ~= nil
end

---@param target relay.Target pi-socket target
---@param p relay.Payload
---@param text string the rendered payload
---@param config { timeout_ms: integer }
---@param cb fun(r: relay.Result) called on the main loop
function M.deliver(target, p, text, config, cb)
  local built = protocol.request(id.next(), p, text)
  if not built.ok then
    return cb(built)
  end
  local request = built.value

  local pipe = assert(vim.uv.new_pipe(false))
  local timer = assert(vim.uv.new_timer())
  local finished, written = false, false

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
    if written then
      -- The request went out; Pi may have delivered it and only the answer is missing.
      return finish(result.err({ kind = "unconfirmed", label = target.label, timeout_ms = config.timeout_ms }))
    end
    finish(result.err({ kind = "transport_failed", message = ("could not reach %s within %d ms"):format(target.label, config.timeout_ms) }))
  end)

  pipe:connect(target.socket, function(connect_err)
    if connect_err then
      if session_gone(connect_err) then
        return finish(result.err({ kind = "target_gone", label = target.label }))
      end
      return finish(result.err({ kind = "transport_failed", message = ("connect %s: %s"):format(target.socket, connect_err) }))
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
    pipe:write(protocol.encode(request) .. "\n", function(write_err)
      if write_err then
        return finish(result.err({ kind = "transport_failed", message = write_err }))
      end
      written = true
    end)
  end)
end

return M
