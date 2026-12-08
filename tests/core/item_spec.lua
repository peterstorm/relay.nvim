local item = require("relay.core.item")

local function snap(over)
  local s = vim.tbl_extend("force", {
    cwd = "/home/u/proj",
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
end)

describe("item.from_snapshot", function()
  it("sends a clean saved file as a ref", function()
    eq({ ok = true, value = { kind = "ref", path = "src/foo.ts", range = { first = 10, last = 24 } } }, item.from_snapshot(snap()))
  end)

  it("sends a whole clean file as a ref without range", function()
    eq({ kind = "ref", path = "src/foo.ts" }, item.from_snapshot(snap({ range = vim.NIL })).value)
  end)

  it("sends unsaved edits as text, marked unsaved", function()
    local r = item.from_snapshot(snap({ modified = true }))
    eq("text", r.value.kind)
    eq("src/foo.ts (unsaved)", r.value.origin)
    eq("const x = 1", r.value.text)
    eq("typescript", r.value.lang)
  end)

  it("forces text on request", function()
    local r = item.from_snapshot(snap({ force_text = true }))
    eq("text", r.value.kind)
    eq("src/foo.ts", r.value.origin)
  end)

  it("sends a file that is not on disk as text", function()
    eq("text", item.from_snapshot(snap({ on_disk = false })).value.kind)
  end)

  it("labels an unnamed buffer", function()
    eq("[No Name]", item.from_snapshot(snap({ path = vim.NIL })).value.origin)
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
    eq({ kind = "text", origin = "src/foo.ts", range = { first = 10, last = 24 }, lang = "typescript", text = "x = 1" }, r.value)
  end)

  it("still refs an empty clean file (the agent reads it)", function()
    eq("ref", item.from_snapshot(snap({ text = "" })).value.kind)
  end)
end)
