-- setup()'s options, parsed once: a complete relay.Config, and one line for each option that is
-- unknown or has a value relay cannot use. Such an option is left out and its default stands, so
-- a typo never stops relay from working, and never passes unseen.

---@class relay.Config
---@field keymaps boolean
---@field prefix string
---@field questions string[] presets offered by ask and flush
---@field claude_commands string[] tmux/process names that mean "Claude is running here"
---@field tmux string[] the tmux command (tests point it at a private server)
---@field submit_delay_ms number pause between a paste and its Enter
---@field timeout_ms number how long a Pi session gets to answer
---@field replies relay.RepliesConfig
---@field ui { picker: "auto"|"telescope"|"native" }

---@class relay.RepliesConfig
---@field enabled boolean listen for replies at all
---@field auto_open boolean open the view on the first reply after a send (else notify)
---@field layout "right"|"below"|"float"
---@field width number fraction of the screen for layout = "right"
---@field height number fraction of the screen for layout = "below"
---@field keep_days number replies older than this are deleted when Neovim starts

local M = {}

---@type relay.Config
M.defaults = {
  keymaps = true,
  prefix = "<leader>a",
  questions = { "Explain this", "Review this for bugs and design issues", "Quiz me on this" },
  claude_commands = { "claude", ".claude-wrapped" },
  tmux = { "tmux" },
  submit_delay_ms = 120,
  timeout_ms = 3000,
  replies = { enabled = true, auto_open = true, layout = "right", width = 0.4, height = 0.35, keep_days = 7 },
  ui = { picker = "auto" },
}

---What an option must be, in words, and whether a value is that.
---@class relay.OptionRule
---@field is string
---@field holds fun(v: any): boolean

---@type relay.OptionRule
local switch = {
  is = "true or false",
  holds = function(v)
    return type(v) == "boolean"
  end,
}

local function is_text(v)
  return type(v) == "string" and v ~= ""
end

---@param min integer how many it must hold
---@return relay.OptionRule
local function texts(min)
  return {
    is = min == 0 and "a list of strings" or "a list of at least one string",
    holds = function(v)
      return type(v) == "table" and vim.islist(v) and #v >= min and vim.iter(v):all(is_text)
    end,
  }
end

---@param is string
---@param holds fun(n: number): boolean
---@return relay.OptionRule
local function number(is, holds)
  return {
    is = is,
    holds = function(v)
      return type(v) == "number" and holds(v)
    end,
  }
end

local not_negative = number("a number, 0 or more", function(n)
  return n >= 0 and n < math.huge
end)

local fraction = number("a number above 0, at most 1", function(n)
  return n > 0 and n <= 1
end)

---@param choices string[]
---@return relay.OptionRule
local function one_of(choices)
  return {
    is = "one of " .. table.concat(vim.tbl_map(vim.inspect, choices), ", "),
    holds = function(v)
      return vim.list_contains(choices, v)
    end,
  }
end

---A rule for each option; a table of rules for each group of options.
local RULES = {
  keymaps = switch,
  prefix = { is = "a non-empty string", holds = is_text },
  questions = texts(0),
  claude_commands = texts(1),
  tmux = texts(1),
  submit_delay_ms = not_negative,
  timeout_ms = not_negative,
  replies = {
    enabled = switch,
    auto_open = switch,
    layout = one_of({ "right", "below", "float" }),
    width = fraction,
    height = fraction,
    keep_days = not_negative,
  },
  ui = { picker = one_of({ "auto", "telescope", "native" }) },
}

---@param given any
---@param rules table
---@param defaults table
---@param at string the group's name with its dot, "" at the top
---@param problems string[] added to
---@return table
local function parse_group(given, rules, defaults, at, problems)
  local out = vim.deepcopy(defaults)
  if type(given) ~= "table" then
    problems[#problems + 1] = ("%s is a table of options"):format(at == "" and "the argument" or at:sub(1, -2))
    return out
  end
  local names = vim.tbl_keys(given)
  table.sort(names, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, name in ipairs(names) do
    local rule, value, full = rules[name], given[name], at .. tostring(name)
    if rule == nil then
      problems[#problems + 1] = "there is no option " .. full
    elseif rule.holds == nil then
      out[name] = parse_group(value, rule, defaults[name], full .. ".", problems)
    elseif rule.holds(value) then
      out[name] = vim.deepcopy(value)
    else
      problems[#problems + 1] = ("%s is %s"):format(full, rule.is)
    end
  end
  return out
end

---@param opts any setup()'s argument; nil for none
---@return relay.Config
---@return string[] problems in the order of the options' names
function M.parse(opts)
  local problems = {}
  return parse_group(opts == nil and {} or opts, RULES, M.defaults, "", problems), problems
end

return M
