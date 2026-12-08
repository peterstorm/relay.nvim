-- The reply files on disk (docs/replies.md): this Neovim's listener registration, reading new
-- replies, pruning old ones, and watching the directory. Parsing and every decision about a
-- reply live in relay.core.reply.

local probe = require("relay.shell.probe")
local reply = require("relay.core.reply")

local M = {}

---@return string
function M.dir()
  return probe.registry_dir() .. "/replies"
end

---@return string
local function listener_path()
  return ("%s/nvim-%d.json"):format(probe.registry_dir(), vim.uv.os_getpid())
end

---A directory private to this user, created if missing. nil when it is, else why not.
---@param dir string
---@return string?
local function ensure_private(dir)
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  local stat = vim.uv.fs_stat(dir)
  if not stat or stat.type ~= "directory" then
    return dir .. " is not a directory"
  elseif stat.uid ~= vim.uv.getuid() then
    return ("%s is owned by uid %d"):format(dir, stat.uid)
  elseif bit.band(stat.mode, tonumber("077", 8)) ~= 0 then
    return ("%s is accessible to other users (mode %o)"):format(dir, bit.band(stat.mode, tonumber("777", 8)))
  end
  return nil
end

---Write `content` to `path` through a dot-named temporary file and a rename.
---@param path string
---@param content string
---@return string? error
local function write_atomically(path, content)
  local tmp = ("%s/.%s.%d.tmp"):format(vim.fs.dirname(path), vim.fs.basename(path), vim.uv.hrtime())
  local fd, open_err = vim.uv.fs_open(tmp, "w", tonumber("600", 8))
  if not fd then
    return open_err
  end
  local _, write_err = vim.uv.fs_write(fd, content)
  vim.uv.fs_close(fd)
  if write_err then
    vim.uv.fs_unlink(tmp)
    return write_err
  end
  local ok, rename_err = vim.uv.fs_rename(tmp, path)
  if not ok then
    vim.uv.fs_unlink(tmp)
    return rename_err
  end
  return nil
end

---Read and parse one reply file.
---@param file string a name in M.dir()
---@return relay.ReplyParse
function M.read(file)
  local path = M.dir() .. "/" .. file
  local fh = io.open(path, "r")
  if not fh then
    return { ok = false, error = "unreadable" }
  end
  local raw = fh:read("*a")
  fh:close()
  local ok, decoded = pcall(vim.json.decode, raw, { luanil = { object = true, array = true } })
  if not ok then
    return { ok = false, error = "not JSON" }
  end
  return reply.parse(file, decoded)
end

---@class relay.ReplyScan
---@field replies relay.Reply[] newly read, in no particular order
---@field skipped string[] names of reply files that did not parse

---Every reply file whose name is not in `seen`. Each name is read at most once: it goes into
---`seen` whether or not it parsed.
---@param seen table<string, true>
---@return relay.ReplyScan
function M.scan(seen)
  local out = { replies = {}, skipped = {} }
  local handle = vim.uv.fs_scandir(M.dir())
  if not handle then
    return out
  end
  while true do
    local name = vim.uv.fs_scandir_next(handle)
    if name == nil then
      break
    end
    if not seen[name] and reply.name_info(name) then
      seen[name] = true
      local parsed = M.read(name)
      if parsed.ok then
        out.replies[#out.replies + 1] = parsed.value
      else
        out.skipped[#out.skipped + 1] = name
      end
    end
  end
  return out
end

---Delete replies older than keep_days. Returns how many went.
---@param now integer milliseconds
---@param keep_days number
---@return integer
function M.prune(now, keep_days)
  local removed = 0
  local handle = vim.uv.fs_scandir(M.dir())
  while handle do
    local name = vim.uv.fs_scandir_next(handle)
    if name == nil then
      break
    end
    local info = reply.name_info(name)
    if info and reply.expired(info.at, now, keep_days) and vim.uv.fs_unlink(M.dir() .. "/" .. name) then
      removed = removed + 1
    end
  end
  return removed
end

---@class relay.ReplySource
---@field stop fun()
---@field scan fun() read anything new now
---@field state fun(): { listener: string, watching: boolean, error: string?, skipped: string[] }

---Start listening: register this Neovim, prune, read what is there, and watch for more.
---`on_replies` runs on the main loop with each batch of new replies.
---@param opts { cwd: string, servername: string?, keep_days: number, now: fun(): integer }
---@param on_replies fun(replies: relay.Reply[])
---@return relay.ReplySource
function M.start(opts, on_replies)
  local seen, skipped = {}, {}
  local status = { listener = listener_path(), watching = false, error = nil }
  local watcher

  local function scan()
    local found = M.scan(seen)
    vim.list_extend(skipped, found.skipped)
    if #found.replies > 0 then
      on_replies(found.replies)
    end
  end

  status.error = ensure_private(probe.registry_dir()) or ensure_private(M.dir())
  if status.error == nil then
    local listener = vim.json.encode({
      v = 1,
      agent = "nvim",
      pid = vim.uv.os_getpid(),
      cwd = opts.cwd,
      servername = opts.servername,
    })
    status.error = write_atomically(status.listener, listener .. "\n")
    M.prune(opts.now(), opts.keep_days)
    scan()
    watcher = vim.uv.new_fs_event()
    local ok = watcher
      and watcher:start(M.dir(), {}, function(err)
        if not err then
          vim.schedule(scan)
        end
      end)
    status.watching = ok == 0 or ok == true
  end

  return {
    stop = function()
      if watcher and not watcher:is_closing() then
        watcher:stop()
        watcher:close()
      end
      status.watching = false
      vim.uv.fs_unlink(status.listener)
    end,
    scan = scan,
    state = function()
      return { listener = status.listener, watching = status.watching, error = status.error, skipped = skipped }
    end,
  }
end

return M
