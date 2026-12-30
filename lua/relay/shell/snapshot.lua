-- Reads a buffer and selection into a pure Snapshot.

local item = require("relay.core.item")

local M = {}

---Resolve symlinks so buffer paths and the cwd agree with what tmux and Pi report.
---@param path string
---@return string
function M.real(path)
  return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
end

---Neovim's current directory, as tmux and Pi would report it.
---@return string
function M.cwd()
  return M.real(vim.fn.getcwd())
end

---@param buf integer
---@param force_text boolean
---@return relay.Snapshot
local function base(buf, force_text)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  local name = vim.api.nvim_buf_get_name(buf)
  local buftype = vim.bo[buf].buftype
  local stat = (name ~= "" and buftype == "") and vim.uv.fs_stat(name) or nil
  local on_disk = stat ~= nil and stat.type == "file"
  return {
    buf = buf,
    path = name ~= "" and (on_disk and M.real(name) or name) or nil,
    buftype = buftype,
    filetype = vim.bo[buf].filetype,
    modified = vim.bo[buf].modified,
    on_disk = on_disk,
    range = nil,
    text = "",
    partial = false,
    force_text = force_text,
  }
end

---Lines first..last (1-based, inclusive), as an Ex range gives them.
---@param buf integer
---@param first integer
---@param last integer
---@param force_text boolean
---@return relay.Snapshot
function M.lines(buf, first, last, force_text)
  local s = base(buf, force_text)
  s.range = item.range(first, last)
  s.text = table.concat(vim.api.nvim_buf_get_lines(buf, s.range.first - 1, s.range.last, false), "\n")
  return s
end

---@param buf integer
---@param force_text boolean
---@return relay.Snapshot
function M.whole(buf, force_text)
  local s = base(buf, force_text)
  s.text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  return s
end

---The live visual selection, exact for charwise and blockwise modes. Call while still in
---Visual mode (from an `x` mapping), before leaving it. A charwise or blockwise selection
---that does not cover its lines whole is marked partial, so it travels as text.
---@param buf integer
---@param force_text boolean
---@return relay.Snapshot
function M.visual(buf, force_text)
  local s = base(buf, force_text)
  local from, to = vim.fn.getpos("v"), vim.fn.getpos(".")
  s.range = item.range(from[2], to[2])
  s.text = table.concat(vim.fn.getregion(from, to, { type = vim.fn.mode() }), "\n")
  local whole_lines = table.concat(vim.api.nvim_buf_get_lines(buf, s.range.first - 1, s.range.last, false), "\n")
  s.partial = s.text ~= whole_lines
  return s
end

return M
