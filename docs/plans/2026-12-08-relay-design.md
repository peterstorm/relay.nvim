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
| Reference or text | **Auto.** Whole lines of a clean, saved, on-disk file are sent as a location (`src/foo.ts:10-24`); anything else (unsaved edits, scratch, `:help`, terminal, a charwise or blockwise selection cutting through its lines) is sent as a fenced block under an origin header. A bang (`!`) or the capital key forces text. |
| Busy agent | Pi queues as `followUp`; `steer` only on explicit request (`:RelaySteer`). Claude queues on its own. |
| Claude transport | tmux paste (bracketed, verified target) now; a Neovim `:terminal` running Claude is reached with `chansend`. The Claude IDE WebSocket protocol is a later phase, for diffs in Neovim. |
| Pi transport | A Pi extension (`~/.dotfiles/pi/extensions/nvim-relay`) serving a per-process Unix socket. Pi is reachable from any terminal, not only tmux. |
| Several matching sessions | Pinned per tab page; a picker on the first send when more than one matches; `:RelayTarget` re-picks from every live session. |
| Packaging | Standalone plugin. A plugin with buffers of its own (lookout.nvim's reviews) sets a *source* for them; relay knows nothing about reviews. |

## Ubiquitous language

- **Item** — one thing sent: a *ref* (location the agent reads itself) or a *text* (the content inline).
- **Note** — one line about an item, sent under its location: what neither the file nor the text says.
- **Source** — another plugin's answer to "what does this buffer send?": an item, a reason nothing can be sent, or nothing when the buffer is not its own.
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
│   ├── config.lua        setup()'s options → Config, and a line for each it cannot use
│   ├── item.lua          Snapshot → Result<Item>   (the ref-or-text rule); an item's name for a reader's directory
│   ├── payload.lua       items + options → Result<Payload>  (non-empty)
│   ├── render.lua        Payload + the agent's directory → message string
│   ├── basket.lua        immutable basket operations (idempotent add)
│   ├── discover.lua      Probe → Ranking {matching, others}; resolve(pinned, ranking) → Resolution
│   └── protocol.lua      Pi wire format: build a request (size-checked), parse a response
├── shell/                I/O
│   ├── snapshot.lua      buffer + selection → Snapshot
│   ├── sources.lua       the other plugins' sources: Snapshot → Result<Item>, or nil when none knows the buffer
│   ├── probe.lua         tmux list-panes, registry files, terminal buffers → Probe
│   ├── tmux.lua          adapter: verify pane, load-buffer, leave any tmux mode, paste-buffer -p, Enter
│   ├── nvim_term.lua     adapter: bracketed paste via chansend
│   ├── pi_socket.lua     adapter: one NDJSON request per connection
│   ├── id.lua            ids unique to this Neovim (request ids, paste buffers)
│   └── ui.lua            picker, question input, basket quickfix
├── app.lua               the orchestrator: send, modes, basket state, pin policy — every
│                         effect through a Ports table, so it is tested with fakes
└── init.lua              config, commands, keymaps; wires the real ports into app
```

Every adapter has one signature, `deliver(target, payload, text, config, cb)`, and the
orchestrator picks it from a table keyed by `target.transport`; adding a transport is adding
an adapter and its entry.

## Data flow

```
selection ─snapshot→ Snapshot ─sources, else item.from_snapshot→ Item ─┬─ basket.add (basket mode)
                                                                        └─ payload.new → Payload
probe → discover.rank → discover.resolve(pin) ─→ use | pick (ui) | none (error)
Payload + target.cwd ─render→ text
payload + text + target → adapters[transport].deliver → Result → notify and the caller;
sent items leave the basket only on ok
```

## Message format (agent-neutral)

````
Review this for bugs and design issues

1. src/foo.ts:10-24

2. [No Name]:1-4
```lua
local x = 1
```
````

Refs stack line by line; a text block, or a ref with a note under it, gets a blank line on either
side.

Items hold absolute paths; the message names a file relative to the target's cwd, and by its
absolute path outside it or when the cwd is unknown. A target may sit in an ancestor of Neovim's
cwd, or, pinned by hand, in another worktree, where a path relative to Neovim would name another
file.

An item from another plugin is parsed once, at the edge (`item.parse`): relative paths are read from
Neovim's cwd, and a malformed one is an error for the person to see, never a half-rendered message.
A source is asked synchronously. It speaks for the press that just happened, in the tab it happened
in; an answer that came later could reach the session of another tab. When it fails nothing is sent,
because relay's own item would leave out what the plugin had to say (whose words a quote is, which
commit the lines are from).

One item is not numbered. A text item's fence grows past the longest backtick run in its
content, so content containing fences cannot break out. A draft ends in a newline so you type
the question on a fresh line.

## Pi socket protocol (v1)

- Directory: `$XDG_RUNTIME_DIR/relay` (fallback `${TMPDIR}/relay-<uid>`), mode `0700`.
- Per Pi process: `pi-<pid>.sock` (mode `0600`) and `pi-<pid>.json`:
  `{"v":1,"agent":"pi","pid":123,"cwd":"/abs","socket":"/abs/pi-123.sock","label":"…","tmuxPane":"%3"}`.
- One request per connection, one line of JSON, the encoded line at most 1 MiB:
  `{"v":1,"id":"<unique>","delivery":"draft"|"submit","urgency":"followUp"|"steer","text":"…"}`.
- One response line: `{"v":1,"id":"…","ok":true}` or
  `{"v":1,"id":"…"|null,"ok":false,"error":{"kind":"malformed"|"too-large"|"delivery-failed","message":"…"}}`.
- Delivery: `draft` → `ui.pasteToEditor`; `submit` while idle → `sendUserMessage(text)`;
  `submit` while streaming → `sendUserMessage(text, {deliverAs: urgency})`.
- Idempotency: the server remembers the last 64 successful responses by `id`; a repeated id returns the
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
- A target *matches* when its cwd equals Neovim's cwd or is an ancestor of it. `$HOME` and `/`
  never count as ancestors (they would match everything), only as an exact cwd. A Neovim
  terminal whose cwd cannot be read (from `/proc` on Linux, `lsof` on macOS) counts as an ancestor match.
  Ranking: exact cwd, then same tmux window as Neovim, then discovery order.
- tmux that is absent (no binary, no server) is an empty source. tmux that is present but
  fails is carried in the probe and named in the `no_target` error.
- Resolution: a pinned target that is still live wins; else one match is used and pinned; more
  than one opens a picker; none is an error pointing at `:RelayTarget`, which lists every live
  target, matching ones first.

## Error handling

Every adapter calls back with a `Result`, exactly once. Errors are a closed set of kinds; the
`relay.Error` alias in `lua/relay/core/result.lua` is the source of truth, and
`result.describe` has one line for each. `app.lua` turns each into one `vim.notify` (except
`cancelled`, the person's own choice) and hands it to the caller's `on_done`.

- `target_gone` is only for a session that is certainly gone: the pane no longer runs Claude,
  tmux says the pane or server does not exist, the terminal job ended, or the Pi socket is
  missing or refuses connections. It clears the tab's pin. Any other failure is
  `transport_failed` and keeps the pin.
- The tmux adapter re-reads the pane's command before pasting and refuses rather than pasting
  into whatever replaced Claude.
- A pane in a tmux mode (copy mode, once you scroll up) hands keys to the mode, so Enter would be
  lost, and shows tmux the mode's screen, which never asked for bracketed pastes, so every line
  would submit on its own. The adapter leaves the mode in the same tmux call as the paste, and
  again as the Enter.
- `unconfirmed` is a Pi request that was written but never answered: it may have been
  delivered, so relay says so instead of calling it a failure, and a flush keeps its items.

## Testing

- Core: unit tests under `nvim -l tests/run.lua`, including generated-input property checks for
  render (fences never break) and basket (add is idempotent, operations never mutate).
- Orchestrator: `app.lua` against fake ports (target choice, the caller's callback, pin
  clearing, which items leave the basket).
- Shell: integration tests against a private tmux server (`tmux -L`), a real `:terminal`, and
  an in-process Unix socket server.
- Pi extension: bun tests for the pure protocol and for the real socket server with a fake
  delivery port.
- The wire contract: both sides check themselves against `tests/fixtures/protocol-v1.json`
  (copied byte for byte into the extension), and an opt-in conformance spec drives the real
  extension server from Lua.
- Live: Claude and Pi panes in tmux receiving a draft, captured with `capture-pane`.

## Later

- Claude IDE protocol: Neovim as an IDE MCP server (lock file in `~/.claude/ide/`), `at_mentioned`
  for references and `openDiff` so Claude's edits are reviewed in Neovim.
- The review plugin: annotated basket items (a note per item) built on `relay.basket`.
