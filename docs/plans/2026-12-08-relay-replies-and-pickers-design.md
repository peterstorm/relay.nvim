# relay.nvim: replies back into Neovim, and Telescope pickers

Status: built. "As built" below lists where the build departs from this plan; the reply file
contract is [`docs/replies.md`](../replies.md). Builds on [`2026-12-08-relay-design.md`](2026-12-08-relay-design.md).

## Goals

1. **Replies.** When Claude Code or Pi finishes answering, the answer appears in Neovim next to
   the code it is about, without switching to the agent's pane.
2. **Pickers.** Session, question, basket and reply-history pickers are Telescope pickers with
   previews when Telescope is installed, and stay usable without it.

Not goals (v1): streaming partial answers, tool-call output, editing code from a reply,
replies from sessions relay cannot target (`claude -p` runs, sessions with no tmux pane and no
Neovim terminal).

## Decisions

| Topic | Decision | Why |
|---|---|---|
| Transport for replies | Agents **write reply files** into the existing registry directory; Neovim **watches** it. | One mechanism for both agents and any number of Neovims. Nobody serves a socket for this. The directory is already private (`0700`, owner-checked). |
| Layout | Flat: `<registry>/replies/<session>.<at>.<nonce>.json`, written to a dot-prefixed temp name and then renamed. | A libuv `fs_event` watch is not recursive on Linux, so a flat directory is the one layout that one watch covers on Linux and macOS alike. The rename means a reader never sees half a file. |
| Who writes | Pi: the `nvim-relay` extension. Claude: a Stop hook (plus a UserPromptSubmit hook to capture the prompt). Both live in the dotfiles. | Each sits where the agent exposes its turn end. Same split as sending: the Pi half and the Claude config live in the dotfiles. |
| When to write | Only while a live Neovim **listener** is registered, and only for sessions Neovim can target (Pi in TUI mode; Claude with `$TMUX_PANE` or `$NVIM`). | Keeps the Claude hook a no-op for reclaw's `claude -p` runs and anything else headless. |
| What is a reply | The final assistant text of a turn, plus the prompt that started it, published once the turn has **settled** (Pi `agent_settled`; Claude `Stop`). | A retried or compacted turn is not published twice. Final text only in v1. |
| What Neovim shows | A per-tab reply view (markdown buffer, right split) that **follows the tab's pinned session**. It opens on its own the first time a reply arrives after a relay send from that tab, if `replies.auto_open` is set. | Drafts are finished inside the agent, so relay never sees the final prompt. "Next reply from the session this tab sent to" is the reliable link, not a request id. |
| Rendering | `filetype=markdown`. render-markdown.nvim (already in the dotfiles) styles it. | No renderer of our own. |
| Pickers | A picker port with two backends: `telescope` and `native` (`vim.ui.select`, `vim.ui.input`, quickfix). `ui.picker = "auto"` picks Telescope when it can be required. | `app.lua` already takes `pick_target`, `ask_question` and `show_basket` as ports, so this is a shell change with no core change. |

## Part A: replies

### A1. Reply protocol v1 (`docs/replies.md`, shared fixtures)

**Listener** (`<registry>/nvim-<pid>.json`, written by Neovim when replies are enabled, removed
on `VimLeavePre`):

```json
{"v":1,"agent":"nvim","pid":4242,"cwd":"/home/u/proj","servername":"/run/user/1000/nvim.4242.0"}
```

A writer checks for at least one listener whose pid is alive (`kill(pid, 0)`), the same rule
Neovim already applies to Pi registrations.

**Reply** (`<registry>/replies/<session>.<at>.<nonce>.json`): the full table is in
[`docs/replies.md`](../replies.md). In short:
- `session`: `pi-<pid>`, or `claude-<session_id>`; the file name is the reply's identity.
- `socket`: required for Pi (the tab's pin for a Pi session is its socket).
- `nvim` and `pids`: Claude only. `$NVIM`, and the hook's process ancestry (at most 16), which
  Neovim intersects with the terminal job's process tree.
- `text` at most 256 KiB, `prompt` at most 16 KiB, each cut on a character boundary and marked
  `truncated`.

Retention, decided by the writer: it keeps the newest 20 files for its session and deletes the
rest. Neovim deletes files older than 7 days when it starts.

Records are parsed into a closed `relay.Reply` type in `core/reply.lua`; a file that does not
parse is skipped and counted for `:checkhealth`. Fixtures go in
`tests/fixtures/replies-v1.json`, with a byte-identical copy in the dotfiles. This works the
same way as `protocol-v1.json`.

### A2. Pi publisher (dotfiles `pi/extensions/nvim-relay`)

- `agent_end`: keep the last assistant message's text blocks and the last user message's text
  from `event.messages`. These go in a "pending reply" field in the `serving` state.
- `agent_settled`: if a reply is pending and a listener is live, write it, with
  `aborted: event.aborted`. Then clear the pending field.
- The pure parts go in a new `replies.ts`:
  - `replyText(messages)`
  - `replyRecord(…)`
  - `retain(files, keep)`, which decides which files to prune
  - `listenerAlive(records, isAlive)`

  The I/O (directory listing, atomic write, unlink) goes in `index.ts` behind a small port, as
  `server.ts` does.
- Tests:
  - the pure functions, with property checks: retention keeps the newest N, never deletes
    another session's files, and is idempotent
  - the fixtures
  - the lifecycle: settle without a listener writes nothing; an aborted run is marked; a
    retried run is published once

### A3. Claude publisher (dotfiles `claude/hooks/nvim-relay-reply.ts`, run by `bun`)

- One script handles two events, chosen by `hook_event_name`:
  - `UserPromptSubmit`: write `<registry>/claude-<session_id>.prompt` (the prompt, capped).
  - `Stop`:
    - Exit 0 at once when `stop_hook_active` is true, or when there is neither `$TMUX_PANE`
      nor `$NVIM`, or when no listener is live.
    - Otherwise take `last_assistant_message`. When the field is absent, take the last
      assistant text from `transcript_path`, a JSONL file whose format is internal; this
      fallback is tested against a recorded sample.
    - Pair the text with the saved prompt, then write the reply.
- The hook must **never fail a turn**: every error goes to stderr, and the exit code is 0.
  Latency budget: under 100 ms (bun starts in about 20 ms; the guard exits before any file I/O).
- Wiring: add `hooks.UserPromptSubmit` and `hooks.Stop` entries to `managedSettings` in
  `roles/home-manager/core-apps/claude/default.nix`. Before relying on it, confirm how the
  deep-merge treats hook arrays; it must not overwrite runtime-written hooks.
- Tests (`bun test`):
  - the guard matrix
  - prompt pairing
  - the transcript fallback
  - capping
  - the never-fail property: arbitrary stdin gives exit 0

### A4. Neovim side (relay.nvim)

- `shell/replies.lua`:
  - `listen()` writes the listener file and starts `vim.uv.new_fs_event` on `replies/`.
  - `scan()` reads new files; it runs on each event and also on `FocusGained`, as a safety net
    for missed events and for the time before the directory exists.
  - `stop()` runs on `VimLeavePre`.
- `core/reply.lua` (pure):
  - `parse(decoded)` produces a `relay.Reply`.
  - `belongs(reply, target, servername)` matches on the target's transport:
    - `pi-socket`: `session == "pi-"..pid`
    - `tmux`: `tmuxPane == pane`
    - `nvim-term`: `nvim == servername`, and the agent's pid is in the terminal job's process
      tree
  - `newer(reply, since)` compares timestamps.
- `app.lua`:
  - a successful `send` from tab T to target X **arms** T with `{ target = X, since = now }`
  - an arriving reply that `belongs` to T's pinned target is appended to T's reply view
  - if T is armed, the reply is newer than `since`, and `auto_open` is set, the view opens;
    otherwise a notification says "claude replied · ,ar"

  The new ports are `replies.subscribe` and `view.show(tab, reply)`; `app.lua` stays I/O-free.
- **Reply view** (`shell/reply_view.lua`): one scratch buffer per tab, `relay://replies/<tab>`,
  `buftype=nofile`, `filetype=markdown`, opened as a right vsplit (`replies.layout = "right" |
  "below" | "float"`).
  - Each reply is a section: `## <agent · label> · <time>`, then the prompt as a quote, then
    the text. New replies go at the bottom.
  - Keys inside the view:
    - `q`: close
    - `y`: yank the reply under the cursor
    - `gf` / `gF`: open `path:line` references (native)
    - `,aa` on a Visual selection: ask a follow-up; the selection goes as a text item to the
      same session
- Commands and keys:
  - `:RelayReplies` / `,ar`: toggle the view
  - `:RelayReplyHistory` / `,aR`: reply history picker over every reply whose cwd matches
- Config:

  ```lua
  replies = { enabled = true, auto_open = true, layout = "right", keep_days = 7 }
  ```

- `:checkhealth relay`:
  - listener registered
  - watcher running, or polling only
  - replies seen per session, and files skipped
  - whether the Claude hook is installed (`~/.claude/settings.json` mentions the script; it
    cannot tell when the settings are missing or not a JSON object)
- Tests:
  - `core/reply.lua`: unit and property tests on the fixtures, `belongs` over every transport,
    retention by age
  - the fake-world `app_spec`: arming, auto-open, a reply from another session ignored, a
    re-pin moving the view to the new session
  - shell: a real `fs_event` on a temp registry (write, rename, event, view updated); the scan
    fallback; listener cleanup
  - conformance: the real Pi extension, with a fake session that settles a turn; the reply
    shows up in Neovim

## Part B: pickers

### B1. Dotfiles, right away (no plugin change)

Add `nvim-telescope/telescope-ui-select.nvim` as a Telescope dependency in `plugins.lua`, and
call `telescope.load_extension('ui-select')` **after** `telescope.setup` in
`settings/telescope.lua`. Every `vim.ui.select` (relay's pickers included) becomes a Telescope
picker.

### B2. relay.nvim picker backends (`shell/pickers/telescope.lua`, `shell/pickers/native.lua`)

| Picker | Telescope version | Native fallback |
|---|---|---|
| Session (`,at`, and the picker shown when several sessions match) | Entries ranked as now. Preview: `tmux capture-pane -p -e -t <pane>` for tmux panes (the Claude screen, with colours); for Pi, its label, cwd and last reply. | `vim.ui.select` |
| Question (`,aa`) | The presets as entries. If the prompt text matches no entry, `<CR>` sends the prompt text as the question, so there is no second input step. | `vim.ui.select`, then `vim.ui.input` |
| Basket (`,al`) | The items, with a preview of the source and the range highlighted. Keys: `<CR>` jump to source, `<C-d>` drop, `<C-x>` clear, `<C-s>` send the basket. | quickfix |
| Reply history (`,aR`) | One entry per reply. The preview is a markdown rendering of the reply. `<CR>` opens it in the reply view; `<C-y>` yanks it. | quickfix list of reply files |

- What each entry and preview shows is computed by pure functions in `core/present.lua`, so
  both backends share them and they are unit-tested without Telescope.
- Config: `ui = { picker = "auto" }` (`"telescope"` or `"native"` to force one). `init.lua`'s
  `real_ports()` picks the backend once at setup.
- Tests:
  - `core/present.lua`: units and properties (labels never empty; ordering is preserved)
  - a headless Telescope smoke spec per picker: open, then drive the action functions on the
    prompt buffer
  - CI clones telescope.nvim and plenary.nvim (pinned tags) into `tests/deps/`; the spec skips
    when they are absent, as the tmux spec does

## As built

Where the build departs from the plan above, and why:

| Plan | Built | Why |
|---|---|---|
| File name `<session>-<seq>.json`, `seq` per session | `<session>.<at>.<nonce>.json` | A per-session counter needs state that survives restarts and two writers; time plus a random nonce needs none, and still sorts. |
| `belongs` matches Pi by `session == "pi-"..pid` | by `socket` | The tab's pin is `pi:<socket>`; matching what the pin holds needs no pid lookup. |
| Claude `pid`, walked up from the hook | `pids`, the hook's whole ancestry | Whichever process the terminal job is (a shell, or Claude itself), one of the ancestors is in its tree. |
| Hook at `claude/hooks/` | `claude/global/hooks/` | The dotfiles keep what applies to every project under `claude/global/`. |
| Both writers in the dotfiles | `agent/` in this repository since 2026-12-30, a Pi package and a Claude Code plugin | Kept in the dotfiles, only their owner could have answers in Neovim, or send to Pi at all. Both sides now change in one commit and share one copy of the fixtures. |
| History lists replies whose cwd matches | every reply heard this session, newest first | A reply's session is already the useful filter, and the list is short. |
| `<CR>` in the history opens the reply in the tab's view | opens it on its own in a split | The tab's view follows its pinned session; an older reply from another session does not belong in it. |
| View keys `gf`/`gF` | Neovim's own `gf`/`gF` | They work on `path:line` in any buffer. |
| `,aa` on a selection in the view | the global keys, unchanged | A selection there is sent to the tab's session as text labelled "your earlier answer". |
| Pi messages read by `replyText` | `lastTurn(messages)`: the last assistant text, with the user message before it | The prompt comes from the same message list, so Pi needs no prompt capture of its own. |
| Telescope pinned by tag | pinned by commit: main for Neovim 0.11+, `0.1.8` for 0.10 | Telescope main requires Neovim 0.11. |
| Ports `replies.subscribe` and `view.show(tab, reply)` | `app.on_replies(list)` fed by `shell/replies.start`; a `relay.ViewPort` (`render`, `open`, `close`, `is_open`, `show_one`); `reply_context(key)`, `tabs()`, `tab()`, `now()`, `clock(at)` | The app renders through the view as data (lines and sections), so it stays I/O-free and the view only displays. |
| `newer(reply, since)` | `reply.answers(armed, key, mine)` | Whether new replies answer a tab's send is one pure rule: the pin is still the send's target, and a reply is from after the send. |
| `belongs(reply, target, servername)` | `belongs(reply, key, ctx)`, the key read by `discover.parse_key` | A tab holds its pin as a key; one parser of the key grammar serves reply matching and the reply context. |
| — | `relay.replies()`, `relay.replies_state()`, `relay.stray_replies()`, `relay.picker_backend()`, `relay.toggle_replies()`, `relay.reply_history()` | The Lua API other plugins and `:checkhealth` read. |
| `at` any positive integer | exactly 13-digit epoch milliseconds, on both sides | Only those fit the file name's `<at>`, so a reply and its file name cannot disagree. |
| Float opens in any tab | a float for a background tab opens when the tab is entered | A float belongs to the current tab; opening it elsewhere would cover the code being read. |
| Picker backend chosen at setup | chosen when the first picker opens | A lazy-loaded telescope.nvim is not loadable at setup; requiring relay never loads it. |

## Phases

Each phase ends green, reviewed and merged before the next starts.

| # | Scope | Repo | Size |
|---|---|---|---|
| 0 | B1: telescope-ui-select | dotfiles | tiny |
| 1 | A1: reply protocol and fixtures; `core/reply.lua`; the listener; the watcher with a scan fallback; the reply view; arming in `app.lua` | relay.nvim | large |
| 2 | A2: Pi publisher, with the cross-repo conformance test | dotfiles and relay.nvim | medium |
| 3 | A3: Claude hooks, and wiring them into `managedSettings` | dotfiles | medium |
| 4 | B2: Telescope backends, `core/present.lua`, reply history picker | relay.nvim | medium |
| 5 | Docs (README, `doc/relay.txt`, `docs/replies.md`, `pi/README.md`); health; distill pass; Loom review of both repos | both | small |

Phases 2–3 and phase 4 are independent and can run in parallel once phase 1 is merged.

## Risks and how each is handled

| Risk | Handling |
|---|---|
| `last_assistant_message` is optional in Claude's Stop input. | A transcript fallback, tested against a recorded transcript sample. An unreadable transcript is reported on the hook's stderr; health reports whether the hook is installed. |
| A Claude hook that is slow or failing would slow every turn on every machine. | The guard exits before any I/O; every error exits 0; a latency check is part of the test. |
| `fs_event` events can be lost or coalesced, and the directory may not exist yet. | `scan()` is idempotent (a file is read once, by name; one that could not be opened is tried again) and runs on every event and on `FocusGained`; a failed watcher says why in health and falls back to those scans. A missed event delays a reply; it never loses one. |
| An nvim-term Claude reply may not map back to its terminal. | Match on `$NVIM` and the process tree. When that cannot decide, the reply goes into the history picker, and the cause shows in health. |
| Replies are written to disk. | They go in the same private directory as the sockets; the writer keeps 20 per session; files are deleted after 7 days; nothing is written when no Neovim is listening. |
| Both repos must agree on the reply format. | One fixture file, copied byte for byte into both repos and tested on both sides; the conformance spec covers Pi. |

## Open questions (defaults in bold)

1. View placement: **right split**, a split below, or a float?
2. On a reply after a send: **open the view**, or only notify?
3. Streaming partial answers into the view (Pi `message_update`; Claude has no event for it):
   **later**, or v1?
4. Should the view also show replies to turns not started from Neovim (you typed in the agent)?
   **Yes, once the view is open**, since it follows the pinned session; it only opens on its
   own after a relay send.
