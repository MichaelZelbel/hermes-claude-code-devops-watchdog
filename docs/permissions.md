# Permission Model

Recommended rollout:

1. Start with `templates/claude-settings.conservative.example.json`.
2. Run checks manually and inspect output.
3. Allow `hermes gateway restart` only after you trust the flow and have confirmed the gateway is installed as a managed service.
4. Consider `templates/claude-settings.autonomous-devops.example.json` only after testing.
5. Keep destructive and security-sensitive operations behind approval.

## Path rules: anchors matter

Claude Code reads a leading slash in a `Read` or `Edit` rule as "relative to the settings file", not as the filesystem root. So `Read(/opt/data/.env)` protects nothing. Use `//` for an absolute path and `~/` for the home of the user Claude runs as:

- `Read(//opt/data/.env)` for the Docker layout,
- `Read(//home/*/.hermes/.env)` for the Hermes home of any user,
- `Read(~/.hermes/auth.json)` for the user Claude runs as.

A pattern such as `**/.env` only matches below the current directory. Both templates allow plain `Read` (the operator has to read logs to diagnose) and then deny the Hermes secrets: `.env`, `auth.json` and `config.yaml`, including those in profile folders under `.hermes/profiles/`. Deny always wins over allow. These rules guard Claude's file tools, not a shell command such as `cat`, so keep the `Bash` allow list narrow.

A `Bash` rule without a trailing `*` matches one exact command only, so `Bash(hermes logs --since *)` allows any time value and `Bash(hermes logs --since)` allows nothing useful. `tests/test-permission-templates.sh` checks these points.

The templates are examples. Claude Code's permission syntax may change; verify against current Claude Code docs before installing.
