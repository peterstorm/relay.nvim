-- Integration: a real :terminal running `cat`, standing in for Claude in Neovim's own terminal.
local nvim_term = require("relay.shell.nvim_term")

local function terminal()
  vim.cmd.enew()
  -- jobstart's `term` option is 0.11+; 0.10 has termopen, deprecated since.
  local chan = vim.fn.has("nvim-0.11") == 1 and vim.fn.jobstart({ "cat" }, { term = true }) or vim.fn.termopen({ "cat" })
  assert(chan > 0, "could not start a terminal")
  return { transport = "nvim-term", agent = "claude", bufnr = vim.api.nvim_get_current_buf(), chan = chan, label = "term test" }
end

local function deliver(target, text, delivery, delay)
  local got
  nvim_term.deliver(target, { delivery = delivery }, text, { submit_delay_ms = delay or 50 }, function(r)
    got = r
  end)
  return await(function()
    return got
  end, 3000, "the delivery")
end

---How often `needle` shows on the terminal screen, once it has shown `want` times.
local function shows(target, needle, want)
  local count = 0
  vim.wait(3000, function()
    local screen = table.concat(vim.api.nvim_buf_get_lines(target.bufnr, 0, -1, false), "\n")
    local _, n = screen:gsub(vim.pesc(needle), "")
    count = n
    return n >= want
  end, 20)
  return count
end

local function close(target)
  pcall(vim.fn.jobstop, target.chan)
  pcall(vim.api.nvim_buf_delete, target.bufnr, { force = true })
end

describe("nvim terminal adapter", function()
  it("pastes a draft without pressing Enter", function()
    local target = terminal()
    eq({ ok = true }, deliver(target, "hello draft", "draft"))
    -- The tty echoes the paste once; without an Enter cat never prints it back.
    eq(1, shows(target, "hello draft", 1))
    vim.wait(150)
    eq(1, shows(target, "hello draft", 1))
    close(target)
  end)

  it("submits with a separate Enter", function()
    local target = terminal()
    eq({ ok = true }, deliver(target, "ask this", "submit"))
    -- Echoed as typed, then printed back by cat once Enter arrives.
    eq(2, shows(target, "ask this", 2))
    close(target)
  end)

  it("refuses a terminal that is gone", function()
    local target = terminal()
    close(target)
    eq({ ok = false, error = { kind = "target_gone", label = "term test" } }, deliver(target, "x", "draft"))
  end)

  it("reports a paste whose Enter never arrived", function()
    local target = terminal()
    local got
    nvim_term.deliver(target, { delivery = "submit" }, "half sent", { submit_delay_ms = 300 }, function(r)
      got = r
    end)
    vim.fn.jobstop(target.chan)
    local r = await(function()
      return got
    end, 3000, "the delivery")
    eq("transport_failed", r.error.kind)
    truthy(r.error.message:find("not submitted", 1, true), r.error.message)
    close(target)
  end)
end)
