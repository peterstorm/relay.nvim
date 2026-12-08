# relay replies, v1

How an agent's answer gets back into Neovim. The writers are the Pi extension
(`~/.dotfiles/pi/extensions/nvim-relay/replies.ts`) and a Claude Code hook
(`~/.dotfiles/claude/global/hooks/nvim-relay-reply.ts`). The reader is relay.nvim
(`lua/relay/core/reply.lua`, `lua/relay/shell/replies.lua`). Change all three together, and
bump `v` for any incompatible change. Every side tests itself against
`tests/fixtures/replies-v1.json`, which the dotfiles keep a byte-identical copy of.

## Where

Replies live in the same directory as the Pi registrations (see [protocol.md](protocol.md)):
`$XDG_RUNTIME_DIR/relay`, or `$TMPDIR/relay-<uid>`. That directory is `0700` and owned by the
user. Every file below is written to a dot-prefixed temporary name in the same directory, then
renamed, so a reader never sees half a file.

## Listener

A Neovim that shows replies registers as `nvim-<pid>.json`, and removes it when it exits:

```json
{"v":1,"agent":"nvim","pid":4242,"cwd":"/home/u/proj","servername":"/run/user/1000/nvim.4242.0"}
```

A writer writes a reply only when at least one listener's `pid` is alive (`kill(pid, 0)`). With
no Neovim listening, nothing is written.

## Reply

One file per finished turn: `replies/<session>.<at>.<nonce>.json`.

- `<session>` is `pi-<pid>`, or `claude-<session_id>` (characters `[A-Za-z0-9_-]`, at most 128).
- `<at>` is the turn's end in milliseconds since the epoch, 13 digits.
- `<nonce>` is 1–16 characters of `[a-z0-9]`.

The file name is the reply's identity: a reader handles each name once.

```json
{"v":1,"agent":"pi","session":"pi-2036448","at":1765190000000,"cwd":"/home/u/proj",
 "socket":"/run/user/1000/relay/pi-2036448.sock","tmuxPane":"%3",
 "prompt":"Explain this\n\nsrc/a.ts:1-20","text":"The function …"}
```

| Field | Type | Rule |
|---|---|---|
| `v` | `1` | |
| `agent` | `"pi"` \| `"claude"` | |
| `session` | string | as in the file name |
| `at` | integer | milliseconds since the epoch, exactly 13 digits (10^12 ≤ `at` < 10^13): the `<at>` of the file name |
| `cwd` | string | absolute path |
| `text` | string | the final assistant text; not blank; at most 262144 bytes (UTF-8) |
| `prompt` | string? | the user message that started the turn; at most 16384 bytes |
| `socket` | string | **required for `pi`**, absent for `claude`: the session's socket, absolute |
| `tmuxPane` | string? | `%N`: the agent's `$TMUX_PANE` |
| `nvim` | string? | Claude only: `$NVIM`, set when Claude runs in a Neovim terminal |
| `pids` | integer[]? | Claude only: the hook's process ancestry, at most 16 entries |
| `aborted` | boolean? | the turn was interrupted (Escape) |
| `truncated` | boolean? | `text` or `prompt` was cut to its limit, on a character boundary |

A reader drops a file that does not satisfy this table, and counts it for `:checkhealth`.

## Which tab shows it

A Neovim tab is pinned to one target (see the README). A reply belongs to the tab when:

| Tab's target | Reply |
|---|---|
| Pi session, socket `S` | `agent = "pi"` and `socket = S` |
| Claude in tmux pane `P` | `agent = "claude"`, `tmuxPane = P` and no `nvim` |
| Claude in this Neovim's terminal `B` | `agent = "claude"`, `nvim` is this Neovim's `servername`, and one of `pids` is in `B`'s job process tree |

## Retention

- A writer keeps the newest 20 replies for its own session and deletes older ones. It never
  touches another session's files.
- Neovim deletes replies older than `replies.keep_days` (7 by default) when it starts.
