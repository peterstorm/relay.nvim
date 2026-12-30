-- The native pickers: vim.ui.select / vim.ui.input and quickfix. Used when telescope.nvim
-- cannot be loaded as the first picker opens (or ui.picker = "native");
-- relay.shell.pickers_telescope is the richer twin, with previews.

local present = require("relay.core.present")
local snapshot = require("relay.shell.snapshot")

local M = {}

local CUSTOM = "Custom…"
local NONE = "(no question)"

---@param options relay.Target[]
---@param prompt string
---@param cb fun(target: relay.Target?) nil when dismissed
function M.pick_target(options, prompt, cb)
  vim.ui.select(options, {
    prompt = prompt,
    format_item = function(t)
      return t.label
    end,
  }, cb)
end

---@alias relay.Answer { kind: "question", text: string } | { kind: "none" } | { kind: "dismissed" }

---@param presets string[]
---@param allow_none boolean offer sending with no question
---@param cb fun(answer: relay.Answer)
function M.ask_question(presets, allow_none, cb)
  local choices = vim.list_extend(vim.list_extend({}, presets), allow_none and { CUSTOM, NONE } or { CUSTOM })
  vim.ui.select(choices, { prompt = "Ask" }, function(choice)
    if choice == nil then
      return cb({ kind = "dismissed" })
    elseif choice == NONE then
      return cb({ kind = "none" })
    elseif choice ~= CUSTOM then
      return cb({ kind = "question", text = choice })
    end
    vim.ui.input({ prompt = "Ask: " }, function(text)
      cb((text and vim.trim(text) ~= "") and { kind = "question", text = text } or { kind = "dismissed" })
    end)
  end)
end

---The basket as a quickfix list: refs jump to their lines, text items show their origin.
---@param basket relay.Basket
function M.show_basket(basket)
  local entries, cwd = {}, snapshot.cwd()
  for i, it in ipairs(basket.items) do
    local line = present.basket_line(i, it, cwd, vim.env.HOME)
    if it.kind == "ref" then
      entries[#entries + 1] = {
        filename = it.path,
        lnum = it.range and it.range.first or 1,
        end_lnum = it.range and it.range.last or nil,
        text = line,
      }
    else
      entries[#entries + 1] = { text = line }
    end
  end
  vim.fn.setqflist({}, " ", { title = "relay basket", items = entries })
  vim.cmd(#entries > 0 and "copen" or "cclose")
end

---@param clock fun(at: integer): string
---@return fun(list: relay.Reply[], cb: fun(r: relay.Reply?))
function M.pick_reply(clock)
  return function(list, cb)
    vim.ui.select(list, {
      prompt = "Replies",
      format_item = function(r)
        return present.reply_line(r, clock, vim.env.HOME)
      end,
    }, cb)
  end
end

return M
