#!/usr/bin/env bash
# Start the Basic Memory MCP server on the notes repo. In a fresh cloud VM the repo
# does not exist yet and the SessionStart hook may run after the server has started,
# so clone it first; an existing repo is left to the hook, to keep startup fast.
# With MEMORY_REMOTE set, the server never starts on a vault that is not a clone:
# notes written there could not be synced. stdout belongs to MCP, so messages go to stderr.
export BASIC_MEMORY_HOME="${BASIC_MEMORY_HOME:-$HOME/.claude/memory-vault}"
if [ ! -d "$BASIC_MEMORY_HOME/.git" ] && [ -n "${MEMORY_REMOTE:-}" ]; then
  # Stay within the MCP startup timeout; this also waits for a clone the hook started.
  MEMORY_LOCK_WAIT=25 MEMORY_SYNC_BUDGET=25 bash "$(dirname "$0")/memory-sync.sh" pull >&2
  if [ ! -d "$BASIC_MEMORY_HOME/.git" ]; then
    echo "basic-memory-sync: $BASIC_MEMORY_HOME is not a clone of $MEMORY_REMOTE yet" \
      "(see ~/.basic-memory/sync.log); reconnect the server with /mcp once it is" >&2
    exit 1
  fi
fi
# Pin Python and a floor on the version: with a newer default Python, uv silently
# falls back to an old basic-memory with a different tool set.
exec uvx --python "${MEMORY_BM_PYTHON:-3.13}" --prerelease=allow "${MEMORY_BM_SPEC:-basic-memory>=1.1}" mcp
