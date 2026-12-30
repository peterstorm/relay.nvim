local present = require("relay.core.present")

local clock = function(at)
  return "t" .. at
end

describe("present.basket_line", function()
  it("shows a reference by path and range, under Neovim's directory or ~", function()
    eq("[1] a.lua:4", present.basket_line(1, { kind = "ref", path = "/w/a.lua", range = { first = 4, last = 4 } }, "/w", "/h"))
    eq("[2] ~/p/a.lua:3-9", present.basket_line(2, { kind = "ref", path = "/h/p/a.lua", range = { first = 3, last = 9 } }, "/w", "/h"))
    eq("[1] /x/a.lua:4", present.basket_line(1, { kind = "ref", path = "/x/a.lua", range = { first = 4, last = 4 } }, "/w", "/h"))
    eq("[1] /x/a.lua", present.basket_line(1, { kind = "ref", path = "/x/a.lua" }, "/w", "/h"))
  end)

  it("shows text by origin, language and first line", function()
    eq("[3] scratch:1-2 · lua · local x = 1", present.basket_line(3, { kind = "text", origin = "scratch", lang = "lua", text = "\nlocal x = 1\nmore", range = { first = 1, last = 2 } }, "/w"))
    eq("[1] term · text · hi", present.basket_line(1, { kind = "text", origin = "term", lang = "", text = "hi" }, "/w"))
    eq("[1] a.lua (unsaved) · lua · hi", present.basket_line(1, { kind = "text", origin = { path = "/w/a.lua", unsaved = true }, lang = "lua", text = "hi" }, "/w"))
  end)
end)

describe("present.reply_line", function()
  it("is time, agent, place and what was asked", function()
    local r = { at = 5, agent = "pi", cwd = "/h/proj", prompt = "Explain this\nsrc", text = "x" }
    eq("t5  pi      ~/proj  Explain this", present.reply_line(r, clock, "/h"))
  end)
end)

describe("present.target_preview", function()
  it("lists what the target is, then its last answer", function()
    local t = { transport = "tmux", agent = "claude", pane = "%3", window = "@1", cwd = "/p", label = "claude · %3" }
    eq({
      "# claude · %3",
      "",
      "- **transport**: `tmux`",
      "- **cwd**: `/p`",
      "- **pane**: `%3`",
      "",
      "## last reply · t9",
      "",
      "done",
    }, present.target_preview(t, { at = 9, text = "done\n" }, clock))
  end)

  it("says when the cwd is unknown, and has no reply section without a reply", function()
    local t = { transport = "nvim-term", agent = "claude", bufnr = 1, chan = 1, label = "term" }
    eq({ "# term", "", "- **transport**: `nvim-term`", "- **cwd**: `unknown`" }, present.target_preview(t, nil, clock))
  end)
end)

describe("present.screen_tail", function()
  it("keeps the last lines above the terminal's blank padding", function()
    eq({ "b", "c" }, present.screen_tail({ "a", "b", "c", "", "  " }, 2))
    eq({}, present.screen_tail({ "", "" }, 3))
    eq({ "a" }, present.screen_tail({ "a" }, 5))
  end)
end)

describe("present labels (property)", function()
  local pick = function(rand, list)
    return list[rand(#list)]
  end
  local texts = { "", "\n\n", "  x", "local a = 1\nb", "漢字 ✓", "\t\n  y" }
  local function any_item(rand)
    if rand() < 0.5 then
      local first = rand(200)
      return { kind = "ref", path = pick(rand, { "/h/p/a.lua", "/x/y.ts", "/w/rel.md" }), range = rand() < 0.8 and { first = first, last = first + rand(30) - 1 } or nil }
    end
    return { kind = "text", origin = pick(rand, { "scratch", "terminal", "[No Name]", "your earlier answer" }), lang = pick(rand, { "", "lua", "markdown" }), text = pick(rand, texts) }
  end

  it("names every basket item on one non-empty line that starts with its number", function()
    property(300, function(rand)
      return { i = rand(99), item = any_item(rand) }
    end, function(c)
      local line = present.basket_line(c.i, c.item, "/w", "/h")
      truthy(vim.startswith(line, ("[%d] "):format(c.i)), line)
      truthy(#line > #("[%d] "):format(c.i), line)
      eq(nil, line:find("\n", 1, true))
    end)
  end)

  it("keeps the order of the replies it lists, each on one line", function()
    property(200, function(rand)
      local list = {}
      for k = 1, rand(8) do
        list[k] = { at = k, agent = pick(rand, { "pi", "claude" }), cwd = pick(rand, { "/h/p", "/x" }), prompt = rand() < 0.5 and pick(rand, texts) or nil, text = "t" }
      end
      return list
    end, function(list)
      local lines = vim.tbl_map(function(r)
        return present.reply_line(r, clock, "/h")
      end, list)
      for k, line in ipairs(lines) do
        truthy(vim.startswith(line, "t" .. k), line)
        eq(nil, line:find("\n", 1, true))
      end
    end)
  end)
end)
