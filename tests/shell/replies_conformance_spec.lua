-- Conformance: replies written by both real writers (agent/src: Pi's publisher, and Claude Code's
-- hook through its start script), read by the real reply source, through this Neovim's real listener
-- file. Skipped without bun, unless RELAY_REQUIRE_BUN=1.
if vim.fn.executable("bun") ~= 1 then
  assert(vim.env.RELAY_REQUIRE_BUN ~= "1", "bun is not on PATH")
  io.stdout:write("skip replies conformance: it needs bun\n")
  return
end
local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/agent"

local reply = require("relay.core.reply")
local replies = require("relay.shell.replies")

---Publish each draft through the extension; the script prints one outcome per draft.
local function publish(registry, drafts)
  local script = vim.fn.tempname() .. ".ts"
  vim.fn.writefile({
    ('import { buildReply } from "%s/src/replies.ts";'):format(dir),
    ('import { publish } from "%s/src/reply-store.ts";'):format(dir),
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

---Runs fn(registry, got, listen) in a registry of its own. `listen` starts the real reply source, which adds
---what it hears to `got` and is stopped afterwards.
local function in_registry(fn)
  local saved = vim.env.XDG_RUNTIME_DIR
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  vim.env.XDG_RUNTIME_DIR = root
  local got, source = {}, nil
  local ok, e = pcall(fn, root .. "/relay", got, function()
    source = replies.start({ cwd = "/p", keep_days = 7, now = function()
      return 1765190000000
    end }, function(list)
      vim.list_extend(got, list)
    end)
    eq(nil, source.state().error)
    return source
  end)
  if source then
    source.stop()
  end
  vim.env.XDG_RUNTIME_DIR = saved
  vim.fn.delete(root, "rf")
  assert(ok, e)
end

describe("replies from the real Claude Code hook", function()
  it("carry the question and the answer to the tab pinned to Claude's pane", function()
    in_registry(function(registry, got, listen)
      listen()
      ---One event, as Claude Code runs the hook for it.
      local function hook(event)
        local input = vim.tbl_extend("error", event, { session_id = "0b7c", cwd = "/home/u/proj" })
        local r = vim
          .system({ "sh", dir .. "/hooks/nvim-relay-reply.sh" }, { stdin = vim.json.encode(input), env = { TMUX_PANE = "%7", NVIM = "" } })
          :wait(15000)
        eq({ 0, "", "" }, { r.code, r.stdout, r.stderr })
      end
      hook({ hook_event_name = "UserPromptSubmit", prompt = "Explain this\n\nsrc/a.ts:1-20" })
      hook({ hook_event_name = "Stop", stop_hook_active = false, last_assistant_message = "It parses the header ✓" })
      await(function()
        return #got == 1
      end, 3000, "the reply")
      eq({ "claude", "Explain this\n\nsrc/a.ts:1-20", "It parses the header ✓" }, { got[1].agent, got[1].prompt, got[1].text })
      eq(true, reply.belongs(got[1], "tmux:%7", {}))
      eq(false, reply.belongs(got[1], "tmux:%8", {}))
      eq({}, vim.fn.glob(registry .. "/*.prompt", false, true), "the question is not left behind")
    end)
  end)
end)

describe("replies from the real Pi extension", function()
  it("are read back whole, and belong to the tab pinned to their socket", function()
    in_registry(function(registry, got, listen)
      eq({ "no-listener" }, publish(registry, { { agent = "pi", session = "pi-1", at = 1765190000000, cwd = "/p", socket = "/s", text = "x" } }))
      -- Both sides refuse a time a file name cannot carry, in the same words.
      local early = { v = 1, agent = "pi", session = "pi-1", at = 1, cwd = "/p", socket = "/s", text = "x" }
      local refused = reply.parse("pi-1.1765190000000.a.json", early)
      eq({ refused.error }, publish(registry, { early }))

      local source = listen()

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
  end)
end)
