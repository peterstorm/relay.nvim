local payload = require("relay.core.payload")
local protocol = require("relay.core.protocol")

local p = payload.new({ { kind = "ref", path = "a.ts" } }, { delivery = "submit", urgency = "steer" }).value

describe("protocol.request", function()
  it("carries delivery, urgency and text", function()
    eq({ ok = true, value = { v = 1, id = "x1", delivery = "submit", urgency = "steer", text = "a.ts" } }, protocol.request("x1", p, "a.ts"))
  end)
  it("refuses a message over the size limit", function()
    eq("rejected", protocol.request("x1", p, string.rep("a", protocol.MAX_BYTES + 1)).error.kind)
  end)
end)

describe("protocol.parse_response", function()
  it("accepts ok for this id", function()
    eq({ ok = true }, protocol.parse_response('{"v":1,"id":"x1","ok":true}', "x1"))
  end)
  it("refuses ok for another id", function()
    eq("transport_failed", protocol.parse_response('{"v":1,"id":"x2","ok":true}', "x1").error.kind)
  end)
  it("surfaces the session's refusal", function()
    eq(
      { ok = false, error = { kind = "rejected", message = "malformed: text must be a string" } },
      protocol.parse_response('{"v":1,"id":null,"ok":false,"error":{"kind":"malformed","message":"text must be a string"}}', "x1")
    )
  end)
  it("reports garbage as unreadable", function()
    eq("transport_failed", protocol.parse_response("not json", "x1").error.kind)
    eq("transport_failed", protocol.parse_response('{"v":2,"ok":true}', "x1").error.kind)
    eq("transport_failed", protocol.parse_response("[1,2]", "x1").error.kind)
  end)
end)
