#!/usr/bin/env bash
# Sync the Basic Memory notes repo with its git remote.
# Usage: memory-sync.sh pull|push   (never fails, so it cannot block Claude Code)
# Git output and failures go to $LOG; a conflicting rebase is aborted, never left in progress.
#
# Environment (all optional):
#   BASIC_MEMORY_HOME   notes repo (default ~/.claude/memory-vault)
#   MEMORY_REMOTE       clone URL, used when the repo is missing or an empty directory;
#                       the remote must already have at least one commit
#   MEMORY_GIT_TOKEN    HTTPS token, given to git by an inline credential helper
#   MEMORY_GIT_USER     HTTPS user name sent with the token (default: git)
#   MEMORY_GIT_NAME, MEMORY_GIT_EMAIL   commit identity, if git has none
#   MEMORY_HOST         name in commit messages (default: hostname, or "cloud")
#   MEMORY_GIT_TIMEOUT  seconds allowed per network git command (default 20; a clone
#                       may use the whole budget)
#   MEMORY_SYNC_BUDGET  seconds allowed for the whole run (default 100, below the hook timeout)
#   MEMORY_LOCK_WAIT    seconds to wait for another sync to finish (default 30)
set -u
DEADLINE=$(($(date +%s) + ${MEMORY_SYNC_BUDGET:-100}))
REPO="${BASIC_MEMORY_HOME:-$HOME/.claude/memory-vault}"
LOG="$HOME/.basic-memory/sync.log"
LOCK="$HOME/.basic-memory/sync.lock"

case "${1:-}" in
  pull|push) ;;
  *) echo "usage: $0 pull|push" >&2; exit 0 ;;
esac

mkdir -p "$HOME/.basic-memory"
# All output goes to the log: hook stdout would end up in Claude's context.
exec >>"$LOG" 2>&1
log() { echo "$(date -u +%FT%TZ) memory-sync: $*" >&2; }

# Never prompt, never hang on a dead network.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10}"
GIT=(git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=15)
# The token stays in the environment: the helper reads it when git asks. Helpers
# configured for the remote's host would be asked first, so they are cleared too.
if [ -n "${MEMORY_GIT_TOKEN:-}" ]; then
  url="$(git -C "$REPO" remote get-url origin 2>/dev/null || echo "${MEMORY_REMOTE:-}")"
  site="$(echo "$url" | sed -nE 's#^(https?://)([^@/]*@)?([^/]+).*#\1\3#p')"
  helper='!f() { test "$1" = get || return 0; echo "username=${MEMORY_GIT_USER:-git}"; echo "password=$MEMORY_GIT_TOKEN"; }; f'
  GIT+=(-c credential.helper= -c "credential.helper=$helper")
  [ -n "$site" ] && GIT+=(-c "credential.$site.helper=" -c "credential.$site.helper=$helper")
fi
[ -n "${MEMORY_GIT_NAME:-}" ] && GIT+=(-c "user.name=$MEMORY_GIT_NAME")
[ -n "${MEMORY_GIT_EMAIL:-}" ] && GIT+=(-c "user.email=$MEMORY_GIT_EMAIL")
TIMEOUT="$(command -v timeout || command -v gtimeout)"
if [ -z "${MEMORY_HOST:-}" ]; then
  if [ "${CLAUDE_CODE_REMOTE:-}" = true ]; then MEMORY_HOST=cloud; else MEMORY_HOST="$(hostname -s)"; fi
fi

# Network git command, limited to MEMORY_GIT_TIMEOUT and to what is left of the run's budget
# (http.lowSpeedTime does not cover connecting).
net() {
  local left=$((DEADLINE - $(date +%s)))
  [ "$left" -gt 0 ] || { log "time budget used up, 'git $1' skipped"; return 1; }
  [ "$left" -gt "${MEMORY_GIT_TIMEOUT:-20}" ] && left="${MEMORY_GIT_TIMEOUT:-20}"
  if [ -n "$TIMEOUT" ]; then "$TIMEOUT" "$left" "${GIT[@]}" "$@"; else "${GIT[@]}" "$@"; fi
}

# One sync at a time (sessions starting together, MCP launcher vs hook).
# The lock holds its owner's PID; it is stale once that process is gone, or once it is
# older than any run can last (the PID may have been reused after a crash).
lock_stale() {
  local pid
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ] && return 0
  pid="$(cat "$LOCK/pid" 2>/dev/null)"
  if [ -n "$pid" ]; then
    kill -0 "$pid" 2>&1 | grep -qi "no such process"
  else
    [ -n "$(find "$LOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ]
  fi
}
locked=
for _ in $(seq $((${MEMORY_LOCK_WAIT:-30} * 2))); do
  mkdir "$LOCK" 2>/dev/null && { echo $$ >"$LOCK/pid"; locked=1; break; }
  lock_stale && rm -rf "$LOCK"
  sleep 0.5
done
[ -n "$locked" ] || { log "lock busy, '$1' skipped"; exit 0; }
trap 'rm -rf "$LOCK"' EXIT

# Keep the log short (done under the lock), and note a missing timeout command once.
if [ "$(wc -c <"$LOG")" -gt 1000000 ]; then
  tail -n 2000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG" && exec >>"$LOG" 2>&1
fi
[ -n "$TIMEOUT" ] || grep -q "no timeout/gtimeout" "$LOG" \
  || log "no timeout/gtimeout command: network git commands are not time-limited"

# pull --rebase that aborts a conflicting or interrupted rebase. Local changes that
# --autostash cannot reapply are left by git in the stash and, for the clashing files,
# as conflict markers (exit status 0): restore those files so the markers are never
# committed, keep the changes that did apply, and push the stash to a conflict/ branch
# so it survives a discarded cloud VM.
pull_rebase() {
  local n rc b
  n="$(git stash list | wc -l)"
  net pull -q --rebase --autostash || {
    rc=$?
    if git rebase --abort 2>/dev/null; then
      case "$rc" in
        124|137|143) log "pull timed out in $REPO, rebase aborted" ;;
        *) log "rebase conflict in $REPO aborted (needs a manual merge)" ;;
      esac
    fi
    return 1
  }
  [ "$(git stash list | wc -l)" -le "$n" ] && return 0
  git diff --name-only -z --diff-filter=U | xargs -0 git checkout -q HEAD --
  b="conflict/$MEMORY_HOST-$(date -u +%Y%m%dT%H%M%SZ)"
  if net push -q origin "stash@{0}:refs/heads/$b"; then
    git stash drop -q
    log "local changes in $REPO conflicted with the remote: pushed to branch $b (needs a manual merge)"
  else
    log "local changes in $REPO conflicted with the remote: kept in 'git stash' (needs a manual merge)"
  fi
}

# Clone into a missing or empty directory only: anything else is left alone.
if [ ! -d "$REPO/.git" ]; then
  if [ -z "${MEMORY_REMOTE:-}" ] || [ -n "$(ls -A "$REPO" 2>/dev/null)" ]; then
    log "$REPO is not a git repo (and MEMORY_REMOTE is unset or $REPO is not empty), '$1' skipped"
    exit 0
  fi
  # A clone downloads the whole repo: give it the whole budget.
  if MEMORY_GIT_TIMEOUT=$((DEADLINE - $(date +%s))) net clone -q "$MEMORY_REMOTE" "$REPO" \
     && git -C "$REPO" rev-parse -q --verify HEAD >/dev/null; then
    exit 0
  fi
  rm -rf "$REPO/.git"
  log "clone of $MEMORY_REMOTE into $REPO failed (the remote must have at least one commit on its default branch)"
  exit 0
fi
cd "$REPO" || exit 0

if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
  log "rebase in progress in $REPO, '$1' skipped"
  exit 0
fi

case "$1" in
  pull)
    pull_rebase
    ;;
  push)
    git add -A \
      && { git diff --cached --quiet || "${GIT[@]}" commit -qm "auto: $MEMORY_HOST $(date -u +%FT%TZ)"; } \
      && { [ "$(git rev-list --count '@{u}..HEAD' 2>/dev/null)" = 0 ] \
           || net push -q 2>/dev/null \
           || { pull_rebase && net push -q; }; }
    ;;
esac || log "'$1' failed in $REPO (git output above)"
exit 0
