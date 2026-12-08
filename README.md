# relay.nvim

Ship code from Neovim into an agent session that is **already running**, either Claude Code or
Pi, for reading code, reviewing it, and studying. The agent keeps its own terminal; Neovim
only sends.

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
| `<leader>al` | `:RelayBasket` | Show the basket in quickfix. `:RelayBasketDrop N`, `:RelayBasketClear`. |
| `<leader>at` | `:RelayTarget` | Pin a session for this tab from every live one. |

In Visual mode the keys send the selection; in Normal mode they send the whole buffer.
Capitals (`<leader>aS`, `<leader>aA`) and `!` force the text inline.

## Reference or text

Whole lines of a clean, saved file on disk go as a location (`src/foo.ts:10-24`), and the
agent reads it itself. Everything else goes inline as a fenced block under its origin:
unsaved edits (`src/foo.ts (unsaved)`), scratch buffers (`[No Name]`), `:help` pages
(`help:lsp.txt`), terminal output, and a charwise or blockwise selection that cuts through
its lines, which a line range could not express (sent exactly as selected).

## Which session

| Agent | Reached through | Needs |
|---|---|---|
| Claude Code | tmux: bracketed `paste-buffer`, then `Enter` to submit | Claude running in any pane of your tmux server |
| Claude Code | `chansend` into a Neovim `:terminal` | Claude running in one of this Neovim's terminals |
| Pi | Unix socket served by the `nvim-relay` Pi extension | the extension loaded; any terminal |

A session matches when its cwd is Neovim's cwd or an ancestor of it. `$HOME` and `/` never
count as ancestors (they would match everything), only as Neovim's own cwd. Claude in one of
this Neovim's terminals always matches when its cwd cannot be read (it is read from `/proc` on
Linux and with `lsof` on macOS). One match is used and pinned to the tab. Several open a picker once. None
is an error that points at `:RelayTarget`, which lists every live session, matching ones
first; when tmux is installed but could not be read, the error says why.

Before pasting, the tmux path checks that the pane still runs Claude, so a pane that has gone
back to a shell is refused rather than typed into. When a session has gone away, the tab's pin
is dropped and the next send picks again. A Pi session that takes the request but does not
answer within `timeout_ms` is reported as *unconfirmed*: the message may have arrived, so look
before sending again (a basket flush keeps its items in that case).

## Setup

Requires Neovim 0.10 or later, on Linux or macOS. tmux is needed only to reach Claude in a
tmux pane; Pi needs the extension below.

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
  },
}
```

For Pi, the extension lives in the dotfiles at `pi/extensions/nvim-relay`. Pi loads it on its
own, because `~/.pi/agent/extensions` is a symlink to `~/.dotfiles/pi/extensions`; on another
setup, copy or link that directory into `~/.pi/agent/extensions`. A running Pi needs `/reload`
to pick it up. `:checkhealth relay` reports what is reachable.

Statusline: `require("relay").status()` returns `"relay 3"` while the basket holds three items.

## For other plugins

```lua
local relay = require("relay")
relay.send(items, { delivery = "submit", question = "Review these" }, function(result) end)
-- items are relay.Item: { kind = "ref", path, range? } | { kind = "text", origin, lang, text, range? }
-- build them from a buffer with require("relay.shell.snapshot") + require("relay.core.item").from_snapshot
-- the callback runs exactly once: { ok = true }, or { ok = false, error = { kind = ... } } with the
-- kinds in lua/relay/core/result.lua (cancelled when the person dismissed the target picker)
```

## Design and tests

- Design: [`docs/plans/2026-12-08-relay-design.md`](docs/plans/2026-12-08-relay-design.md).
- Pi wire protocol: [`docs/protocol.md`](docs/protocol.md).
- `lua/relay/core/` is pure (items, payloads, rendering, basket, discovery, protocol).
  `lua/relay/app.lua` orchestrates through ports; `lua/relay/shell/` is the I/O behind them,
  and `lua/relay/init.lua` wires the real ports to commands and keymaps.
- `nvim -l tests/run.lua [filter]` runs everything, with no dependencies: unit tests, seeded
  property checks, the orchestrator against fake ports, and integration tests against a
  private tmux server, a real `:terminal` and a real Unix socket. Set `RELAY_SEED` to vary the
  property inputs. CI (`.github/workflows/test.yml`) runs it on Linux with Neovim 0.10,
  stable and nightly, and on macOS with stable.
- `RELAY_PI_EXTENSION=~/.dotfiles/pi/extensions/nvim-relay nvim -l tests/run.lua conformance`
  also drives the real Pi extension server (needs `bun`). Both sides check themselves against
  the same wire fixtures, `tests/fixtures/protocol-v1.json`.
