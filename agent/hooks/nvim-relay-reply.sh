#!/bin/sh
# Starts the reply hook (src/claude-main.ts) with Bun, or with a Node that runs TypeScript.
# Outside tmux and Neovim terminals no tab could show the answer, so nothing is started.
[ -n "${TMUX_PANE:-}${NVIM:-}" ] || exit 0

main="$(dirname "$0")/../src/claude-main.ts"
if command -v bun >/dev/null 2>&1; then
  exec bun "$main"
fi
# The hook itself always exits 0, so any other status is a Node that cannot run it.
if command -v node >/dev/null 2>&1 && said="$(node "$main" 2>&1 >/dev/null)"; then
  [ -z "$said" ] || echo "$said" >&2
  exit 0
fi
# 1 is an error Claude Code shows and carries on from; 2 would hold the turn up.
echo "nvim-relay: answers do not reach Neovim: this hook needs bun, or node 22.18 or later, on PATH" >&2
exit 1
