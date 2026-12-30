local config = require("relay.core.config")

local function problems(opts)
  local _, list = config.parse(opts)
  return list
end

describe("config.parse", function()
  it("gives the defaults, a copy, for no options", function()
    local parsed, list = config.parse(nil)
    eq(config.defaults, parsed)
    eq({}, list)
    parsed.replies.layout = "float"
    eq("right", config.defaults.replies.layout)
  end)

  it("puts the options given over the defaults, group by group, and lists as a whole", function()
    local parsed, list = config.parse({ prefix = ",a", questions = {}, claude_commands = { "cc" }, replies = { layout = "below" } })
    eq({}, list)
    eq({ ",a", {}, { "cc" }, "below", true }, { parsed.prefix, parsed.questions, parsed.claude_commands, parsed.replies.layout, parsed.replies.enabled })
  end)

  it("names each unknown or unusable option and keeps its default", function()
    local parsed, list = config.parse({
      keymap = false,
      timeout_ms = "3s",
      questions = { "Why?", 3 },
      claude_commands = {},
      replies = { layout = "left", width = 40, on = true },
      ui = "native",
      [1] = "x",
    })
    eq(config.defaults, parsed)
    eq({
      "there is no option 1",
      "claude_commands is a list of at least one string",
      "there is no option keymap",
      "questions is a list of strings",
      'replies.layout is one of "right", "below", "float"',
      "there is no option replies.on",
      "replies.width is a number above 0, at most 1",
      "timeout_ms is a number, 0 or more",
      "ui is a table of options",
    }, list)
    eq({ "the argument is a table of options" }, problems("fast"))
  end)

  it("holds each number to its bounds, both ends", function()
    eq({}, problems({ timeout_ms = 0, replies = { width = 1, height = 0.01, keep_days = 0 } }))
    eq({ "replies.height is a number above 0, at most 1", "replies.width is a number above 0, at most 1" }, problems({ replies = { width = 0, height = 1.01 } }))
    eq({ "submit_delay_ms is a number, 0 or more", "timeout_ms is a number, 0 or more" }, problems({ submit_delay_ms = -1, timeout_ms = math.huge }))
  end)

  it("shares no table with its argument", function()
    local given = { questions = { "Why?" } }
    local parsed = config.parse(given)
    given.questions[1] = "changed"
    eq({ "Why?" }, parsed.questions)
  end)

  it("gives a config it would itself accept, whatever it is given (property)", function()
    local junk = { true, false, -1, 0, 0.5, 40, math.huge, "", "right", "auto", {}, { "x" }, { "" }, { 1 }, { layout = "float" }, { on = 1 } }
    local function spoil(rand, t)
      local out = {}
      for k, v in pairs(t) do
        local pick = rand(3)
        if pick == 1 then
          out[k] = junk[rand(#junk)]
        elseif pick == 2 then
          out[k] = (type(v) == "table" and not vim.islist(v)) and spoil(rand, v) or v
        end
      end
      return out
    end
    property(500, function(rand)
      return spoil(rand, config.defaults)
    end, function(opts)
      local parsed = config.parse(opts)
      eq({ parsed, {} }, { config.parse(parsed) })
    end)
  end)

  it("takes every default as it is, whatever options are left out (property)", function()
    local function part(rand, t)
      local out = {}
      for k, v in pairs(t) do
        if rand(2) == 1 then
          out[k] = (type(v) == "table" and not vim.islist(v)) and part(rand, v) or v
        end
      end
      return out
    end
    property(200, function(rand)
      return part(rand, config.defaults)
    end, function(opts)
      eq({ config.defaults, {} }, { config.parse(opts) })
    end)
  end)
end)
