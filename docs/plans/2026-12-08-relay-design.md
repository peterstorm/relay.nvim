# relay.nvim — design

Date: 2026-12-08. Status: settled in a brainstorm; implemented in the same session.

## Purpose

Ship code (or any buffer text) from Neovim into an agent session that is **already running**
— Claude Code or Pi — for reading code, reviewing it, and studying. The agent keeps its own
terminal; Neovim only delivers.

## Settled decisions

| Question | Decision |
|---|---|
| What happens on send | Three modes on separate keys: **draft** (fill the agent's input, you finish typing), **ask** (pick or type a question in Neovim, submit at once), **basket** (collect several selections, flush them as one message). |
| Reference or text | **Auto.** A clean, saved, on-disk file is sent as a location (`src/foo.ts:10-24`); anything else (unsaved edits, scratch, `:help`, terminal) is sent as a fenced block under an origin header. A bang (`!`) or the capital key forces text. |
| Busy agent | Pi queues as `followUp`; `steer` only on explicit request (`:RelaySteer`). Claude queues on its own. |
| Claude transport | tmux paste (bracketed, verified target) now; a Neovim `:terminal` running Claude is reached with `chansend`. The Claude IDE WebSocket protocol is a later phase, for diffs in Neovim. |
| Pi transport | A Pi extension (`~/.dotfiles/pi/extensions/nvim-relay`) serving a per-process Unix socket. Pi is reachable from any terminal, not only tmux. |
| Several matching sessions | Pinned per tab page; a picker on the first send when more than one matches; `:RelayTarget` re-picks from every live session. |
| Packaging | Standalone plugin. The planned review plugin depends on it and adds annotation; relay knows nothing about reviews. |

## Ubiquitous language

- **Item** — one thing sent: a *ref* (location the agent reads itself) or a *text* (the content inline).
- **Payload** — a non-empty list of items, an optional question, a *delivery* (`draft` | `submit`) and an *urgency* (`followUp` | `steer`).
- **Basket** — items collected for one later payload.
- **Target** — a live agent session and the transport that reaches it (`tmux`, `nvim-term`, `pi-socket`).
- **Probe** — a snapshot of the world (tmux panes, Pi registrations, terminal buffers) that discovery reads.
- **Registration** — the JSON file a Pi session writes next to its socket so Neovim can find it.

## Architecture

Functional core, imperative shell. The core never touches `vim.api`, `vim.system` or `vim.uv`;
it takes plain tables and returns plain tables or `Result`s, so it is tested under `nvim -l`
with no editor state.

```
lua/relay/
├── core/                 pure
│   ├── result.lua        ok / err
│   ├── item.lua          Snapshot → Result<Item>   (the ref-or-text rule)
│   ├── payload.lua       items + options → Result<Payload>  (non-empty)
│   ├── render.lua        Payload → message string
│   ├── basket.lua        immutable basket operations (idempotent add)
│   └── discover.lua      Probe → Target[]; resolve(pinned, targets) → Resolution
├── shell/                I/O
│   ├── snapshot.lua      buffer + selection → Snapshot
│   ├── probe.lua         tmux list-panes, registry files, terminal buffers → Probe
│   ├── tmux.lua          adapter: verify pane, load-buffer, paste-buffer -p, Enter
│   ├── nvim_term.lua     adapter: bracketed paste via chansend
│   ├── pi_socket.lua     adapter: one NDJSON request per connection
│   └── ui.lua            picker, question input, basket quickfix
└── init.lua              setup, commands, keymaps, per-tab pin, basket state
```

## Data flow

```
selection ─snapshot→ Snapshot ─item.from_snapshot→ Item ─┬─ basket.add (basket mode)
                                                          └─ payload.new → Payload ─render→ text
probe → discover.targets → discover.resolve(pin) ─→ use | pick (ui) | none (error)
text + target → adapter.deliver → Result → notify; basket cleared only on ok
```

## Message format (agent-neutral)

```
Review this for bugs and design issues

1. src/foo.ts:10-24
2. [No Name]:1-4
```lua
local x = 1
```
```

One item is not numbered. A text item's fence grows past the longest backtick run in its
content, so content containing fences cannot break out. A draft ends in a newline so you type
the question on a fresh line.

## Pi socket protocol (v1)

- Directory: `$XDG_RUNTIME_DIR/relay` (fallback `${TMPDIR}/relay-<uid>`), mode `0700`.
- Per Pi process: `pi-<pid>.sock` (mode `0600`) and `pi-<pid>.json`:
  `{"v":1,"agent":"pi","pid":123,"cwd":"/abs","socket":"/abs/pi-123.sock","label":"…","tmuxPane":"%3"}`.
- One request per connection, one line of JSON, at most 1 MiB:
  `{"v":1,"id":"<unique>","delivery":"draft"|"submit","urgency":"followUp"|"steer","text":"…"}`.
- One response line: `{"v":1,"id":"…","ok":true}` or
  `{"v":1,"id":"…"|null,"ok":false,"error":{"kind":"malformed"|"too-large"|"delivery-failed","message":"…"}}`.
- Delivery: `draft` → `ui.pasteToEditor`; `submit` while idle → `sendUserMessage(text)`;
  `submit` while streaming → `sendUserMessage(text, {deliverAs: urgency})`.
- Idempotency: the server remembers the last 64 responses by `id`; a repeated id returns the
  stored response without delivering again.
- Only TUI sessions register. Registration and socket are removed on `session_shutdown`; Neovim
  ignores registrations whose pid is dead.
- Trust boundary: anyone who can write the socket can prompt the agent. The directory is
  per-user and `0700`; that is the boundary.

## Target discovery and matching

- tmux: `list-panes -a`; a pane is Claude when its current command is in `claude_commands`
  (default `claude`, `.claude-wrapped`).
- nvim-term: terminal buffers whose job process tree contains a Claude command.
- Pi: live registrations.
- A target *matches* when its cwd equals Neovim's cwd or is an ancestor of it — except `$HOME`
  and `/`, which would match everything. Ranking: exact cwd, then same tmux window as Neovim.
- Resolution: a pinned target that is still live wins; else one match is used and pinned; more
  than one opens a picker; none is an error pointing at `:RelayTarget`, which lists every live
  target, matching ones first.

## Error handling

Every adapter calls back with a `Result`. Errors are a closed set of kinds — `no_target`,
`empty_selection`, `empty_basket`, `target_gone`, `transport_failed`, `rejected` — mapped to
one `vim.notify` in `init.lua`. The tmux adapter re-reads the pane's command before pasting and
refuses (`target_gone`) rather than pasting into whatever replaced Claude.

## Testing

- Core: unit tests under `nvim -l tests/run.lua`, including generated-input property checks for
  render (fences never break) and basket (add is idempotent, operations never mutate).
- Shell: integration tests against a private tmux server (`tmux -L`) and an in-process Unix
  socket server.
- Pi extension: bun tests for the pure protocol and for the real socket server with a fake
  delivery port.
- Live: Claude and Pi panes in tmux receiving a draft, captured with `capture-pane`.

## Later

- Claude IDE protocol: Neovim as an IDE MCP server (lock file in `~/.claude/ide/`), `at_mentioned`
  for references and `openDiff` so Claude's edits are reviewed in Neovim.
- The review plugin: annotated basket items (a note per item) built on `relay.basket`.
