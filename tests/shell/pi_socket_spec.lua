-- Integration: a real Unix socket served in-process, standing in for the Pi extension.
local pi_socket = require("relay.shell.pi_socket")

---Serve one socket; `respond(request_line)` returns the response line, or nil to stay silent.
local function serve(respond)
  local path = vim.fn.tempname() .. ".sock"
  local server = assert(vim.uv.new_pipe(false))
  assert(server:bind(path))
  local seen = {}
  server:listen(8, function()
    local client = assert(vim.uv.new_pipe(false))
    server:accept(client)
    local buffered = ""
    client:read_start(function(_, chunk)
      if not chunk then
        return client:close()
      end
      buffered = buffered .. chunk
      local line = buffered:match("^([^\n]*)\n")
      if line then
        seen[#seen + 1] = vim.json.decode(line)
        local reply = respond(line)
        if reply then
          client:write(reply .. "\n")
        end
      end
    end)
  end)
  return path, seen, function()
    server:close()
  end
end

local function deliver(socket, request, timeout)
  local got
  local target = { transport = "pi-socket", agent = "pi", socket = socket, pid = 1, cwd = "/", label = "pi test" }
  pi_socket.deliver(target, request, { timeout_ms = timeout or 2000 }, function(r)
    got = r
  end)
  vim.wait(3000, function()
    return got ~= nil
  end, 10)
  return got
end

local REQUEST = { v = 1, id = "r1", delivery = "submit", urgency = "followUp", text = "src/a.ts:1-2" }

describe("pi socket adapter", function()
  it("sends one request line and accepts the answer", function()
    local path, seen, close = serve(function()
      return '{"v":1,"id":"r1","ok":true}'
    end)
    eq({ ok = true }, deliver(path, REQUEST))
    eq({ REQUEST }, seen)
    close()
  end)

  it("surfaces a refusal", function()
    local path, _, close = serve(function()
      return '{"v":1,"id":"r1","ok":false,"error":{"kind":"delivery-failed","message":"no editor"}}'
    end)
    eq({ ok = false, error = { kind = "rejected", message = "delivery-failed: no editor" } }, deliver(path, REQUEST))
    close()
  end)

  it("times out on a silent session", function()
    local path, _, close = serve(function()
      return nil
    end)
    local r = deliver(path, REQUEST, 150)
    eq("transport_failed", r.error.kind)
    truthy(r.error.message:find("within 150 ms", 1, true))
    close()
  end)

  it("reports a vanished socket as a gone target", function()
    eq({ ok = false, error = { kind = "target_gone", label = "pi test" } }, deliver(vim.fn.tempname() .. ".sock", REQUEST))
  end)

  it("makes unique ids", function()
    truthy(pi_socket.next_id() ~= pi_socket.next_id())
  end)
end)
