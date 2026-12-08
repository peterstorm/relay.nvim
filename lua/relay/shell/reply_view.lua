-- The reply view: one markdown buffer per tab, shown in a side window. It only displays what
-- relay.app hands it (lines and sections from relay.core.reply.render).

local reply = require("relay.core.reply")

local M = {}

---@class relay.ViewState
---@field buf integer
---@field win integer?
---@field sections relay.ReplySection[]
---@field title string
---@field pending boolean a float asked for while its tab was in the background

---@type table<integer, relay.ViewState> by tabpage handle
local views = {}

---@type { layout: "right"|"below"|"float", width: number, height: number }
local options = { layout = "right", width = 0.4, height = 0.35 }

---@param opts { layout: "right"|"below"|"float"?, width: number?, height: number? }
function M.configure(opts)
  options = vim.tbl_extend("force", options, opts or {})
end

local function valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---@param tab integer
---@return relay.ViewState
local function state(tab)
  local s = views[tab]
  if s and vim.api.nvim_buf_is_valid(s.buf) then
    return s
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_set_name(buf, ("relay://replies/%d"):format(tab))
  vim.bo[buf].filetype = "markdown"
  s = { buf = buf, win = nil, sections = {}, title = "", pending = false }
  views[tab] = s

  local function section_here()
    return reply.section_at(s.sections, vim.api.nvim_win_get_cursor(0)[1])
  end
  local function jump(step)
    local here = vim.api.nvim_win_get_cursor(0)[1]
    local list = step > 0 and s.sections or vim.fn.reverse(vim.deepcopy(s.sections))
    for _, sec in ipairs(list) do
      if (step > 0 and sec.first > here) or (step < 0 and sec.first < here) then
        return vim.api.nvim_win_set_cursor(0, { sec.first, 0 })
      end
    end
  end
  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "relay: " .. desc })
  end
  map("q", function()
    M.close(tab)
  end, "close the reply view")
  map("y", function()
    local sec = section_here()
    if sec then
      vim.fn.setreg(vim.v.register, sec.reply.text)
      vim.notify(("relay: copied the %s reply"):format(sec.reply.agent), vim.log.levels.INFO)
    end
  end, "copy the reply under the cursor")
  map("]]", function()
    jump(1)
  end, "next reply")
  map("[[", function()
    jump(-1)
  end, "previous reply")
  return s
end

---@param s relay.ViewState
local function decorate(s)
  if not valid_win(s.win) then
    return
  end
  local wo = vim.wo[s.win]
  wo.wrap = true
  wo.linebreak = true
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.spell = false
  wo.conceallevel = 2
  wo.winfixwidth = options.layout == "right"
  wo.winfixheight = options.layout == "below"
  wo.winbar = " relay · " .. s.title:gsub("%%", "%%%%") .. "%=q close · y copy · ]] [[ "
end

---Put the newest reply at the top of the view's window.
---@param s relay.ViewState
local function to_newest(s)
  local last = s.sections[#s.sections]
  vim.api.nvim_win_set_cursor(s.win, { last and last.first or 1, 0 })
  vim.api.nvim_win_call(s.win, function()
    vim.cmd("normal! zt")
  end)
end

---Replace the view's content. It jumps to the newest reply unless someone is reading an
---older one in it (the cursor sits above the newest reply in the focused view).
---@param tab integer
---@param title string
---@param lines string[]
---@param sections relay.ReplySection[]
function M.render(tab, title, lines, sections)
  local s = state(tab)
  local follow = true
  if valid_win(s.win) and s.win == vim.api.nvim_get_current_win() then
    local newest = s.sections[#s.sections]
    follow = vim.api.nvim_win_get_cursor(s.win)[1] >= (newest and newest.first or 1)
  end
  vim.bo[s.buf].modifiable = true
  vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
  vim.bo[s.buf].modifiable = false
  vim.bo[s.buf].modified = false
  s.sections, s.title = sections, title
  decorate(s)
  if follow and valid_win(s.win) then
    to_newest(s)
  end
end

---@param tab integer
---@return boolean
function M.is_open(tab)
  return views[tab] ~= nil and valid_win(views[tab].win)
end

---Show the view in `tab` (which need not be the current tab). A split opens in that tab at
---once; a float belongs to whichever tab is current, so for a background tab it waits until
---the tab is entered (M.open_pending).
---@param tab integer
---@param focus boolean move the cursor into it
function M.open(tab, focus)
  local s = state(tab)
  if options.layout == "float" and tab ~= vim.api.nvim_get_current_tabpage() then
    s.pending = not valid_win(s.win)
    return
  end
  s.pending = false
  if not valid_win(s.win) then
    local anchor = vim.api.nvim_tabpage_get_win(tab)
    local config
    if options.layout == "float" then
      local cols, rows = vim.o.columns, vim.o.lines
      local width, height = math.floor(cols * 0.7), math.floor(rows * 0.7)
      config = {
        relative = "editor",
        width = width,
        height = height,
        col = math.floor((cols - width) / 2),
        row = math.floor((rows - height) / 2) - 1,
        border = "rounded",
        title = " relay ",
      }
    elseif options.layout == "below" then
      config = { split = "below", win = anchor, height = math.max(8, math.floor(vim.o.lines * options.height)) }
    else
      config = { split = "right", win = anchor, width = math.max(50, math.floor(vim.o.columns * options.width)) }
    end
    s.win = vim.api.nvim_open_win(s.buf, false, config)
    decorate(s)
    to_newest(s)
  end
  if focus and tab == vim.api.nvim_get_current_tabpage() then
    vim.api.nvim_set_current_win(s.win)
  end
end

---Open a view that was asked for while its tab was in the background (on TabEnter).
function M.open_pending()
  local tab = vim.api.nvim_get_current_tabpage()
  local s = views[tab]
  if s and s.pending then
    M.open(tab, false)
  end
end

---@param tab integer
function M.close(tab)
  local s = views[tab]
  if s then
    s.pending = false
  end
  if s and valid_win(s.win) then
    if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
      vim.api.nvim_win_close(s.win, false)
    else
      vim.api.nvim_win_set_buf(s.win, vim.api.nvim_create_buf(true, false))
    end
  end
  if s then
    s.win = nil
  end
end

---One reply on its own, read-only, in a split: for opening a reply from the history.
---@param r relay.Reply
---@param lines string[]
function M.show_one(r, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "markdown"
  local win = vim.api.nvim_open_win(buf, true, { split = "right", win = 0, width = math.max(50, math.floor(vim.o.columns * options.width)) })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 2
  vim.wo[win].winbar = (" relay · %s reply · %s"):format(r.agent, r.name:gsub("%%", "%%%%"))
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true, desc = "relay: close" })
end

---Drop the views of tabs that have closed.
function M.forget_closed()
  for tab, s in pairs(views) do
    if not vim.api.nvim_tabpage_is_valid(tab) then
      if vim.api.nvim_buf_is_valid(s.buf) then
        vim.api.nvim_buf_delete(s.buf, { force = true })
      end
      views[tab] = nil
    end
  end
end

return M
