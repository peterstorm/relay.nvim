local payload = require("relay.core.payload")
local protocol = require("relay.core.protocol")

local p = payload.new({ { kind = "ref", path = "a.ts" } }, { delivery = "submit", urgency = "steer" }).value

-- The wire contract shared with the Pi extension (a byte-identical copy lives in
-- ~/.dotfiles/pi/extensions/nvim-relay/fixtures/), checked from this side.
local wire = fixture("protocol-v1.json")

describe("protocol.request", function()
  it("carries delivery, urgency and text", function()
    eq({ ok = true, value = { v = 1, id = "x1", delivery = "submit", urgency = "steer", text = "a.ts" } }, protocol.request("x1", p, "a.ts"))
  end)

  for _, case in ipairs(wire.requests) do
    it("builds the fixture request: " .. case.name, function()
      local want = case.request
      local built = protocol.request(want.id, { delivery = want.delivery, urgency = want.urgency }, want.text)
      eq(want, built.value)
      eq(want, vim.json.decode(protocol.encode(built.value)), "survives the wire")
    end)
  end

  it("measures the encoded line, not the text", function()
    -- Fits as text, but escaping every quote doubles it on the wire.
    local text = string.rep('"', protocol.MAX_BYTES / 2 + 1)
    truthy(#text < protocol.MAX_BYTES)
    eq("rejected", protocol.request("x1", p, text).error.kind)
  end)

  it("takes a request whose encoded line is exactly the limit", function()
    local envelope = #protocol.encode({ v = 1, id = "x1", delivery = "submit", urgency = "steer", text = "" })
    local fits = string.rep("a", protocol.MAX_BYTES - envelope)
    eq(protocol.MAX_BYTES, #protocol.encode(protocol.request("x1", p, fits).value))
    eq("rejected", protocol.request("x1", p, fits .. "a").error.kind)
  end)
end)

describe("protocol.parse_response", function()
  for _, case in ipairs(wire.responses) do
    it("reads the fixture response: " .. case.name, function()
      eq(case.relay, protocol.parse_response(case.line, "r1"))
    end)
  end

  it("refuses ok for another id", function()
    eq("transport_failed", protocol.parse_response('{"v":1,"id":"x2","ok":true}', "x1").error.kind)
  end)

  it("reports garbage as unreadable", function()
    eq("transport_failed", protocol.parse_response("not json", "x1").error.kind)
    eq("transport_failed", protocol.parse_response('{"v":2,"ok":true}', "x1").error.kind)
    eq("transport_failed", protocol.parse_response("[1,2]", "x1").error.kind)
  end)
end)
