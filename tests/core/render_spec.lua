local payload = require("relay.core.payload")
local render = require("relay.core.render")

local function ref(path, a, b)
  return { kind = "ref", path = path, range = a and { first = a, last = b or a } or nil }
end

local function text(origin, body, lang, a, b)
  return { kind = "text", origin = origin, lang = lang or "lua", text = body, range = a and { first = a, last = b } or nil }
end

local function render_items(items, opts)
  return render.render(payload.new(items, opts or { delivery = "submit" }).value)
end

describe("payload.new", function()
  it("refuses no items, in words that fit any caller", function()
    eq({ ok = false, error = { kind = "nothing_to_send" } }, payload.new({}, { delivery = "submit" }))
  end)
  it("drops a blank question", function()
    eq(nil, payload.new({ ref("a") }, { delivery = "submit", question = "  " }).value.question)
  end)
  it("defaults urgency to followUp", function()
    eq("followUp", payload.new({ ref("a") }, { delivery = "submit" }).value.urgency)
  end)
  it("refuses a delivery or urgency outside the set", function()
    truthy(not pcall(payload.new, { ref("a") }, { delivery = "send" }))
    truthy(not pcall(payload.new, { ref("a") }, { delivery = "submit", urgency = "now" }))
  end)
  it("copies the item list", function()
    local items = { ref("a") }
    local p = payload.new(items, { delivery = "submit" }).value
    items[2] = ref("b")
    eq(1, #p.items)
  end)
end)

describe("render", function()
  it("renders one ref as its location", function()
    eq("src/foo.ts:10-24", render_items({ ref("src/foo.ts", 10, 24) }))
  end)

  it("names every file for the agent's directory", function()
    local p = payload.new({ ref("/r/web/a.ts", 1, 3), ref("/s/b.ts"), text({ path = "/r/web/c.ts", unsaved = true }, "x", "", 1, 2) }, { delivery = "submit" }).value
    eq("1. web/a.ts:1-3\n2. /s/b.ts\n\n3. web/c.ts (unsaved):1-2\n```\nx\n```", render.render(p, "/r"))
    eq("1. /r/web/a.ts:1-3\n2. /s/b.ts\n\n3. /r/web/c.ts (unsaved):1-2\n```\nx\n```", render.render(p, nil))
  end)

  it("puts an item's note under its location, before a text's block", function()
    local noted = { kind = "ref", path = "src/a.ts", range = { first = 1, last = 2 }, note = "PR #7 · head abc" }
    local block = { kind = "text", origin = "#7:src/b.ts:3", lang = "diff", text = "+x", note = "PR #7" }
    eq("src/a.ts:1-2\nPR #7 · head abc", render_items({ noted }))
    eq("#7:src/b.ts:3\nPR #7\n```diff\n+x\n```", render_items({ block }))
    eq("1. a\n2. b\n\n3. src/a.ts:1-2\nPR #7 · head abc\n\n4. c", render_items({ ref("a"), ref("b"), noted, ref("c") }))
  end)

  it("renders a single line as one number", function()
    eq("src/foo.ts:7", render_items({ ref("src/foo.ts", 7) }))
  end)

  it("renders a whole file without lines", function()
    eq("src/foo.ts", render_items({ ref("src/foo.ts") }))
  end)

  it("puts the question first", function()
    eq("Explain this\n\nsrc/foo.ts:1-2", render_items({ ref("src/foo.ts", 1, 2) }, { delivery = "submit", question = "Explain this" }))
  end)

  it("ends a draft on a fresh line", function()
    eq("src/foo.ts:1-2\n", render_items({ ref("src/foo.ts", 1, 2) }, { delivery = "draft" }))
  end)

  it("fences text under its origin", function()
    eq("[No Name]:1-2\n```lua\nlocal x = 1\nlocal y = 2\n```", render_items({ text("[No Name]", "local x = 1\nlocal y = 2\n", "lua", 1, 2) }))
  end)

  it("numbers several items and gives text blocks air", function()
    local out = render_items({ ref("a.ts", 1, 3), ref("b.ts", 4, 4), text("[No Name]", "x", "") }, { delivery = "submit", question = "Q" })
    eq("Q\n\n1. a.ts:1-3\n2. b.ts:4\n\n3. [No Name]\n```\nx\n```", out)
  end)
end)

describe("render.fence", function()
  it("is three backticks for plain text", function()
    eq("```", render.fence("plain"))
  end)
  it("outgrows a fence inside the text", function()
    eq("````", render.fence("```lua\nx\n```"))
  end)

  it("never lets content close the block early (property)", function()
    property(300, function(rand)
      local parts = {}
      for _ = 1, rand(0, 12) do
        local pick = rand(1, 4)
        parts[#parts + 1] = pick == 1 and string.rep("`", rand(1, 9)) or pick == 2 and "\n" or pick == 3 and "code" or " "
      end
      return table.concat(parts)
    end, function(body)
      local out = render_items({ text("o", body, "") })
      local fence = render.fence(body:gsub("\n+$", ""))
      -- The opening line is the fence, and the fence string first reappears as the final line.
      local first_close = out:find("\n" .. fence, #"o\n" + #fence + 1, true)
      eq(#out - #fence, first_close, "first closing fence is the last line")
    end)
  end)
end)
