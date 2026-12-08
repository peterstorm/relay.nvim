-- Integration: a real Unix socket served in-process, standing in for the Pi extension.
local pi_socket = require("relay.shell.pi_socket")
local protocol = require("relay.core.protocol")

---Serve one socket. `respond(request, client)` answers: return a line to write it, or
---nil to handle the client itself (stay silent, close, write in pieces).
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
        return client:is_closing() or client:close()
      end
      buffered = buffered .. chunk
      local line = buffered:match("^([^\n]*)\n")
      if line then
        local request = vim.json.decode(line)
        seen[#seen + 1] = request
        local reply = respond(request, client)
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

local function ok_for(request)
  return ('{"v":1,"id":%s,"ok":true}'):format(vim.json.encode(request.id))
end

local P = { delivery = "submit", urgency = "followUp" }

local function deliver(socket, text, timeout)
  local got
  local target = { transport = "pi-socket", agent = "pi", socket = socket, pid = 1, cwd = "/", label = "pi test" }
  pi_socket.deliver(target, P, text or "src/a.ts:1-2", { timeout_ms = timeout or 2000 }, function(r)
    got = r
  end)
  return await(function()
    return got
  end, 3000, "the delivery")
end

describe("pi socket adapter", function()
  it("sends one request line and accepts the answer", function()
    local path, seen, close = serve(ok_for)
    eq({ ok = true }, deliver(path))
    eq(1, #seen)
    eq({ v = 1, delivery = "submit", urgency = "followUp", text = "src/a.ts:1-2" }, { v = seen[1].v, delivery = seen[1].delivery, urgency = seen[1].urgency, text = seen[1].text })
    close()
  end)

  it("gives every request its own id", function()
    local path, seen, close = serve(ok_for)
    deliver(path)
    deliver(path)
    truthy(seen[1].id ~= seen[2].id)
    close()
  end)

  it("surfaces a refusal", function()
    local path, _, close = serve(function(request)
      return ('{"v":1,"id":%s,"ok":false,"error":{"kind":"delivery-failed","message":"no editor"}}'):format(vim.json.encode(request.id))
    end)
    eq({ ok = false, error = { kind = "rejected", message = "delivery-failed: no editor" } }, deliver(path))
    close()
  end)

  it("reads an answer that arrives in pieces", function()
    local path, _, close = serve(function(request, client)
      local line = ok_for(request) .. "\n"
      local cut = math.floor(#line / 2)
      client:write(line:sub(1, cut))
      vim.defer_fn(function()
        client:write(line:sub(cut + 1))
      end, 50)
    end)
    eq({ ok = true }, deliver(path))
    close()
  end)

  it("reports a session that hangs up without answering", function()
    local path, _, close = serve(function(_, client)
      client:close()
    end)
    local r = deliver(path)
    eq("transport_failed", r.error.kind)
    truthy(r.error.message:find("without answering", 1, true))
    close()
  end)

  it("refuses an answer for another request", function()
    local path, _, close = serve(function()
      return '{"v":1,"id":"someone-else","ok":true}'
    end)
    eq({ ok = false, error = { kind = "transport_failed", message = "response answers another request" } }, deliver(path))
    close()
  end)

  it("refuses an unreadable answer", function()
    local path, _, close = serve(function()
      return "<html>"
    end)
    eq("transport_failed", deliver(path).error.kind)
    close()
  end)

  it("calls a sent but unanswered request unconfirmed, not failed", function()
    local path, _, close = serve(function()
      return nil
    end)
    eq({ ok = false, error = { kind = "unconfirmed", label = "pi test", timeout_ms = 150 } }, deliver(path, nil, 150))
    close()
  end)

  it("reports a vanished socket as a gone target", function()
    eq({ ok = false, error = { kind = "target_gone", label = "pi test" } }, deliver(vim.fn.tempname() .. ".sock"))
  end)

  it("reports a socket it may not use as a failure, not a departure", function()
    if vim.uv.getuid() == 0 then
      return -- root ignores the permission
    end
    local path, _, close = serve(ok_for)
    vim.uv.fs_chmod(path, 0)
    local r = deliver(path)
    eq("transport_failed", r.error.kind)
    truthy(r.error.message:find("EACCES", 1, true), r.error.message)
    close()
  end)

  it("refuses an oversized message before connecting", function()
    local r = deliver(vim.fn.tempname() .. ".sock", string.rep("a", protocol.MAX_BYTES))
    eq("rejected", r.error.kind)
  end)
end)
