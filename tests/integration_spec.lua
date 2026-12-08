-- relay as a user has it: setup() with the real ports, a private registry, a reply file landing.
local relay = require("relay")

describe("relay replies end to end", function()
  it("shows a reply file in the open view of the tab pinned to its session", function()
    local saved = vim.env.XDG_RUNTIME_DIR
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    vim.env.XDG_RUNTIME_DIR = root
    local ok, e = pcall(function()
      relay.setup({ keymaps = false, ui = { picker = "native" } })
      vim.cmd("tabnew")
      vim.t.relay_target = "pi:" .. root .. "/relay/pi-77.sock"
      relay.toggle_replies()
      local buf = vim.api.nvim_get_current_buf()
      truthy(vim.api.nvim_buf_get_name(buf):match("^relay://replies/"), "the view has focus")
      truthy(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("No replies yet", 1, true))

      local record = { v = 1, agent = "pi", session = "pi-77", at = 1765190000000, cwd = "/p", socket = root .. "/relay/pi-77.sock", prompt = "Explain this", text = "It parses." }
      local tmp = root .. "/relay/replies/.x.tmp"
      vim.fn.writefile({ vim.json.encode(record) }, tmp)
      vim.uv.fs_rename(tmp, root .. "/relay/replies/pi-77.1765190000000.a.json")
      await(function()
        return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("It parses.", 1, true)
      end, 3000, "the reply in the view")
      eq(1, #relay.replies())
      vim.cmd("tabclose!")
    end)
    relay.setup({ keymaps = false, ui = { picker = "native" }, replies = { enabled = false } })
    vim.env.XDG_RUNTIME_DIR = saved
    vim.fn.delete(root, "rf")
    assert(ok, e)
  end)
end)

describe(":checkhealth relay", function()
  it("reports the pickers and the replies listener", function()
    local saved = vim.env.XDG_RUNTIME_DIR
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    vim.env.XDG_RUNTIME_DIR = root
    local ok, e = pcall(function()
      relay.setup({ keymaps = false, ui = { picker = "native" } })
      vim.cmd("checkhealth relay")
      local buf = vim.api.nvim_get_current_buf()
      local function text()
        return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      end
      await(function()
        return text():find("relay.nvim: replies", 1, true) -- 0.11+ fills the report asynchronously
      end, 5000, "the health report")
      text = text()
      truthy(text:find("pickers: vim.ui.select", 1, true), text)
      truthy(text:find("listening as " .. root .. "/relay/nvim-", 1, true), text)
      truthy(text:find("watching for reply files", 1, true), text)
      vim.cmd("bwipeout!")
    end)
    relay.setup({ keymaps = false, ui = { picker = "native" }, replies = { enabled = false } })
    vim.env.XDG_RUNTIME_DIR = saved
    vim.fn.delete(root, "rf")
    assert(ok, e)
  end)
end)
