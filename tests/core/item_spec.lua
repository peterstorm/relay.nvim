local item = require("relay.core.item")

local function snap(over)
  local s = vim.tbl_extend("force", {
    path = "/home/u/proj/src/foo.ts",
    buftype = "",
    filetype = "typescript",
    modified = false,
    on_disk = true,
    range = item.range(10, 24),
    text = "const x = 1",
    partial = false,
    force_text = false,
  }, over or {})
  -- vim.NIL unsets a field (tbl_extend cannot carry nil).
  for k, v in pairs(s) do
    if v == vim.NIL then
      s[k] = nil
    end
  end
  return s
end

describe("item.range", function()
  it("orders a backwards selection", function()
    eq({ first = 3, last = 9 }, item.range(9, 3))
  end)
  it("refuses line zero", function()
    truthy(not pcall(item.range, 0, 2))
  end)
  it("refuses fractions", function()
    truthy(not pcall(item.range, 1.5, 2))
  end)
end)

describe("item.display_path", function()
  it("is relative under cwd", function()
    eq("src/foo.ts", item.display_path("/home/u/proj/src/foo.ts", "/home/u/proj"))
  end)
  it("stays absolute outside cwd", function()
    eq("/etc/hosts", item.display_path("/etc/hosts", "/home/u/proj"))
  end)
  it("does not treat a sibling with a shared prefix as inside", function()
    eq("/home/u/project2/a.ts", item.display_path("/home/u/project2/a.ts", "/home/u/proj"))
  end)
  it("is . for cwd itself", function()
    eq(".", item.display_path("/home/u/proj", "/home/u/proj"))
  end)
  it("works when cwd is root", function()
    eq("etc/hosts", item.display_path("/etc/hosts", "/"))
  end)
  it("stays absolute when the reader's directory is unknown", function()
    eq("/etc/hosts", item.display_path("/etc/hosts", nil))
  end)
end)

describe("item.location", function()
  local ref = { kind = "ref", path = "/r/web/src/a.ts", range = { first = 3, last = 5 } }

  it("names a file for the directory of whoever reads it", function()
    eq("src/a.ts:3-5", item.location(ref, "/r/web"))
    eq("web/src/a.ts:3-5", item.location(ref, "/r"))
    eq("/r/web/src/a.ts:3-5", item.location(ref, "/r-other-worktree"))
    eq("/r/web/src/a.ts:3-5", item.location(ref, nil))
  end)

  it("names a file's text the same way, saying when it is unsaved", function()
    local it_ = { kind = "text", origin = { path = "/r/web/a.ts", unsaved = true }, range = { first = 2, last = 2 }, lang = "", text = "x" }
    eq("web/a.ts (unsaved):2", item.location(it_, "/r"))
    it_.origin.unsaved = false
    eq("/r/web/a.ts:2", item.location(it_, "/s"))
  end)

  it("leaves an origin that is no file alone", function()
    eq("terminal", item.location({ kind = "text", origin = "terminal", lang = "", text = "x" }, "/r"))
  end)

  it("always leads back to the file it names (property)", function()
    local function dir(rand, depth)
      local parts = {}
      for i = 1, depth do
        parts[i] = ({ "a", "ab", "b", "a.b", "a-b" })[rand(5)]
      end
      return "/" .. table.concat(parts, "/")
    end
    property(500, function(rand)
      local cwd = dir(rand, rand(0, 3))
      local below = rand(2) == 1
      return { cwd = cwd, path = (below and cwd ~= "/" and cwd or "") .. dir(rand, rand(1, 3)) }
    end, function(c)
      local named = item.location({ kind = "ref", path = c.path }, c.cwd)
      local opened = named == "." and c.cwd or named:sub(1, 1) == "/" and named or (c.cwd == "/" and "" or c.cwd) .. "/" .. named
      eq(c.path, opened)
      eq({ kind = "ref", path = c.path }, item.parse({ kind = "ref", path = named }, c.cwd).value)
    end)
  end)
end)

describe("item.parse", function()
  it("reads a relative path from the directory given, keeping lines and note", function()
    eq(
      { kind = "ref", path = "/r/src/a.ts", range = { first = 1, last = 2 }, note = "PR #1" },
      item.parse({ kind = "ref", path = "src/a.ts", range = { first = 1, last = 2 }, note = "PR #1" }, "/r").value
    )
    eq("/r/b.ts", item.parse({ kind = "ref", path = "../b.ts" }, "/r/web").value.path)
    eq({ path = "/r/a.ts", unsaved = false }, item.parse({ kind = "text", origin = { path = "a.ts" }, lang = "", text = "x" }, "/r").value.origin)
  end)

  it("keeps an absolute ref and a text's origin line as they are", function()
    local abs, text = { kind = "ref", path = "/x/a.ts" }, { kind = "text", origin = "src/a.ts", lang = "", text = "x" }
    eq(abs, item.parse(abs, "/r").value)
    eq(text, item.parse(text, "/r").value)
  end)

  it("takes only an item's own fields, with the range in order", function()
    eq({ kind = "ref", path = "/a", range = { first = 2, last = 5 } }, item.parse({ kind = "ref", path = "/a", range = { first = 5, last = 2, x = 1 }, y = 1 }, "/r").value)
  end)

  for what, raw in pairs({
    ["a string"] = "src/a.ts",
    ["no kind"] = { path = "/a" },
    ["a ref without a path"] = { kind = "ref" },
    ["a ref with an empty path"] = { kind = "ref", path = "" },
    ["a range from line zero"] = { kind = "ref", path = "/a", range = { first = 0, last = 1 } },
    ["a range that is a number"] = { kind = "ref", path = "/a", range = 3 },
    ["a note of two lines"] = { kind = "ref", path = "/a", note = "one\ntwo" },
    ["a blank note"] = { kind = "ref", path = "/a", note = " " },
    ["a text without an origin"] = { kind = "text", lang = "", text = "x" },
    ["a text whose origin has no path"] = { kind = "text", origin = {}, lang = "", text = "x" },
    ["a text without a lang"] = { kind = "text", origin = "o", text = "x" },
    ["a lang that would end the fence line"] = { kind = "text", origin = "o", lang = "lua\nx", text = "x" },
    ["a blank text"] = { kind = "text", origin = "o", lang = "", text = "\n " },
  }) do
    it("refuses " .. what, function()
      local r = item.parse(raw, "/r")
      eq(false, r.ok)
      eq("bad_item", r.error.kind)
    end)
  end

  it("changes nothing in an item it has already read (property)", function()
    local function pick(rand, list)
      return list[rand(#list)]
    end
    property(300, function(rand)
      local raw = {
        kind = pick(rand, { "ref", "text" }),
        path = pick(rand, { "a.ts", "../b", "/abs/c.ts", "./d/../e" }),
        origin = pick(rand, { "scratch", { path = "x/y.ts", unsaved = true }, { path = "/z" } }),
        lang = pick(rand, { "", "lua" }),
        text = pick(rand, { "x", " two\nlines\n" }),
        range = rand(2) == 1 and { first = rand(9), last = rand(9) } or nil,
        note = rand(2) == 1 and "PR #7" or nil,
      }
      return raw
    end, function(raw)
      local once = item.parse(raw, "/r/web").value
      eq({ ok = true, value = once }, item.parse(once, "/elsewhere"))
    end)
  end)
end)

describe("item.from_snapshot", function()
  it("sends a clean saved file as a ref", function()
    eq({ ok = true, value = { kind = "ref", path = "/home/u/proj/src/foo.ts", range = { first = 10, last = 24 } } }, item.from_snapshot(snap()))
  end)

  it("sends a whole clean file as a ref without range", function()
    eq({ kind = "ref", path = "/home/u/proj/src/foo.ts" }, item.from_snapshot(snap({ range = vim.NIL })).value)
  end)

  it("sends unsaved edits as text, marked unsaved", function()
    local r = item.from_snapshot(snap({ modified = true }))
    eq("text", r.value.kind)
    eq({ path = "/home/u/proj/src/foo.ts", unsaved = true }, r.value.origin)
    eq("const x = 1", r.value.text)
    eq("typescript", r.value.lang)
  end)

  it("forces text on request", function()
    local r = item.from_snapshot(snap({ force_text = true }))
    eq("text", r.value.kind)
    eq({ path = "/home/u/proj/src/foo.ts", unsaved = false }, r.value.origin)
  end)

  it("sends a file that is not on disk as text", function()
    eq("text", item.from_snapshot(snap({ on_disk = false })).value.kind)
  end)

  it("labels an unnamed buffer", function()
    eq("[No Name]", item.from_snapshot(snap({ path = vim.NIL })).value.origin)
  end)

  it("labels another plugin's buffer by the name it chose", function()
    local over = { buftype = "nofile", path = "fugitive:///r/.git//abc/a.ts", on_disk = false }
    eq("fugitive:///r/.git//abc/a.ts", item.from_snapshot(snap(over)).value.origin)
    over.modified = true
    eq("fugitive:///r/.git//abc/a.ts (unsaved)", item.from_snapshot(snap(over)).value.origin)
  end)

  it("labels a help page", function()
    local r = item.from_snapshot(snap({ buftype = "help", path = "/nix/store/x/share/nvim/runtime/doc/lsp.txt" }))
    eq("help:lsp.txt", r.value.origin)
  end)

  it("labels a quote from the reply view as the agent's own answer", function()
    eq("your earlier answer", item.from_snapshot(snap({ buftype = "nofile", path = "relay://replies/3" })).value.origin)
  end)

  it("labels terminal output", function()
    eq("terminal", item.from_snapshot(snap({ buftype = "terminal", path = "term://~//123:bash" })).value.origin)
  end)

  it("refuses a blank text selection", function()
    eq({ ok = false, error = { kind = "empty_selection" } }, item.from_snapshot(snap({ path = vim.NIL, text = "  \n\t" })))
  end)

  it("sends a selection that cuts through lines as text, even from a clean file", function()
    local r = item.from_snapshot(snap({ partial = true, text = "x = 1" }))
    eq({ kind = "text", origin = { path = "/home/u/proj/src/foo.ts", unsaved = false }, range = { first = 10, last = 24 }, lang = "typescript", text = "x = 1" }, r.value)
  end)

  it("still refs an empty clean file (the agent reads it)", function()
    eq("ref", item.from_snapshot(snap({ text = "" })).value.kind)
  end)
end)
