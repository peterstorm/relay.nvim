# relay.nvim

Ship code from Neovim into an agent session that is **already running**, either Claude Code or
Pi, for reading code, reviewing it, and studying. The agent keeps its own terminal; its answers
come back into a side window next to the code.

```
 ┌─ nvim ──────────────┐          ┌─ tmux pane / any terminal ─┐
 │  select lines       │  ,as  →  │ ❯ src/auth.ts:40-62        │
 │  ,aa "Explain this" │  ,aa  →  │   (submitted)              │
 │  ,ab ,ab ,ab  ,aB   │  ,aB  →  │   1. … 2. … 3. … (one msg) │
 └─────────────────────┘          └────────────────────────────┘
```

## Three ways to send

| Keys (`,` = leader) | Command | What happens |
|---|---|---|
| `<leader>as` | `:[range]RelaySend[!]` | **Draft**: the selection lands in the agent's input; you type the question there. |
| `<leader>aa` | `:[range]RelayAsk[!] [question]` | **Ask**: pick a preset (Explain / Review / Quiz me) or type one; submitted at once. |
| `<leader>ab`, `<leader>aB` | `:[range]RelayAdd[!]`, `:RelayFlush [question]` | **Basket**: collect several selections, send them as one numbered message. |
|  | `:[range]RelaySteer[!] [question]` | Ask, and interrupt a busy Pi turn instead of queueing behind it. |
| `<leader>al` | `:RelayBasket` | Show the basket: a Telescope picker with a code preview (`⏎` open, `C-d` drop, `C-x` clear, `C-s` send), or quickfix without Telescope. `:RelayBasketDrop N`, `:RelayBasketClear`. |
| `<leader>at` | `:RelayTarget` | Pin a session for this tab from every live one. |
| `<leader>ar` | `:RelayReplies` | Show or hide this tab's replies. |
| `<leader>aR` | `:RelayReplyHistory` | Every reply heard, newest first, in a picker (`⏎` open on its own, `C-y` copy the reply). |

In Visual mode the keys send the selection; in Normal mode they send the whole buffer.
Capitals (`<leader>aS`, `<leader>aA`) and `!` force the text inline.

## Reference or text

Whole lines of a clean, saved file on disk go as a location (`src/foo.ts:10-24`), and the
agent reads it itself. The path is relative to the directory the *agent* runs in, and absolute
for a file outside it or when that directory is unknown: with Neovim in `~/proj/web` and Claude
in `~/proj`, `src/foo.ts` goes as `web/src/foo.ts`. Everything else goes inline as a fenced block under its origin:
unsaved edits (`src/foo.ts (unsaved)`), scratch buffers (`[No Name]`), `:help` pages
(`help:lsp.txt`), terminal output, and a charwise or blockwise selection that cuts through
its lines, which a line range could not express (sent exactly as selected).

## Which session

| Agent | Reached through | Needs |
|---|---|---|
| Claude Code | tmux: bracketed `paste-buffer`, then `Enter` to submit | Claude running in any pane of your tmux server |
| Claude Code | `chansend` into a Neovim `:terminal` | Claude running in one of this Neovim's terminals |
| Pi | Unix socket served by relay's Pi extension | [the extension](#the-agents-side) loaded; any terminal |

A session matches when its cwd is Neovim's cwd or an ancestor of it. `$HOME` and `/` never
count as ancestors (they would match everything), only as Neovim's own cwd. Claude in one of
this Neovim's terminals always matches when its cwd cannot be read (it is read from `/proc` on
Linux and with `lsof` on macOS). One match is used and pinned to the tab. Several open a picker once. None
is an error that points at `:RelayTarget`, which lists every live session, matching ones
first; when tmux is installed but could not be read, the error says why.

Before pasting, the tmux path checks that the pane still runs Claude, so a pane that has gone
back to a shell is refused rather than typed into. A pane you scrolled up in (tmux's copy mode)
is brought back to the bottom first, since copy mode would swallow the message's Enter. When a session has gone away, the tab's pin
is dropped and the next send picks again. A Pi session that takes the request but does not
answer within `timeout_ms` is reported as *unconfirmed*: the message may have arrived, so look
before sending again (a basket flush keeps its items in that case).

## Replies

When a turn you started from Neovim finishes, its answer opens in a markdown split on the
right of that tab, without taking the cursor: your question quoted, then the answer. The
view belongs to the tab's pinned session, so it also follows turns you type in the agent
itself, and it stays on the newest answer unless you have scrolled up to read an older one.
In the view, `q` closes it, `y` copies the answer under the cursor, and `]]` / `[[` move
between answers. With `replies.auto_open = false` you get a notification instead
(`<leader>ar` to read). With `replies.layout = "float"` the view is a float instead; an answer
for a tab in the background opens its float when you enter that tab.

Answers arrive as files: each agent writes one per finished turn into the private registry
directory, and Neovim watches it ([`docs/replies.md`](docs/replies.md)). relay's Pi extension and
its Claude Code plugin write them; see [The agent's side](#the-agents-side). Nothing is
written unless a Neovim is listening; each session keeps its newest 20, and Neovim deletes
answers older than `replies.keep_days` when it starts.

## Pickers

With [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) installed the pickers
are Telescope's: the session picker previews each session's live screen and its last answer,
the question picker is a small dropdown where typing narrows the presets and `⏎` sends what
you typed when nothing matches (`M-⏎` always sends the typed text), and the basket shows each
item's code. Without Telescope they fall back to `vim.ui.select` and quickfix. The choice is
made when the first picker opens, so a lazy-loaded Telescope is picked up, and relay never
loads it itself.

## Setup

Requires Neovim 0.10 or later, on Linux or macOS. tmux (3.2 or later) is needed only to reach Claude in a
tmux pane.

```lua
-- lazy.nvim
{
  "peterstorm/relay.nvim",
  main = "relay",
  event = "VeryLazy",
  opts = {
    -- defaults:
    -- keymaps = true, prefix = "<leader>a",
    -- questions = { "Explain this", "Review this for bugs and design issues", "Quiz me on this" },
    -- claude_commands = { "claude", ".claude-wrapped" },
    -- submit_delay_ms = 120, timeout_ms = 3000,
    -- replies = { enabled = true, auto_open = true, layout = "right", -- or "below", "float"
    --             width = 0.4, height = 0.35, keep_days = 7 },
    -- ui = { picker = "auto" }, -- "telescope" or "native"
  },
}
```

An option relay does not know, or a value it cannot use, is named in one warning, and its default
is used.

`:checkhealth relay` reports what is reachable.

### The agent's side

Sending to Claude Code needs nothing more. The rest needs relay's half in the agent, which this
repository holds in [`agent/`](agent):

| For | Install |
|---|---|
| Claude Code's answers in Neovim | in Claude Code: `/plugin install nvim-relay --marketplace peterstorm/relay.nvim` |
| sending to Pi, and Pi's answers | `pi install git:github.com/peterstorm/relay.nvim` |

On a Claude Code older than 2.1.275, run `claude plugin marketplace add peterstorm/relay.nvim`, then
`claude plugin install nvim-relay@relay-nvim`. Its hook runs on [Bun](https://bun.sh), or on Node
22.18 or later, whichever is on `PATH`; without either, Claude Code shows an error that says so and
goes on. It starts nothing outside tmux and Neovim terminals. A session that is already running
picks the plugin up when you restart it; Pi also with `/reload`.

Statusline: `require("relay").status()` returns `"relay 3"` while the basket holds three items.

## For other plugins

```lua
local relay = require("relay")
relay.send(items, { delivery = "submit", question = "Review these" }, function(result) end)
-- items are relay.Item: { kind = "ref", path, range?, note? } | { kind = "text", origin, lang, text, range?, note? }
-- note is one line sent under the item's location: what you know about the lines and the file does not say
-- a ref's path is absolute, or relative to Neovim's directory; the message names it for the agent's
-- build them from a buffer with require("relay.shell.snapshot") + require("relay.core.item").from_snapshot
-- the callback runs exactly once: { ok = true }, or { ok = false, error = { kind = ... } } with the
-- kinds in lua/relay/core/result.lua (cancelled when the person dismissed the target picker)
```

A plugin whose buffers mean more than their text, such as a review of a commit that is not checked
out, sets a **source**. relay asks it on every send and basket add from any buffer, by key, command
or Lua, and sends what it answers in place of its own item:

```lua
relay.set_source("my-review", function(snap) -- relay.Snapshot: buf, range (nil: the whole buffer), text, …
  local file = my_file(snap.buf)
  if not file then return nil end                           -- not my buffer: relay goes on as usual
  if not file.diff then return nil, "the diff is not loaded" end -- mine, but nothing to send: relay says why
  return { kind = "text", origin = file.name, lang = "diff", text = file.diff, range = snap.range, note = "PR #7" }
end)
```

The source answers at once, since the key was just pressed. An error in it, or an item relay cannot
send, sends nothing and says so. Setting the name again replaces the source, `nil` removes it, and
`setup()` leaves it alone. `:checkhealth relay` lists the plugins that set one.

## Design and tests

- Design: [`docs/plans/2026-12-08-relay-design.md`](docs/plans/2026-12-08-relay-design.md).
- Replies and pickers: [`docs/plans/2026-12-08-relay-replies-and-pickers-design.md`](docs/plans/2026-12-08-relay-replies-and-pickers-design.md).
- Pi wire protocol: [`docs/protocol.md`](docs/protocol.md). Reply files: [`docs/replies.md`](docs/replies.md).
- `lua/relay/core/` is pure (items, payloads, rendering, basket, discovery, protocol).
  `lua/relay/app.lua` orchestrates through ports; `lua/relay/shell/` is the I/O behind them,
  and `lua/relay/init.lua` wires the real ports to commands and keymaps.
- `agent/` is the agent's side, in TypeScript: `protocol.ts` and `replies.ts` are pure, `server.ts` and
  `reply-store.ts` do the I/O, `pi.ts` and `claude.ts` are the two entries. `bun install`, then
  `bun run typecheck` and `bun run test`.
- `nvim -l tests/run.lua [filter]` runs the Lua side, with no dependencies: unit tests, seeded
  property checks, the orchestrator against fake ports, and integration tests against a
  private tmux server, a real `:terminal`, a real Unix socket and a real reply directory.
  `[filter]` matches test names. Set `RELAY_SEED` to vary the property inputs. The runner
  ignores plugins installed on the machine; the Telescope specs run when `tests/deps/` (or
  `$RELAY_TEST_RTP`) holds telescope.nvim and plenary.nvim, and skip otherwise. CI
  (`.github/workflows/test.yml`) installs pinned copies and runs everything on Linux with
  Neovim 0.10, stable and nightly, and on macOS with stable.
- With `bun` on `PATH` it also drives the agent's side for real: Pi's socket server, and Pi's and
  Claude Code's reply writers into this plugin's reply reader (`RELAY_REQUIRE_BUN=1` makes a missing
  `bun` an error). Both sides check themselves against the same fixtures,
  `tests/fixtures/protocol-v1.json` and `tests/fixtures/replies-v1.json`.

## Licence

[MIT](LICENSE)
