-- The probe's reads of the world: the registry directory, Pi registrations, tmux.
local probe = require("relay.shell.probe")

---Run fn with environment variables set (nil unsets), restoring them afterwards.
local function with_env(vars, fn)
  local saved = {}
  for k, v in pairs(vars) do
    saved[k] = vim.env[k] or vim.NIL
    vim.env[k] = v ~= vim.NIL and v or nil
  end
  local ok, e = pcall(fn)
  for k, v in pairs(saved) do
    vim.env[k] = v ~= vim.NIL and v or nil
  end
  assert(ok, e)
end

describe("probe.registry_dir", function()
  local uid = vim.uv.getuid()

  it("prefers $XDG_RUNTIME_DIR", function()
    with_env({ XDG_RUNTIME_DIR = "/run/user/7", TMPDIR = "/var/tmp" }, function()
      eq("/run/user/7/relay", probe.registry_dir())
    end)
  end)

  it("falls back to $TMPDIR, without its trailing slash", function()
    with_env({ XDG_RUNTIME_DIR = "", TMPDIR = "/var/tmp//" }, function()
      eq(("/var/tmp/relay-%d"):format(uid), probe.registry_dir())
    end)
  end)

  it("falls back to /tmp without either", function()
    with_env({ XDG_RUNTIME_DIR = vim.NIL, TMPDIR = vim.NIL }, function()
      eq(("/tmp/relay-%d"):format(uid), probe.registry_dir())
    end)
  end)
end)

describe("probe.registrations", function()
  it("reads live and dead registrations and skips files that are not JSON", function()
    local runtime = vim.fn.tempname()
    vim.fn.mkdir(runtime .. "/relay", "p")
    local function write(name, content)
      vim.fn.writefile({ content }, runtime .. "/relay/" .. name)
    end
    local live, dead = vim.uv.os_getpid(), 2 ^ 22 + 7 -- above Linux's pid_max
    write("pi-1.json", vim.json.encode({ v = 1, agent = "pi", pid = live }))
    write("pi-2.json", vim.json.encode({ v = 1, agent = "pi", pid = dead }))
    write("pi-3.json", "{ half written")
    write("other.json", vim.json.encode({ v = 1, agent = "pi", pid = live }))
    with_env({ XDG_RUNTIME_DIR = runtime }, function()
      local regs = probe.registrations()
      table.sort(regs, function(a, b)
        return a.decoded.pid < b.decoded.pid
      end)
      eq({ { pid = live, alive = true }, { pid = dead, alive = false } }, vim.tbl_map(function(r)
        return { pid = r.decoded.pid, alive = r.alive }
      end, regs))
    end)
  end)
end)

describe("probe.tmux_panes", function()
  it("is absent without a tmux binary", function()
    eq({ kind = "absent" }, probe.tmux_panes({ "relay-no-such-tmux" }))
  end)

  it("reports a tmux that fails for another reason, with its words", function()
    eq({ kind = "failed", reason = "permission denied" }, probe.tmux_panes({ "sh", "-c", "echo 'permission denied' >&2; exit 1", "--" }))
  end)

  if vim.fn.executable("tmux") == 1 then
    local server = "relay-probe-" .. vim.uv.os_getpid()
    local TMUX = { "tmux", "-L", server, "-f", "/dev/null" }

    it("is absent when no tmux server runs", function()
      eq({ kind = "absent" }, probe.tmux_panes(TMUX))
    end)

    it("lists the panes of a running server", function()
      vim.system(vim.list_extend(vim.list_extend({}, TMUX), { "new-session", "-d", "sleep 30" })):wait()
      local got = probe.tmux_panes(TMUX)
      vim.system(vim.list_extend(vim.list_extend({}, TMUX), { "kill-server" })):wait()
      eq("panes", got.kind)
      eq(1, #require("relay.core.discover").parse_tmux(got.raw))
    end)
  end
end)

describe("probe.process_cwd", function()
  it("reads a live process's working directory, on Linux and macOS alike", function()
    local dir = vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/"))
    local job = vim.system({ "sleep", "5" }, { cwd = dir })
    local ok, got = pcall(probe.process_cwd, job.pid)
    job:kill(9)
    assert(ok, got)
    eq(dir, got and vim.uv.fs_realpath(got))
  end)

  it("is nil for a process that does not exist", function()
    local job = vim.system({ "true" })
    local pid = job.pid
    job:wait()
    eq(nil, probe.process_cwd(pid))
  end)
end)

describe("probe.tree_pids", function()
  it("holds a process and its children", function()
    local job = vim.system({ "sh", "-c", "sleep 5 & wait" })
    local child = await(function()
      local ok, kids = pcall(vim.api.nvim_get_proc_children, job.pid)
      return ok and kids[1]
    end, 3000, "the child process")
    local set = probe.tree_pids(job.pid)
    job:kill(9)
    vim.system({ "kill", "-9", tostring(child) }):wait()
    truthy(set[job.pid] and set[child], vim.inspect(set))
  end)
end)
