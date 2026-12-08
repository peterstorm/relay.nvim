# relay ⇄ Pi socket protocol, v1

The contract between relay.nvim (`lua/relay/core/protocol.lua`, `lua/relay/shell/pi_socket.lua`)
and the Pi extension (`~/.dotfiles/pi/extensions/nvim-relay/protocol.ts`, `server.ts`). Change
both sides together and bump `v` for any incompatible change.

## Discovery

- Directory: `$XDG_RUNTIME_DIR/relay`, or `$TMPDIR/relay-<uid>` (`/tmp/relay-<uid>` without
  `TMPDIR`) when `XDG_RUNTIME_DIR` is unset or empty. Created with mode `0700`; the extension
  refuses to serve if it is not owned by the user or is reachable by group/other.
- Per Pi process, `pi-<pid>.sock` (mode `0600`) and `pi-<pid>.json` (mode `0600`, written
  atomically by rename):

```json
{"v":1,"agent":"pi","pid":2036448,"cwd":"/home/u/proj","socket":"/run/user/1000/relay/pi-2036448.sock","label":"auth work","tmuxPane":"%3"}
```

`label` (the session's `/name`) and `tmuxPane` (`%N`) are optional. Neovim drops a
registration whose `pid` is not alive, and anything that does not parse.

Only interactive TUI sessions register. Both files are removed on `session_shutdown`; the
JSON is rewritten when the session is renamed.

## Exchange

One request per connection. The client writes one line and reads one line; the server ends
the connection after answering.

Request (one UTF-8 line; the encoded line without its newline is at most 1 MiB):

```json
{"v":1,"id":"4242-918273645-1","delivery":"draft","urgency":"followUp","text":"src/a.ts:10-24\n"}
```

| Field | Values |
|---|---|
| `id` | 1–200 characters, unique per request (relay uses `<nvim pid>-<hrtime>-<counter>`) |
| `delivery` | `draft`: paste into the editor. `submit`: send as a user message. |
| `urgency` | `followUp` or `steer`: how a submit queues behind a running turn |
| `text` | non-blank; the rendered message |

Response:

```json
{"v":1,"id":"4242-918273645-1","ok":true}
{"v":1,"id":"4242-918273645-1","ok":false,"error":{"kind":"malformed","message":"delivery must be draft or submit"}}
```

`error.kind` is one of `malformed`, `too-large`, `delivery-failed`. `id` is `null` when the
request did not get far enough to name one.

## Delivery

| delivery | session idle | session streaming |
|---|---|---|
| `draft` | `ctx.ui.pasteToEditor(text)` | same |
| `submit` | `pi.sendUserMessage(text)` (starts a turn) | `pi.sendUserMessage(text, { deliverAs: urgency })` |

After a paste the extension sets a footer status for a few seconds. That status also triggers
the render the paste needs to become visible.

## Idempotency

The server keeps the last 64 *successful* responses by `id`. A request whose `id` was already
delivered gets the stored response again, and nothing is delivered twice. A refusal is not
remembered: nothing was delivered, so a retry with the same `id` is tried afresh. relay.nvim
does not retry on its own; the cache is there so that a retry, whoever sends it, is safe.

## Limits and timeouts

- A request line over 1 MiB is refused with `too-large` as soon as the limit is crossed.
  The limit is on the encoded line, so JSON escaping counts; relay.nvim measures the line
  itself and refuses before connecting.
- The server drops a connection that stays idle for 5 s.
- relay.nvim waits `timeout_ms` (default 3000). Not connected and written by then:
  `transport_failed`. Written but unanswered: `unconfirmed`, since the session may have
  delivered it.
- A missing socket file (`ENOENT`) or a refused connection (`ECONNREFUSED`) means the session
  is gone: `target_gone`, and the tab's pin is cleared. Any other connect error (`EACCES`, …)
  is `transport_failed`.

## Fixtures

`tests/fixtures/protocol-v1.json` holds request, malformed-request and response lines with
what each side must make of them. The extension keeps a byte-identical copy in
`pi/extensions/nvim-relay/fixtures/` and tests its parser and encoder against it; relay.nvim
tests its builder and parser against the original. Change the fixture, both copies and both
sides together.
