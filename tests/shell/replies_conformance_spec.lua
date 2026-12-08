-- Conformance: replies written by the real Pi extension (replies.ts, reply-store.ts), read by
-- the real reply source, through this Neovim's real listener file. Opt in as for the Pi socket:
--   RELAY_PI_EXTENSION=~/.dotfiles/pi/extensions/nvim-relay nvim -l tests/run.lua
local dir = vim.env.RELAY_PI_EXTENSION
if not dir or dir == "" then
  io.stdout:write("skip replies conformance: set RELAY_PI_EXTENSION to run it\n")
  return
end
assert(vim.fn.executable("bun") == 1, "replies conformance needs bun")
dir = vim.fn.fnamemodify(vim.fn.expand(dir), ":p"):gsub("/$", "")
assert(vim.uv.fs_stat(dir .. "/reply-store.ts"), "no reply-store.ts in " .. dir)

local reply = require("relay.core.reply")
local replies = require("relay.shell.replies")

---Publish each draft through the extension; the script prints one outcome per draft.
local function publish(registry, drafts)
  local script = vim.fn.tempname() .. ".ts"
  vim.fn.writefile({
    ('import { buildReply } from "%s/replies.ts";'):format(dir),
    ('import { publish } from "%s/reply-store.ts";'):format(dir),
    "const drafts = JSON.parse(await Bun.stdin.text());",
    "for (const d of drafts) {",
    "  const r = buildReply(d);",
    "  const p = r.ok ? publish(process.argv[2], r.value) : r;",
    "  console.log(p.ok ? p.value : p.error.message);",
    "}",
  }, script)
  local r = vim.system({ "bun", script, registry }, { stdin = vim.json.encode(drafts) }):wait(15000)
  assert(r.code == 0, r.stderr)
  return vim.split(vim.trim(r.stdout), "\n")
end

describe("replies from the real Pi extension", function()
  it("are read back whole, and belong to the tab pinned to their socket", function()
    local saved = vim.env.XDG_RUNTIME_DIR
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    vim.env.XDG_RUNTIME_DIR = root
    local registry = root .. "/relay"
    local got = {}
    local source
    local ok, e = pcall(function()
      eq({ "no-listener" }, publish(registry, { { agent = "pi", session = "pi-1", at = 1765190000000, cwd = "/p", socket = "/s", text = "x" } }))
      -- Both sides refuse a time a file name cannot carry, in the same words.
      local early = { v = 1, agent = "pi", session = "pi-1", at = 1, cwd = "/p", socket = "/s", text = "x" }
      local refused = reply.parse("pi-1.1765190000000.a.json", early)
      eq({ refused.error }, publish(registry, { early }))

      source = replies.start({ cwd = "/p", keep_days = 7, now = function()
        return 1765190000000
      end }, function(list)
        vim.list_extend(got, list)
      end)
      eq(nil, source.state().error)

      local socket = registry .. "/pi-42.sock"
      local at = 1765190000000
      local huge = string.rep("漢", 100000) -- 300000 bytes: over the limit, cut on a character
      local drafts = {
        { agent = "pi", session = "pi-42", at = at, cwd = "/home/u/proj", socket = socket, tmuxPane = "%3", prompt = "Explain this\n\nsrc/a.ts:1-20", text = "It parses the header." },
        { agent = "pi", session = "pi-42", at = at + 1, cwd = "/home/u/proj", socket = socket, text = "Ærlig talt ✓", aborted = true },
        { agent = "pi", session = "pi-42", at = at + 2, cwd = "/home/u/proj", socket = socket, text = huge },
      }
      eq({ "written", "written", "written" }, publish(registry, drafts))
      await(function()
        return #got == 3
      end, 3000, "three replies")
      table.sort(got, function(a, b)
        return a.at < b.at
      end)

      eq("It parses the header.", got[1].text)
      eq("Explain this\n\nsrc/a.ts:1-20", got[1].prompt)
      eq("%3", got[1].pane)
      eq(true, got[2].aborted)
      eq("Ærlig talt ✓", got[2].text)
      eq(true, got[3].truncated)
      local kept = math.floor(reply.MAX_TEXT_BYTES / 3) -- as many whole characters as fit
      eq(string.rep("漢", kept), got[3].text)
      for _, r in ipairs(got) do
        truthy(reply.belongs(r, "pi:" .. socket, {}), r.name)
        eq(false, reply.belongs(r, "pi:/elsewhere.sock", {}))
      end
      eq({}, source.state().skipped)
    end)
    if source then
      source.stop()
    end
    vim.env.XDG_RUNTIME_DIR = saved
    vim.fn.delete(root, "rf")
    assert(ok, e)
  end)
end)
