-- Conformance: this adapter against the real Pi extension server, not a fake of it.
-- Opt in with RELAY_PI_EXTENSION=<dir holding the extension's server.ts> and bun on PATH:
--   RELAY_PI_EXTENSION=~/.dotfiles/pi/extensions/nvim-relay nvim -l tests/run.lua
local dir = vim.env.RELAY_PI_EXTENSION
if not dir or dir == "" then
  io.stdout:write("skip pi conformance: set RELAY_PI_EXTENSION to run it\n")
  return
end
assert(vim.fn.executable("bun") == 1, "pi conformance needs bun")
dir = vim.fn.fnamemodify(vim.fn.expand(dir), ":p"):gsub("/$", "")
assert(vim.uv.fs_stat(dir .. "/server.ts"), "no server.ts in " .. dir)

local pi_socket = require("relay.shell.pi_socket")
local protocol = require("relay.core.protocol")

local script = vim.fn.tempname() .. ".ts"
vim.fn.writefile({
  ('import { startRelayServer } from "%s/server.ts";'):format(dir),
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
