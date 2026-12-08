-- The Visual-mode capture path, driven through a real x-mode mapping as the keymaps are.
local snapshot = require("relay.shell.snapshot")

local captured

vim.keymap.set("x", "<F9>", function()
  captured = snapshot.visual(0, false)
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
end)

local function select(keys)
  captured = nil
  vim.cmd.enew()
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "alpha beta", "gamma delta", "epsilon" })
  vim.api.nvim_feedkeys(vim.keycode(keys .. "<F9>"), "x", false)
  local snap = captured
  vim.cmd("bwipeout!")
  return snap
end

describe("snapshot.visual (real Visual mode)", function()
  it("is exact for a charwise selection", function()
    local snap = select("gg0wvje")
    eq("beta\ngamma delta", snap.text)
    eq({ first = 1, last = 2 }, snap.range)
  end)

  it("takes whole lines for a linewise selection", function()
    local snap = select("ggjVj")
    eq("gamma delta\nepsilon", snap.text)
    eq({ first = 2, last = 3 }, snap.range)
  end)

  it("takes a block for a blockwise selection", function()
    local snap = select("gg<C-v>jl")
    eq("al\nga", snap.text)
  end)

  it("orders a selection made upwards", function()
    local snap = select("G0vk")
    eq({ first = 2, last = 3 }, snap.range)
  end)

  it("leaves Visual mode afterwards", function()
    select("ggV")
    eq("n", vim.fn.mode())
  end)
end)
