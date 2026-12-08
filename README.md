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

In Visual mode the keys send the selection (charwise and blockwise are exact); in Normal mode
they send the whole buffer. Capitals (`<leader>aS`, `<leader>aA`) and `!` force the text inline.

## Reference or text

A clean, saved file on disk goes as a location (`src/foo.ts:10-24`), and the agent reads it
itself. Everything else goes inline as a fenced block under its origin: unsaved edits
(`src/foo.ts (unsaved)`), scratch buffers (`[No Name]`), `:help` pages (`help:lsp.txt`),
terminal output.

## Which session

| Agent | Reached through | Needs |
|---|---|---|
| Claude Code | tmux: bracketed `paste-buffer`, then `Enter` to submit | Claude running in any pane of your tmux server |
| Claude Code | `chansend` into a Neovim `:terminal` | Claude running in one of this Neovim's terminals |
| Pi | Unix socket served by the `nvim-relay` Pi extension | the extension loaded; any terminal |

A session matches when its cwd is Neovim's cwd or an ancestor of it (never `$HOME` or `/`).
One match is used and pinned to the tab. Several open a picker once. None is an error that
points at `:RelayTarget`, which lists every live session, matching ones first. Before pasting,
the tmux path checks that the pane still runs Claude, so a pane that has gone back to a shell
is refused rather than typed into.

## Setup

```lua
-- lazy.nvim
{
  dir = "~/dev/nvim-plugins/relay.nvim",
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

For Pi, load the extension at `~/.dotfiles/pi/extensions/nvim-relay` (it is in
`~/.pi/agent/extensions` there). `:checkhealth relay` reports what is reachable.

Statusline: `require("relay").status()` returns `"relay 3"` while the basket holds three items.

## For other plugins

```lua
local relay = require("relay")
relay.send(items, { delivery = "submit", question = "Review these" }, function(result) end)
-- items are relay.Item: { kind = "ref", path, range? } | { kind = "text", origin, lang, text, range? }
-- build them from a buffer with require("relay.shell.snapshot") + require("relay.core.item").from_snapshot
```

## Design and tests

- Design: [`docs/plans/2026-12-08-relay-design.md`](docs/plans/2026-12-08-relay-design.md).
- Pi wire protocol: [`docs/protocol.md`](docs/protocol.md).
- `lua/relay/core/` is pure (items, payloads, rendering, basket, discovery, protocol);
  `lua/relay/shell/` does the I/O.
- `nvim -l tests/run.lua [filter]` runs everything, with no dependencies: unit tests, seeded
  property checks, and integration tests against a private tmux server and a real Unix socket.
  Set `RELAY_SEED` to vary the property inputs.
