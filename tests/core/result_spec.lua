local result = require("relay.core.result")

-- One of every error kind, with its fields filled.
local EVERY = {
  { kind = "no_target", cwd = "/p" },
  { kind = "no_target", cwd = "/p", hint = "tmux: permission denied" },
  { kind = "empty_selection" },
  { kind = "empty_basket" },
  { kind = "nothing_to_send" },
  { kind = "bad_item", message = "note is one line of text" },
  { kind = "source_failed", source = "reviews", message = "the diff could not be read" },
  { kind = "out_of_range", index = 4, size = 2 },
  { kind = "target_gone", label = "claude · 0:1.0" },
  { kind = "transport_failed", message = "boom" },
  { kind = "unconfirmed", label = "pi", timeout_ms = 3000 },
  { kind = "rejected", message = "too-large" },
  { kind = "cancelled" },
}

describe("result.describe", function()
  for _, e in ipairs(EVERY) do
    it("has a line for " .. e.kind .. (e.hint and " with a hint" or ""), function()
      local line = result.describe(e)
      truthy(type(line) == "string" and line ~= "")
      truthy(not line:find("\n"), "one line")
    end)
  end

  it("names the reason discovery may have missed sessions", function()
    truthy(result.describe(EVERY[2]):find("tmux: permission denied", 1, true))
  end)

  it("tells the person an unconfirmed message may have arrived", function()
    truthy(result.describe({ kind = "unconfirmed", label = "pi", timeout_ms = 3000 }):find("may still have arrived", 1, true))
  end)

  it("refuses a kind outside the set", function()
    truthy(not pcall(result.describe, { kind = "nope" }))
  end)
end)

describe("result.is_quiet", function()
  it("is quiet only for the person's own cancel", function()
    for _, e in ipairs(EVERY) do
      eq(e.kind == "cancelled", result.is_quiet(e), e.kind)
    end
  end)
end)
