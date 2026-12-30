local sources = require("relay.shell.sources")

local SNAP = { buf = 1, path = "x://1", buftype = "nofile", filetype = "", modified = false, on_disk = false, text = "x", partial = false, force_text = false }

---Runs fn with the sources named here removed again afterwards.
local function with(fn)
  local ok, e = pcall(fn)
  for _, name in ipairs(sources.names()) do
    sources.set(name, nil)
  end
  assert(ok, e)
end

local function says(...)
  local answer = vim.F.pack_len(...)
  return function()
    return vim.F.unpack_len(answer)
  end
end

local function text(origin)
  return { kind = "text", origin = origin, lang = "", text = "x" }
end

describe("sources", function()
  it("knows no buffer when none is set", function()
    eq(nil, sources.item_of(SNAP))
  end)

  it("takes the first answer, in the order the plugins came", function()
    with(function()
      sources.set("a", says(nil))
      sources.set("b", says(text("b")))
      sources.set("c", says(text("c")))
      eq({ ok = true, value = text("b") }, sources.item_of(SNAP))
    end)
  end)

  it("replaces a source set again under its name, in its place, and removes it with nil", function()
    with(function()
      sources.set("a", says(text("old")))
      sources.set("b", says(text("b")))
      sources.set("a", says(text("new")))
      eq({ "a", "b" }, sources.names())
      eq("new", sources.item_of(SNAP).value.origin)
      sources.set("a", nil)
      eq("b", sources.item_of(SNAP).value.origin)
    end)
  end)

  it("fails, asking no other source, when one cannot answer, raises or gives no item", function()
    with(function()
      sources.set("z", says(text("z")))
      sources.set("z", nil)
      local broken = {
        ["no diff"] = says(nil, "no diff"),
        ["boom at two lines"] = function()
          error("boom\n  at two lines", 0)
        end,
        ['not an item relay can send: kind is "ref" or "text"'] = says({}),
      }
      for message, source in pairs(broken) do
        sources.set("a", source)
        sources.set("b", says(text("b")))
        eq({ ok = false, error = { kind = "source_failed", source = "a", message = message } }, sources.item_of(SNAP))
      end
    end)
  end)

  it("refuses a source without a name or that is no function", function()
    with(function()
      truthy(not pcall(sources.set, "", says(nil)))
      truthy(not pcall(sources.set, nil, says(nil)))
      truthy(not pcall(sources.set, "a", {}))
    end)
  end)
end)
