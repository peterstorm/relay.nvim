local basket = require("relay.core.basket")

local function gen_item(rand)
  if rand(1, 2) == 1 then
    local a = rand(1, 5)
    return { kind = "ref", path = "f" .. rand(1, 3) .. ".lua", range = { first = a, last = a + rand(0, 2) } }
  end
  return { kind = "text", origin = "[No Name]", lang = "", text = "t" .. rand(1, 3) }
end

describe("basket", function()
  it("starts empty", function()
    eq(0, basket.size(basket.empty()))
  end)

  it("drops by position", function()
    local b = basket.add(basket.add(basket.empty(), gen_item(function() return 1 end)), { kind = "ref", path = "z" })
    eq({ { kind = "ref", path = "z" } }, basket.drop(b, 1).value.items)
  end)

  it("refuses a position it does not hold", function()
    eq({ ok = false, error = { kind = "out_of_range", index = 3, size = 0 } }, basket.drop(basket.empty(), 3))
  end)

  it("adding is idempotent and never mutates the input (property)", function()
    property(300, function(rand)
      local items = {}
      for i = 1, rand(0, 8) do
        items[i] = gen_item(rand)
      end
      return items
    end, function(items)
      local b = basket.empty()
      for _, it in ipairs(items) do
        local before = vim.deepcopy(b)
        local once = basket.add(b, it)
        eq(before, b, "add left its input alone")
        eq(once, basket.add(once, it), "add twice = add once")
        b = once
      end
      -- No duplicates, and every distinct item is present in first-seen order.
      local distinct = {}
      for _, it in ipairs(items) do
        if not vim.iter(distinct):any(function(d) return vim.deep_equal(d, it) end) then
          distinct[#distinct + 1] = it
        end
      end
      eq(distinct, b.items)
    end)
  end)

  it("without keeps what was added during a send", function()
    local a, b, c = { kind = "ref", path = "a" }, { kind = "ref", path = "b" }, { kind = "ref", path = "c" }
    local sent = { a, b }
    local later = basket.add(basket.add(basket.add(basket.empty(), a), b), c)
    eq({ c }, basket.without(later, sent).items)
  end)

  it("drop never mutates the input (property)", function()
    property(200, function(rand)
      local b = basket.empty()
      for _ = 1, rand(1, 6) do
        b = basket.add(b, gen_item(rand))
      end
      return { basket = b, index = rand(1, basket.size(b)) }
    end, function(case)
      local before = vim.deepcopy(case.basket)
      local dropped = basket.drop(case.basket, case.index).value
      eq(before, case.basket)
      eq(basket.size(before) - 1, basket.size(dropped))
    end)
  end)
end)

describe("basket.drop at the edges", function()
  local two = basket.add(basket.add(basket.empty(), { kind = "ref", path = "a" }), { kind = "ref", path = "b" })
  it("refuses 0 and size + 1", function()
    eq({ ok = false, error = { kind = "out_of_range", index = 0, size = 2 } }, basket.drop(two, 0))
    eq({ ok = false, error = { kind = "out_of_range", index = 3, size = 2 } }, basket.drop(two, 3))
  end)
  it("takes 1 and size", function()
    eq({ { kind = "ref", path = "b" } }, basket.drop(two, 1).value.items)
    eq({ { kind = "ref", path = "a" } }, basket.drop(two, 2).value.items)
  end)
end)
