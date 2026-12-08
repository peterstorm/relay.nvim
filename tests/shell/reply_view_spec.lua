-- The reply view in a real Neovim: windows, following, keys, tabs.
local reply = require("relay.core.reply")
local view = require("relay.shell.reply_view")

local function r(name, at, text)
  return { name = name, agent = "claude", session = "s", at = at, cwd = "/p", text = text or ("answer " .. name), aborted = false, truncated = false }
end

local function render(tab, list)
  local lines, sections = reply.render(list, function(at)
    return "t" .. at
  end)
  view.render(tab, "claude · test", lines, sections)
  return lines
end

---A clean tab with one ordinary window, closed again afterwards.
local function in_tab(fn)
  vim.cmd("tabnew")
  local tab = vim.api.nvim_get_current_tabpage()
  local ok, e = pcall(fn, tab)
  view.close(tab)
  vim.cmd("tabclose!")
  view.forget_closed()
  assert(ok, e)
end

local function view_win(tab)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):match("^relay://replies/") then
      return win
    end
  end
end

describe("reply view", function()
  it("opens on the right without taking focus, as markdown, showing the newest reply", function()
    in_tab(function(tab)
      local code = vim.api.nvim_get_current_win()
      render(tab, { r("a", 1), r("b", 2) })
      view.open(tab, false)
      local win = view_win(tab)
      truthy(win, "a view window")
      eq(code, vim.api.nvim_get_current_win())
      eq("markdown", vim.bo[vim.api.nvim_win_get_buf(win)].filetype)
      truthy(vim.api.nvim_win_get_position(win)[2] > 0, "it should sit to the right")
      eq("## claude · t2", vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), vim.api.nvim_win_get_cursor(win)[1] - 1, vim.api.nvim_win_get_cursor(win)[1], false)[1])
      eq(false, vim.bo[vim.api.nvim_win_get_buf(win)].modifiable)
      truthy(vim.wo[win].winbar:find("claude · test", 1, true))
    end)
  end)

  it("takes focus when asked, and closes with q", function()
    in_tab(function(tab)
      render(tab, { r("a", 1) })
      view.open(tab, true)
      eq(view_win(tab), vim.api.nvim_get_current_win())
      vim.api.nvim_feedkeys("q", "x", false)
      eq(nil, view_win(tab))
      eq(false, view.is_open(tab))
    end)
  end)

  it("follows new replies unless the reader has scrolled up", function()
    in_tab(function(tab)
      render(tab, { r("a", 1), r("b", 2) })
      view.open(tab, true)
      local win = view_win(tab)
      render(tab, { r("a", 1), r("b", 2), r("c", 3) })
      eq("## claude · t3", vim.api.nvim_get_current_line())
      vim.api.nvim_win_set_cursor(win, { 1, 0 })
      render(tab, { r("a", 1), r("b", 2), r("c", 3), r("d", 4) })
      eq(1, vim.api.nvim_win_get_cursor(win)[1])
    end)
  end)

  it("moves between replies with ]] and [[, and copies the one under the cursor with y", function()
    in_tab(function(tab)
      render(tab, { r("a", 1, "first text"), r("b", 2, "second text") })
      view.open(tab, true)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.api.nvim_feedkeys("]]", "x", false)
      eq("## claude · t2", vim.api.nvim_get_current_line())
      vim.api.nvim_feedkeys("[[", "x", false)
      eq("## claude · t1", vim.api.nvim_get_current_line())
      vim.api.nvim_feedkeys("y", "x", false)
      eq("first text", vim.fn.getreg('"'))
    end)
  end)

  it("can open in a tab that is not the current one", function()
    in_tab(function(tab)
      vim.cmd("tabnew")
      local other = vim.api.nvim_get_current_tabpage()
      render(tab, { r("a", 1) })
      view.open(tab, false)
      eq(other, vim.api.nvim_get_current_tabpage())
      truthy(view_win(tab), "the view opened in its own tab")
      vim.cmd("tabclose!")
    end)
  end)

  it("gives each tab its own view, and forgets a closed tab's", function()
    local function views()
      return #vim.tbl_filter(function(b)
        return vim.api.nvim_buf_get_name(b):match("^relay://replies/") ~= nil
      end, vim.api.nvim_list_bufs())
    end
    local before = views()
    in_tab(function(tab)
      render(tab, { r("a", 1) })
      view.open(tab, false)
      in_tab(function(inner)
        render(inner, { r("b", 2) })
        eq(before + 2, views())
      end)
    end)
    eq(before, views())
  end)
end)
