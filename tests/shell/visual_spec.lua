-- The Visual-mode capture path, driven through a real x-mode mapping as the keymaps are.
local item = require("relay.core.item")
local snapshot = require("relay.shell.snapshot")

local captured

vim.keymap.set("x", "<F9>", function()
  captured = snapshot.visual(0, false)
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
end)

local LINES = { "alpha beta", "gamma delta", "epsilon" }

local function select(keys)
  captured = nil
  vim.cmd.enew()
  vim.api.nvim_buf_set_lines(0, 0, -1, false, LINES)
  vim.api.nvim_feedkeys(vim.keycode(keys .. "<F9>"), "x", false)
  local snap = captured
  vim.cmd("bwipeout!")
  return snap
end

describe("snapshot.visual (real Visual mode)", function()
  it("is exact for a charwise selection, and marks it partial", function()
    local snap = select("gg0wvje")
    eq("beta\ngamma delta", snap.text)
    eq({ first = 1, last = 2 }, snap.range)
    eq(true, snap.partial)
  end)

  it("takes whole lines for a linewise selection", function()
    local snap = select("ggjVj")
    eq("gamma delta\nepsilon", snap.text)
    eq({ first = 2, last = 3 }, snap.range)
    eq(false, snap.partial)
  end)

  it("does not mark a charwise selection of whole lines partial", function()
    local snap = select("gg0vj$h")
    eq("alpha beta\ngamma delta", snap.text)
    eq(false, snap.partial)
  end)

  it("takes a block for a blockwise selection", function()
    local snap = select("gg<C-v>jl")
    eq("al\nga", snap.text)
    eq(true, snap.partial)
  end)

  it("orders a selection made upwards", function()
    local snap = select("G0vk")
    eq({ first = 2, last = 3 }, snap.range)
  end)

  it("leaves Visual mode afterwards", function()
    select("ggV")
    eq("n", vim.fn.mode())
  end)

  it("sends part of a line of a clean saved file as text, not a line ref", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = snapshot.real(dir) -- once it exists: macOS's temporary directory is a symlink
    vim.fn.writefile(LINES, dir .. "/v.lua")
    vim.cmd.cd(dir)
    vim.cmd.edit(dir .. "/v.lua")
    captured = nil
    vim.api.nvim_feedkeys(vim.keycode("gg0wve<F9>"), "x", false)
    local it_ = item.from_snapshot(captured).value
    vim.cmd("bwipeout!")
    eq({ kind = "text", origin = { path = dir .. "/v.lua", unsaved = false }, range = { first = 1, last = 1 }, lang = "lua", text = "beta" }, it_)
  end)
end)
