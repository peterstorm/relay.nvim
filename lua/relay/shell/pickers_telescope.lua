-- The Telescope pickers: sessions with a live preview of their screen, questions you can type
-- straight into, the basket with code previews and edits, and the reply history.
-- Same contracts as relay.shell.ui (the native pickers); every callback runs exactly once.

local present = require("relay.core.present")
local reply = require("relay.core.reply")
local snapshot = require("relay.shell.snapshot")

local M = {}

local NONE = "(send with no question)"
local SCREEN_LINES = 80

---@return boolean
function M.available()
  return (pcall(require, "telescope"))
end

---@class relay.PickerSpec
---@field title string
---@field results any[]
---@field entry fun(x: any): { display: string, ordinal: string }
---@field preview (fun(x: any, buf: integer, win: integer))?
---@field preview_title string?
---@field theme table?
---@field sorter any?
---@field on_choose fun(x: any?, typed: string) <CR>, with the selection (if any) and the prompt text
---@field on_dismiss fun() closed any other way
---@field keys relay.PickerKey[]?

---A key the picker maps. `run` gets the selection (if any), the prompt text, and `close`,
---which closes the picker in place of on_choose and on_dismiss.
---@class relay.PickerKey
---@field modes string|string[]
---@field lhs string
---@field run fun(x: any?, typed: string, close: fun())
---@field desc string

---One picker. Exactly one of `on_choose`, `on_dismiss`, or a key's `close` ends it, once,
---after the picker has closed; a key that does not call `close` leaves the picker open.
---@param spec relay.PickerSpec
local function run(spec)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local previewers = require("telescope.previewers")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local done = false
  local function finish(fn)
    if not done then
      done = true
      fn()
    end
  end
  local opts = spec.theme or {}
  pickers
    .new(opts, {
      prompt_title = spec.title,
      finder = finders.new_table({
        results = spec.results,
        entry_maker = function(x)
          local e = spec.entry(x)
          return { value = x, display = e.display, ordinal = e.ordinal }
        end,
      }),
      sorter = spec.sorter or conf.generic_sorter(opts),
      previewer = spec.preview and previewers.new_buffer_previewer({
        title = spec.preview_title,
        define_preview = function(self, entry)
          spec.preview(entry.value, self.state.bufnr, self.state.winid)
        end,
      }) or nil,
      attach_mappings = function(prompt_bufnr, map)
        -- Telescope deletes the prompt buffer whenever the picker closes, however it closes.
        vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
          buffer = prompt_bufnr,
          once = true,
          callback = function()
            vim.schedule(function()
              finish(spec.on_dismiss)
            end)
          end,
        })
        local function current()
          local entry = action_state.get_selected_entry()
          return entry and entry.value, action_state.get_current_line()
        end
        actions.select_default:replace(function()
          local value, typed = current()
          finish(function()
            actions.close(prompt_bufnr)
            spec.on_choose(value, typed)
          end)
        end)
        for _, key in ipairs(spec.keys or {}) do
          map(key.modes, key.lhs, function()
            local value, typed = current()
            key.run(value, typed, function()
              finish(function()
                actions.close(prompt_bufnr)
              end)
            end)
          end, { desc = key.desc })
        end
        return true
      end,
    })
    :find()
end

---Set a preview buffer's text and highlight it as `ft`.
---@param buf integer
---@param lines string[]
---@param ft string?
local function show(buf, lines, ft)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if ft and ft ~= "" then
    require("telescope.previewers.utils").highlighter(buf, ft)
  end
end

---@param config relay.Config
---@param clock fun(at: integer): string
---@return table pickers with the relay.Ports picker signatures
function M.new(config, clock)
  local home = vim.env.HOME
  local P = {}

  ---What a target's screen shows now: its tmux pane, or its terminal buffer.
  ---@param t relay.Target
  ---@return string[]?
  local function screen(t)
    if t.transport == "tmux" then
      local cmd = vim.list_extend(vim.list_extend({}, config.tmux), { "capture-pane", "-p", "-J", "-t", t.pane })
      local ok, done = pcall(function()
        return vim.system(cmd, { text = true }):wait(1000)
      end)
      if ok and done.code == 0 then
        return present.screen_tail(vim.split(done.stdout or "", "\n", { plain = true }), SCREEN_LINES)
      end
    elseif t.transport == "nvim-term" and vim.api.nvim_buf_is_valid(t.bufnr) then
      return present.screen_tail(vim.api.nvim_buf_get_lines(t.bufnr, 0, -1, false), SCREEN_LINES)
    end
    return nil
  end

  function P.pick_target(options, prompt, cb, extras)
    run({
      title = prompt,
      results = options,
      entry = function(t)
        return { display = t.label, ordinal = t.label }
      end,
      preview_title = "session",
      preview = function(t, buf)
        local lines = present.target_preview(t, extras and extras.last_reply(t) or nil, clock)
        local shown = screen(t)
        if shown then
          vim.list_extend(lines, { "", "## screen", "", "```text" })
          vim.list_extend(lines, shown)
          lines[#lines + 1] = "```"
        end
        show(buf, lines, "markdown")
      end,
      on_choose = function(t)
        cb(t)
      end,
      on_dismiss = function()
        cb(nil)
      end,
    })
  end

  function P.ask_question(presets, allow_none, cb)
    local choices = vim.list_extend({}, presets)
    if allow_none then
      choices[#choices + 1] = NONE
    end
    local function answer(choice, typed)
      if choice == nil then
        return cb(vim.trim(typed) ~= "" and { kind = "question", text = vim.trim(typed) } or { kind = "dismissed" })
      end
      cb(choice == NONE and { kind = "none" } or { kind = "question", text = choice })
    end
    run({
      title = "Ask · type a question, or pick one",
      results = choices,
      theme = require("telescope.themes").get_dropdown({ layout_config = { width = 0.5 } }),
      sorter = require("telescope.sorters").get_substr_matcher(),
      entry = function(q)
        return { display = q, ordinal = q }
      end,
      on_choose = answer,
      on_dismiss = function()
        cb({ kind = "dismissed" })
      end,
      keys = {
        {
          modes = "i",
          lhs = "<M-CR>",
          run = function(_, typed, close)
            close()
            answer(nil, typed)
          end,
          desc = "send the typed question",
        },
      },
    })
  end

  function P.show_basket(b, act)
    if #b.items == 0 then
      return vim.notify("relay: the basket is empty", vim.log.levels.INFO)
    end
    local indices, cwd = {}, snapshot.cwd()
    for i = 1, #b.items do
      indices[i] = i
    end
    run({
      title = "relay basket · ⏎ open · C-d drop · C-x clear · C-s send",
      results = indices,
      entry = function(i)
        local line = present.basket_line(i, b.items[i], cwd, home)
        return { display = line, ordinal = line }
      end,
      preview_title = "item",
      preview = function(i, buf, win)
        local it = b.items[i]
        if it.kind == "text" then
          return show(buf, vim.split(it.text, "\n", { plain = true }), it.lang)
        end
        local ok, lines = pcall(vim.fn.readfile, it.path)
        show(buf, ok and lines or { "(cannot read " .. it.path .. ")" }, vim.filetype.match({ filename = it.path }))
        if ok and it.range then
          local ns = vim.api.nvim_create_namespace("relay_basket_preview")
          for l = it.range.first, math.min(it.range.last, #lines) do
            vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, { line_hl_group = "Visual" })
          end
          pcall(vim.api.nvim_win_set_cursor, win, { it.range.first, 0 })
          vim.api.nvim_win_call(win, function()
            vim.cmd("normal! zz")
          end)
        end
      end,
      on_choose = function(i)
        local it = i and b.items[i]
        if it and it.kind == "ref" then
          vim.cmd.edit(vim.fn.fnameescape(it.path))
          pcall(vim.api.nvim_win_set_cursor, 0, { it.range and it.range.first or 1, 0 })
        end
      end,
      on_dismiss = function() end,
      keys = {
        {
          modes = { "i", "n" },
          lhs = "<C-d>",
          run = function(i, _, close)
            if i then
              close()
              act.drop(i)
            end
          end,
          desc = "drop the item",
        },
        {
          modes = { "i", "n" },
          lhs = "<C-x>",
          run = function(_, _, close)
            close()
            act.clear()
          end,
          desc = "clear the basket",
        },
        {
          modes = { "i", "n" },
          lhs = "<C-s>",
          run = function(_, _, close)
            close()
            act.flush()
          end,
          desc = "send the basket",
        },
      },
    })
  end

  function P.pick_reply(list, cb)
    run({
      title = "relay replies · ⏎ open · C-y copy",
      results = list,
      entry = function(r)
        local line = present.reply_line(r, clock, home)
        return { display = line, ordinal = line .. " " .. r.text:sub(1, 500) }
      end,
      preview_title = "reply",
      preview = function(r, buf)
        show(buf, (reply.render({ r }, clock)), "markdown")
      end,
      on_choose = function(r)
        cb(r)
      end,
      on_dismiss = function()
        cb(nil)
      end,
      keys = {
        {
          modes = { "i", "n" },
          lhs = "<C-y>",
          run = function(r)
            if r then
              vim.fn.setreg(vim.v.register, r.text)
              vim.notify("relay: copied the reply", vim.log.levels.INFO)
            end
          end,
          desc = "copy the reply",
        },
      },
    })
  end

  return P
end

return M
