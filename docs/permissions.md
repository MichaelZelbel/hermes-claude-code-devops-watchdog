# Permission Model

Recommended rollout:

1. Start with `templates/claude-settings.conservative.example.json`.
2. Run checks manually and inspect output.
3. Allow `hermes gateway restart` only after you trust the flow and have confirmed the gateway is installed as a managed service.
4. Consider `templates/claude-settings.autonomous-devops.example.json` only after testing.
5. Keep destructive and security-sensitive operations behind approval.

## What the agent may read

Needs Claude Code v2.1.257 or later. Both templates turn on `permissions.blockReadsOutsideWorkingDirectories`. With it on, Claude's file tools (Read, Grep, Glob) refuse any path outside the working directories, in every permission mode, including `bypassPermissions`. The working directories are:

- the folder you start Claude Code in, which should be this kit folder (the prompts name the runbook by a relative path), and
- the folders listed in `additionalDirectories`: `~/.hermes/logs`, `/opt/data/logs` (Docker layout) and `/opt/hermes-watchdog/logs` (the watchdog's own logs). A folder that does not exist is ignored. Add yours if Hermes keeps its logs elsewhere.

Everything else is blocked for the file tools: the rest of the Hermes home, other users' homes, `/etc`, `/proc`, ssh keys. The only exceptions are the few files Claude Code itself needs (its skills, plugins, rules, agents, commands and `CLAUDE.md` under `~/.claude`), which is also why `~/.claude/.credentials.json` is denied. Hermes profiles keep their own logs in `<home>/profiles/<name>/logs`; add that folder to `additionalDirectories` (or pass `--add-dir`) if you want the agent to read it. The templates contain no `Read` allow rule on purpose. A bare `Read` (or `Read(**)`, `Read(//**)`, `Read(~/**)`) approves reads anywhere, and no allow rule can lift the block anyway.

**Where to put the file matters.** Claude Code counts `additionalDirectories` only when they come from your user settings (`~/.claude/settings.json`), managed settings, or the `--add-dir` flag. Folders listed only in a project's `.claude/settings.json` do not count while the block is on, so the log reads would fail. Either install the template as the user settings of the unprivileged operator account, or keep it as project settings and start Claude Code with `--add-dir ~/.hermes/logs` (one flag per folder).

## What is blocked, and what is not

Most of the diagnosis runs through commands (`hermes logs`, `hermes status`, `journalctl`), not through file reads.

Claude Code treats a built-in set of Bash commands (`ls`, `cat`, `head`, `tail`, `grep`, `find`, `wc`, `stat`, `du`, `diff`, read-only `git` and a few more) as read-only and runs them without a prompt in every mode. So the Bash allow list does not limit what can be read. Two things do:

1. The block above. A read-only command that names a path outside the working directories no longer runs without a prompt, and an unattended `claude -p` run has nobody to answer the prompt.
2. The Read deny list, which also applies to `cat`, `head`, `tail`, `sed` and `tee` in commands Claude Code can analyze.

## The deny list is a second wall, not a sandbox

Inside the working directories, and for anything the block does not catch, the templates deny reads of what holds secrets or private data. Every path is anchored with `~/` or `//`, for the three layouts: the Docker `/opt/data`, any user's `//home/*/.hermes`, and `~/.hermes`, including the profiles below them:

- credentials: `.env`, `.op.env`, `auth.json` (and `auth.json.*`, `auth/`), `google_oauth_pending.json`, `config.yaml`, `vault.key`, `creds.json`, `mcp.json`, `webhook_subscriptions.json`, the OAuth and token files, `*.key`, `*.pem`, `.npmrc`,
- conversations and memory: `state.db` and every other `*.db` and `*.sqlite*` file, `sessions/`, `memories/`, `vault/`, `platforms/`, `browser-profile/`, `webapp/`, `pairing/`, `whatsapp/`, `matrix/`, `backend_migration/` (it holds a copy of `.env`),
- `~/.ssh`, Claude Code's own `~/.claude/.credentials.json`, and `/proc` (process environments carry the provider keys; `env` and `printenv` are denied as commands too).

Deny wins over allow. Even so, the deny list is not a sandbox: Claude Code documents that some commands still get around a deny, for example `grep -r pattern .` run from the folder that holds the file, or a Python or Node script that opens files itself. So:

- run the operator as an unprivileged user that cannot read the Hermes secrets at all,
- never run it with `bypassPermissions`,
- keep the `Bash` allow list to exact commands. The templates use no wildcard there, because a wildcard after a flag (`--since *`) lets anything be appended.

## Path rules: anchors matter

Claude Code reads a leading slash in a `Read` or `Edit` rule as "relative to the settings file", not as the filesystem root. So `Read(/opt/data/.env)` protects nothing. Use `//` for an absolute path and `~/` for the home of the user Claude runs as:

- `Read(//opt/data/.env)` for the Docker layout,
- `Read(//home/*/.hermes/.env)` for the Hermes home of any user,
- `Read(~/.hermes/auth.json)` for the user Claude runs as.

A pattern such as `**/.env` only matches below the current directory.

A `Bash` rule without a trailing `*` matches one exact command only, so `Bash(hermes logs --since *)` allows any time value and `Bash(hermes logs --since)` allows nothing useful. `tests/test-permission-templates.sh` checks these points.

An `ask` rule beats an `allow` rule, so an `ask` pattern must never cover a command you allow. That is why the templates list the `hermes cron` write commands one by one instead of asking for `hermes cron*`, which would also prompt for `hermes cron list` and fail in an unattended run.

The templates also deny `Edit` on the same secret paths and on `~/.claude`, so the operator cannot loosen its own permissions.

The templates are examples. Claude Code's permission syntax may change; verify against current Claude Code docs before installing.
