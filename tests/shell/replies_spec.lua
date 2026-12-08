-- The reply files on disk, in a private temporary registry: listener, scan, prune, watch.
local replies = require("relay.shell.replies")

local DAY = 24 * 60 * 60 * 1000
local NOW = 1765190000000

---Run fn with XDG_RUNTIME_DIR pointing at a fresh directory, then clean up.
local function in_registry(fn)
  local saved = vim.env.XDG_RUNTIME_DIR
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  vim.env.XDG_RUNTIME_DIR = root
  local ok, e = pcall(fn, root .. "/relay")
  vim.env.XDG_RUNTIME_DIR = saved
  vim.fn.delete(root, "rf")
  assert(ok, e)
end

---Write a reply file the way a writer does: a dot-named temporary, then a rename.
local function put(dir, name, record)
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  local tmp = dir .. "/." .. name .. ".tmp"
  vim.fn.writefile({ vim.json.encode(record) }, tmp)
  assert(vim.uv.fs_rename(tmp, dir .. "/" .. name))
end

local function record(text, at)
  return { v = 1, agent = "claude", session = "claude-s", at = at or NOW, cwd = "/p", tmuxPane = "%3", text = text }
end

local function name(at, nonce)
  return ("claude-s.%d.%s.json"):format(at or NOW, nonce or "a")
end

describe("replies.scan", function()
  it("reads each new reply once, and counts files that do not parse", function()
    in_registry(function(registry)
      local dir = registry .. "/replies"
      put(dir, name(NOW, "a"), record("one"))
      put(dir, name(NOW, "b"), { v = 9 })
      vim.fn.writefile({ "x" }, dir .. "/notes.txt")
      local seen = {}
      local first = replies.scan(seen)
      eq({ "one" }, vim.tbl_map(function(r)
        return r.text
      end, first.replies))
      eq({ name(NOW, "b") }, first.skipped)
      eq({ replies = {}, skipped = {} }, replies.scan(seen))
      put(dir, name(NOW + 1, "c"), record("two", NOW + 1))
      eq(1, #replies.scan(seen).replies)
    end)
  end)

  it("finds nothing when the directory does not exist yet", function()
    in_registry(function()
      eq({ replies = {}, skipped = {} }, replies.scan({}))
    end)
  end)
end)

describe("replies.prune", function()
  it("deletes replies older than keep_days and nothing else", function()
    in_registry(function(registry)
      local dir = registry .. "/replies"
      put(dir, name(NOW - 8 * DAY, "old"), record("old", NOW - 8 * DAY))
      put(dir, name(NOW - 6 * DAY, "new"), record("new", NOW - 6 * DAY))
      vim.fn.writefile({ "x" }, dir .. "/keep.txt")
      eq(1, replies.prune(NOW, 7))
      eq({ "claude-s." .. (NOW - 6 * DAY) .. ".new.json", "keep.txt" }, vim.fn.sort(vim.fn.readdir(dir)))
    end)
  end)
end)

describe("replies.start", function()
  it("registers a listener, reads what is there, then hears new replies as they land", function()
    in_registry(function(registry)
      put(registry .. "/replies", name(NOW, "a"), record("before"))
      local batches = {}
      local source = replies.start({ cwd = "/p", servername = "/srv", keep_days = 7, now = function()
        return NOW
      end }, function(list)
        batches[#batches + 1] = vim.tbl_map(function(r)
          return r.text
        end, list)
      end)
      local listener = vim.json.decode(table.concat(vim.fn.readfile(source.state().listener), ""))
      eq({ v = 1, agent = "nvim", pid = vim.uv.os_getpid(), cwd = "/p", servername = "/srv" }, listener)
      eq({ { "before" } }, batches)
      truthy(source.state().watching, "the watcher should be running")

      put(registry .. "/replies", name(NOW + 5, "b"), record("after", NOW + 5))
      await(function()
        return #batches == 2
      end, 3000, "the watcher to report the new reply")
      eq({ "after" }, batches[2])

      source.stop()
      eq(0, vim.fn.filereadable(source.state().listener))
    end)
  end)

  it("lets a missed event be made up by a scan", function()
    in_registry(function(registry)
      local got = {}
      local source = replies.start({ cwd = "/p", keep_days = 7, now = function()
        return NOW
      end }, function(list)
        vim.list_extend(got, list)
      end)
      source.stop() -- no watcher: only scans now
      put(registry .. "/replies", name(NOW, "a"), record("late"))
      source.scan()
      source.scan()
      eq(1, #got)
    end)
  end)

  it("refuses a registry other users can reach, and says why", function()
    in_registry(function(registry)
      vim.fn.mkdir(registry, "p")
      vim.uv.fs_chmod(registry, tonumber("755", 8))
      local source = replies.start({ cwd = "/p", keep_days = 7, now = function()
        return NOW
      end }, function() end)
      truthy(source.state().error:find("accessible to other users", 1, true), source.state().error)
      eq(false, source.state().watching)
      source.stop()
    end)
  end)
end)
