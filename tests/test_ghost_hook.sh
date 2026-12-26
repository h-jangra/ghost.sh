#!/usr/bin/env bash
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_GHOST_BIN="$ROOT/no-such-ghost-binary"
# shellcheck source=/dev/null
source "$ROOT/ghost.sh"

# Failed command status must survive the hook (capture $? first).
(exit 42)
_ghost_readline_hook
st=$?
[ "$st" -eq 42 ] || { echo "expected 42 got $st" >&2; exit 1; }

(exit 127)
_ghost_readline_hook
st=$?
[ "$st" -eq 127 ] || { echo "expected 127 got $st" >&2; exit 1; }

(exit 0)
_ghost_readline_hook
st=$?
[ "$st" -eq 0 ] || { echo "expected 0 got $st" >&2; exit 1; }

echo ok
