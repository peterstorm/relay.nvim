-- Conformance: this adapter against the real Pi extension server (agent/src/server.ts), not a fake
-- of it. Skipped without bun, unless RELAY_REQUIRE_BUN=1.
if vim.fn.executable("bun") ~= 1 then
  assert(vim.env.RELAY_REQUIRE_BUN ~= "1", "bun is not on PATH")
  io.stdout:write("skip pi conformance: it needs bun\n")
  return
end
local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/agent"

local pi_socket = require("relay.shell.pi_socket")
local protocol = require("relay.core.protocol")

local script = vim.fn.tempname() .. ".ts"
vim.fn.writefile({
  ('import { startRelayServer } from "%s/src/server.ts";'):format(dir),
  "await startRelayServer(process.argv[2], (request) =>",
  '  request.text.startsWith("refuse")',
  '    ? { ok: false, error: { kind: "delivery-failed", message: "refused by the test port" } }',
  "    : { ok: true, value: null });",
  'console.log("ready");',
}, script)

local socket = vim.fn.tempname() .. ".sock"
local ready = false
local server = vim.system({ "bun", script, socket }, {
  stdout = function(_, data)
    if data and data:find("ready", 1, true) then
      ready = true
    end
  end,
})
await(function()
  return ready
end, 10000, "the Pi server to listen")

local function deliver(text, delivery)
  local got
  local target = { transport = "pi-socket", agent = "pi", socket = socket, pid = 1, cwd = "/", label = "pi" }
  pi_socket.deliver(target, { delivery = delivery or "submit", urgency = "followUp" }, text, { timeout_ms = 3000 }, function(r)
    got = r
  end)
  return await(function()
    return got
  end, 5000, "the delivery")
end

describe("pi socket adapter against the real extension server", function()
  it("is answered ok for a delivered request", function()
    eq({ ok = true }, deliver("src/a.ts:1-2"))
    eq({ ok = true }, deliver("Explain this\n\nsrc/a.ts:1-2\n", "draft"))
  end)

  it("reads the server's refusal", function()
    eq({ ok = false, error = { kind = "rejected", message = "delivery-failed: refused by the test port" } }, deliver("refuse this"))
  end)

  it("carries multibyte text", function()
    eq({ ok = true }, deliver("Ångström → 漢字 ✓"))
  end)

  it("agrees with the server on the size limit: the largest line relay sends is accepted", function()
    local envelope = #protocol.encode({ v = 1, id = require("relay.shell.id").next(), delivery = "submit", urgency = "followUp", text = "" })
    -- Leave room for an id a few digits longer than the probe's.
    eq({ ok = true }, deliver(string.rep("a", protocol.MAX_BYTES - envelope - 8)))
  end)

  server:kill(15)
  server:wait(2000)
end)
