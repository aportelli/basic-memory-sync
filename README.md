# basic-memory-sync

Claude Code plugin: a local Basic Memory MCP server (`uvx basic-memory mcp`) on a
notes repo synced with its git remote. It does the same thing locally and in cloud sessions:

- MCP server `basic-memory`: `scripts/bm-mcp.sh` clones the repo if it is missing, then starts
  basic-memory (Python 3.13, basic-memory >= 1.1) with `BASIC_MEMORY_HOME` set. When
  `MEMORY_REMOTE` is set and the vault is not a clone yet, the server does not start: notes
  written there could not be synced. Reconnect it with `/mcp` once the clone is there.
- `SessionStart` hook runs `memory-sync.sh pull`; `Stop` hook runs `memory-sync.sh push`
  (commit after each turn, push only when there are commits to push).
- Syncs are serialised by a lock in `~/.basic-memory/sync.lock`. Git output and failures go to
  `~/.basic-memory/sync.log` (trimmed to its last 2000 lines past 1 MB); the hooks never fail,
  so they cannot block Claude.
- A conflicting rebase is aborted and logged as "needs a manual merge".
- Local changes that `--autostash` could not reapply after a pull are pushed to a
  `conflict/<host>-<time>` branch (or kept in `git stash` if that push fails); the clashing files
  get the remote version back, the rest of the local changes stay and are pushed as usual.
- Each network git command is time-limited (`timeout` or `gtimeout`), and so is the whole run,
  to stay within the 120 s hook timeout. A clone may use the whole run.

To merge a conflict branch: `git fetch && git merge origin/conflict/<host>-<time>` (or
`git checkout origin/conflict/<host>-<time> -- <note>`), then delete it:
`git push origin --delete conflict/<host>-<time>`.

## Requirements

- The remote can be any git server: SSH with your own keys, or HTTPS with a token.
- It must already have at least one commit on its default branch (e.g. a README pushed once).
- The vault is cloned only into a missing or empty directory; a non-empty directory that is not
  a git repo is left alone (logged and skipped).

## Settings (environment variables)

| Variable | Default | Use |
|---|---|---|
| `BASIC_MEMORY_HOME` | `~/.claude/memory-vault` | notes repo |
| `MEMORY_REMOTE` | – | clone URL when the vault is missing (cloud) |
| `MEMORY_GIT_TOKEN`, `MEMORY_GIT_USER` | –, `git` | HTTPS token auth (inline credential helper; replaces the general helpers and those set for the remote's host) |
| `MEMORY_GIT_NAME`, `MEMORY_GIT_EMAIL` | git config | commit identity |
| `MEMORY_HOST` | hostname, `cloud` in cloud | name in `auto:` commit messages |
| `MEMORY_GIT_TIMEOUT` | `20` | seconds per network git command |
| `MEMORY_SYNC_BUDGET` | `100` | seconds for a whole sync (keep below the 120 s hook timeout) |
| `MEMORY_LOCK_WAIT` | `30` | seconds to wait for another sync |
| `MEMORY_BM_SPEC`, `MEMORY_BM_PYTHON` | `basic-memory>=1.1`, `3.13` | basic-memory package and Python |

HTTPS user name to pair with a token, by host:

| Host | `MEMORY_GIT_USER` |
|---|---|
| GitHub | any (default `git` works) |
| GitLab | `oauth2` |
| Gitea / Forgejo | your user name |
| Bitbucket Cloud | `x-token-auth` |

## Local install

Remove any existing Basic Memory MCP server and memory-sync hooks from your user config
(`~/.claude.json`, `~/.claude/settings.json`) first, or everything runs twice. Then:

```
/plugin marketplace add <path or git URL of this repo>
/plugin install basic-memory-sync@basic-memory-sync
```

The tools become `mcp__plugin_basic-memory-sync_basic-memory__bm_*`.

## Cloud environment

1. Install the plugin on claude.ai (Customize → Plugins: upload it or add this repo as a marketplace).
2. Network access: Limited with package managers, plus custom domains for your git host,
   `huggingface.co`, `*.huggingface.co`, `*.hf.co` (embedding model) and `releases.astral.sh`
   (in case uv has to download Python 3.13).
3. Environment variables:
   ```
   MEMORY_REMOTE=https://<git host>/<owner>/<notes repo>.git
   MEMORY_GIT_NAME=<your name>
   MEMORY_GIT_EMAIL=<your email>
   ```
4. Token auth, one of:
   - a network secret for your git host, Username-and-password type, token as password
     (preferred: the token stays out of the VM);
   - `MEMORY_GIT_USER` and `MEMORY_GIT_TOKEN` as environment variables (visible to anyone using the environment).

   Use a token limited to read/write on the notes repo.
5. Optional setup script, cached between sessions, to warm uv:
   ```bash
   uvx --python 3.13 --prerelease=allow 'basic-memory>=1.1' --version
   ```
   For a vault that takes more than about 20 s to download, also clone it here, so the MCP
   server finds it at startup and sessions only pull. The setup script runs before the plugin,
   so it uses git directly; with the network-secret route a plain `git clone` is enough, with
   `MEMORY_GIT_TOKEN` pass the token the same way the plugin does:
   ```bash
   git -c credential.helper='!f() { echo "username=${MEMORY_GIT_USER:-git}"; echo "password=$MEMORY_GIT_TOKEN"; }; f' \
     clone "$MEMORY_REMOTE" ~/.claude/memory-vault
   ```

`~/.claude/CLAUDE.md` does not reach cloud sessions, so instructions that point Claude to
Basic Memory must live in the repo's `CLAUDE.md` or in the plugin.
