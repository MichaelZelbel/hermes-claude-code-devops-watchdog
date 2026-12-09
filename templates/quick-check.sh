#!/usr/bin/env bash
# ==============================================================================
# Hermes Watchdog — quick health check (every ~5 min via cron/systemd timer).
#
# Activity-INDEPENDENT liveness check. An idle gateway is healthy — do not
# treat log silence as failure. This file is a drop-in replacement for the
# legacy /opt/hermes-watchdog/quick-check.sh that used `agent.log` mtime as a
# liveness signal and restarted healthy idle gateways every ~6 h.
#
# Quiet when healthy; restart the gateway only when a real liveness signal
# is broken. Notifications/Telegram are emitted by sibling scripts, not here.
#
# Exit codes:
#   0  healthy (or suspicious-but-not-yet-degraded; we wait for re-check)
#   10 degraded — gateway restart attempted
#
# Overrides (env vars; sane defaults match the kit's recommended layout):
#   SERVICE         systemd unit name (default: hermes-gateway.service)
#   SYSTEMCTL_USER  pass --user to systemctl? (set to 1 if Hermes was
#                   installed as a systemd user service for HERMES_USER)
#   HERMES_USER     unix user that owns the Hermes install (default: hermes)
#   HERMES_HOME     HERMES_HOME for the hermes user (default: ~hermes/.hermes)
#   HERMES_BIN      hermes CLI path (default: ~hermes/.local/bin/hermes)
#   AGENT_LOG       agent log path (default: $HERMES_HOME/logs/agent.log)
#   GRACE_SECONDS   warm-up grace after service start (default: 120)
#   RECHECK_SLEEP   re-check delay after a failed probe (default: 10)
#   PROBE_TIMEOUT   bound on `hermes gateway status` (default: 15)
#   LOG_FILE        watchdog log (default: /var/log/hermes-watchdog/quick.log)
#   PLATFORM_ENV    the Hermes .env that holds messaging tokens
#                   (default: $HERMES_HOME/.env). Probes B and C describe ONE
#                   kind of gateway: Telegram in long-polling mode. Only that
#                   gateway holds an outbound :443 connection while idle and
#                   logs "Connected to Telegram". A gateway with no platform,
#                   a Discord, Slack, WhatsApp or Signal gateway, or Telegram
#                   in webhook mode would fail B and C on every tick and be
#                   restarted every 5 minutes. So B and C run only when
#                   TELEGRAM_BOT_TOKEN is set (non-empty) in PLATFORM_ENV and
#                   TELEGRAM_WEBHOOK_URL is not. Otherwise they are skipped,
#                   one line says why, and the unit state plus probe A decide
#                   (no platform measured 2026-09-02; the Discord and webhook
#                   cases found 2026-12-09 from the Hermes source: only the
#                   Telegram adapter logs "Connected to Telegram", and webhook
#                   mode is chosen by TELEGRAM_WEBHOOK_URL).
#   PAUSE_FILE      while this file exists the script logs one line and exits 0
#                   without checking or restarting anything (default:
#                   /var/lib/hermes-watchdog/paused, shared with stale-check.sh).
#   PAUSE_MAX_SECONDS  a pause file older than this is logged and ignored, so a
#                   forgotten pause cannot switch the watchdog off for good
#                   (default: 86400).
#
# Pausing for maintenance (added 2026-12-09; without it a gateway stopped on
# purpose was restarted within 5 minutes):
#   pause:   sudo touch /var/lib/hermes-watchdog/paused     (touch again to extend)
#   resume:  sudo rm /var/lib/hermes-watchdog/paused
# When this script runs as root it honours only a pause file owned by root, so
# the Hermes user (the agent) cannot switch off its own watchdog. A pause file
# that is a symlink, has more than one hard link, or (as root) sits in a directory
# others can write to is never honoured.
# ==============================================================================

set -uo pipefail

SERVICE="${SERVICE:-hermes-gateway.service}"
SYSTEMCTL_USER="${SYSTEMCTL_USER:-0}"
HERMES_USER="${HERMES_USER:-hermes}"
HERMES_HOME="${HERMES_HOME:-/home/${HERMES_USER}/.hermes}"
HERMES_BIN="${HERMES_BIN:-/home/${HERMES_USER}/.local/bin/hermes}"
AGENT_LOG="${AGENT_LOG:-${HERMES_HOME}/logs/agent.log}"
GRACE_SECONDS="${GRACE_SECONDS:-120}"
RECHECK_SLEEP="${RECHECK_SLEEP:-10}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-15}"
LOG_FILE="${LOG_FILE:-/var/log/hermes-watchdog/quick.log}"
STATE_DIR="${STATE_DIR:-/var/lib/hermes-watchdog}"
PAUSE_FILE="${PAUSE_FILE:-/var/lib/hermes-watchdog/paused}"
PAUSE_MAX_SECONDS="${PAUSE_MAX_SECONDS:-86400}"
# A malformed number must not read as "expired" or "never": fall back to the default.
case "$PAUSE_MAX_SECONDS" in ''|*[!0-9]*) PAUSE_MAX_SECONDS=86400 ;; esac

mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR" 2>/dev/null || true

ts()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { printf '%s | %s\n' "$(ts)" "$*" >> "$LOG_FILE"; }

# True while a valid pause file is present. Honoured only while younger than
# PAUSE_MAX_SECONDS, and, when running as root, only if root owns it (the agent
# runs as the Hermes user and must not be able to switch off its own floor).
pause_active() {
  [ -e "$PAUSE_FILE" ] || return 1
  if [ -L "$PAUSE_FILE" ] || [ ! -f "$PAUSE_FILE" ]; then
    log "pause file $PAUSE_FILE is not a regular file; ignored"; return 1
  fi
  local owner links mtime age dir
  # One stat call, so owner, link count and mtime describe the same file. A hard
  # link to a root-owned file passes the owner test and could be kept young by
  # whoever writes to the linked file, so a pause file must have exactly one link.
  read -r owner links mtime < <(stat -c '%u %h %Y' "$PAUSE_FILE" 2>/dev/null) || return 1
  if [ "$links" != 1 ]; then
    log "pause file $PAUSE_FILE has $links hard links; ignored"; return 1
  fi
  if [ "$(id -u)" = 0 ]; then
    if [ "$owner" != 0 ]; then
      log "pause file $PAUSE_FILE is not owned by root; ignored"; return 1
    fi
    # A directory the Hermes user can write to lets it replace or link the file.
    dir="$(dirname "$PAUSE_FILE")"
    if [ "$(stat -c %u "$dir" 2>/dev/null)" != 0 ] || [ -n "$(find "$dir" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
      log "pause directory $dir is not root-owned and closed to group and others; pause file ignored"; return 1
    fi
  fi
  age=$(( $(date +%s) - mtime ))
  if [ "$age" -lt 0 ]; then
    log "pause file $PAUSE_FILE is dated in the future; ignored"; return 1
  fi
  if [ "$age" -ge "$PAUSE_MAX_SECONDS" ]; then
    log "pause file $PAUSE_FILE is ${age}s old, older than ${PAUSE_MAX_SECONDS}s; ignored"; return 1
  fi
  log "PAUSED ($PAUSE_FILE, ${age}s old, expires after ${PAUSE_MAX_SECONDS}s); nothing checked"
  return 0
}
if pause_active; then exit 0; fi

# Build the systemctl prefix once so every call uses the same scope.
SYSTEMCTL=(systemctl)
if [ "$SYSTEMCTL_USER" = "1" ]; then
  SYSTEMCTL+=(--user)
fi

# ------------------------------------------------------------------------------
# Probe 1: systemd unit must be active.
# This is the ONLY check that fires regardless of warm-up grace — if the unit
# is not active the gateway is definitely not running.
# ------------------------------------------------------------------------------
if ! "${SYSTEMCTL[@]}" is-active --quiet "$SERVICE"; then
  log "→ DEGRADED (systemctl: $SERVICE not active)"
  log "restarting $SERVICE"
  "${SYSTEMCTL[@]}" restart "$SERVICE" >> "$LOG_FILE" 2>&1 || \
    log "restart command failed"
  exit 10
fi

# ------------------------------------------------------------------------------
# Probe 2: warm-up grace.
# A gateway that started <GRACE_SECONDS ago may still be establishing its
# Telegram poll connection. Don't false-alarm during reconnect blips.
# ------------------------------------------------------------------------------
active_ts="$("${SYSTEMCTL[@]}" show -p ActiveEnterTimestamp --value "$SERVICE" 2>/dev/null)"
if [ -n "$active_ts" ]; then
  active_epoch="$(date -d "$active_ts" +%s 2>/dev/null || echo 0)"
else
  active_epoch=0
fi
now_epoch="$(date +%s)"
if [ "$active_epoch" -gt 0 ]; then
  uptime_s=$((now_epoch - active_epoch))
else
  uptime_s=999999
fi

if [ "$uptime_s" -ge 0 ] && [ "$uptime_s" -lt "$GRACE_SECONDS" ]; then
  log "→ HEALTHY (warm-up grace, uptime=${uptime_s}s < ${GRACE_SECONDS}s)"
  exit 0
fi

# ------------------------------------------------------------------------------
# Probe A (advisory): `hermes gateway status` exit code.
# Run as the hermes user with HERMES_HOME set. Bounded by `timeout`.
#
# On Hermes versions where `gateway status` is a real liveness probe and
# returns non-zero when the gateway is hung, this catches degradation early.
# On versions where it is a thin systemd state echo, it always returns 0
# when the unit is active (which we already verified above) — harmless.
# Therefore Option A is used as an EARLY-DEGRADE trigger only; success here
# does NOT short-circuit Probes B + C below, because A may be circular.
# ------------------------------------------------------------------------------
probe_a_status() {
  if [ ! -x "$HERMES_BIN" ]; then
    return 0  # CLI missing → skip Option A; rely on B+C
  fi

  # If we are already running as the hermes user, no sudo hop needed.
  if [ "$(id -un)" = "$HERMES_USER" ]; then
    HERMES_HOME="$HERMES_HOME" timeout "$PROBE_TIMEOUT" \
      "$HERMES_BIN" gateway status >/dev/null 2>&1
    return $?
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    return 0  # no sudo → skip Option A; rely on B+C
  fi

  # Pre-flight: can we hop to $HERMES_USER without a password prompt? If not
  # (e.g. non-root operator with no NOPASSWD entry), skip Option A rather
  # than misread "sudo refused" as "gateway unhealthy".
  if ! sudo -n -u "$HERMES_USER" true >/dev/null 2>&1; then
    return 0
  fi

  sudo -n -u "$HERMES_USER" \
       HERMES_HOME="$HERMES_HOME" \
       timeout "$PROBE_TIMEOUT" \
       "$HERMES_BIN" gateway status >/dev/null 2>&1
}

if ! probe_a_status; then
  log "probe-A: hermes gateway status returned non-zero"
  a_failed=1
else
  a_failed=0
fi

# ------------------------------------------------------------------------------
# Probe B (independent): gateway PID holds an outbound :443 connection.
# A healthy gateway in polling mode always holds at least one ESTABLISHED
# TCP connection to a remote :443 (Telegram API, or the messaging platform
# in use). This is activity-independent — works whether the gateway is busy
# or idle. We deliberately do NOT hard-code Telegram IP ranges; ranges drift.
# ------------------------------------------------------------------------------
probe_b_connection() {
  local pid
  # Match the long-form invocation Hermes writes into the unit; fall back to
  # any `hermes` process owned by HERMES_USER if the pattern misses.
  # The unit's own MainPID first. On a host that runs several Hermes gateways as the same
  # user, pgrep returns whichever gateway comes first in the process table, and a healthy
  # service is judged by a stranger's sockets: measured 2026-09-02 on a fourteen-gateway
  # host, where this probe restarted a healthy unit on its first tick. pgrep stays as the
  # fallback for a unit whose MainPID is not readable.
  pid="$("${SYSTEMCTL[@]}" show -p MainPID --value "$SERVICE" 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$pid" ] || [ "$pid" = "0" ]; then
    pid="$(pgrep -u "$HERMES_USER" -f "gateway run" | head -1)"
  fi
  if [ -z "$pid" ]; then
    pid="$(pgrep -u "$HERMES_USER" -x hermes | head -1)"
  fi
  [ -n "$pid" ] || return 1
  # `ss -p` appends `pid=NNN,` in the process/users column when run as root.
  # Match order-independently: in standard `ss -tnp` output the peer `:443`
  # prints in the address column (left) and `pid=NNN,` in the users column
  # (right), so a single `pid=NNN,.*:443` regex never matches — it falsely
  # reports a healthy gateway as degraded and restarts it. Filter to
  # ESTABLISHED sessions, keep the `:443` lines, then match the pid.
  ss -tnp state established 2>/dev/null | grep ":443" | grep -q "pid=${pid},"
}

# ------------------------------------------------------------------------------
# Probe C (independent): "Connected to Telegram" logged after last service start.
# Surviving check from the legacy script — the platform-handshake signal.
# Conservative parse: if we can't determine the timestamp, return ok rather
# than falsely declaring degraded.
# ------------------------------------------------------------------------------
probe_c_log() {
  [ -f "$AGENT_LOG" ] || return 0  # no log yet → don't false-alarm
  [ "$active_epoch" -gt 0 ] || return 0  # can't compare timestamps → skip

  # Look in the live log AND the most recent rotation (long-uptime idle
  # gateways legitimately have the handshake line in agent.log.1).
  # The rotated file first and the current log last, so that `tail -1` below returns the newest
  # "Connected" line. With the current log first, the last line of the rotated file won: on a host
  # whose agent.log had rotated, every tick after the first restart compared a week-old connect
  # against the new start time and restarted a healthy, connected gateway (measured 2026-09-02).
  local sources=()
  [ -f "${AGENT_LOG}.1" ] && sources+=("${AGENT_LOG}.1")
  sources+=("$AGENT_LOG")

  local last_match
  last_match="$(grep -hF "Connected to Telegram" "${sources[@]}" 2>/dev/null | tail -1)"
  [ -n "$last_match" ] || return 1

  # Best-effort: Hermes log lines start with an ISO-ish timestamp. Try to
  # parse the first two whitespace tokens as a date; if we can't, assume the
  # match is recent (conservative).
  local match_iso match_epoch
  match_iso="$(printf '%s\n' "$last_match" | awk '{print $1" "$2}')"
  match_epoch="$(date -d "$match_iso" +%s 2>/dev/null)" || return 0
  [ -n "$match_epoch" ] || return 0
  [ "$match_epoch" -ge "$active_epoch" ]
}

# Value of NAME in a dotenv file, as Hermes reads it: the last assignment wins,
# an `export ` prefix is allowed, and a quoted value loses its quotes. An unset
# or empty value prints nothing.
PLATFORM_ENV="${PLATFORM_ENV:-${HERMES_HOME}/.env}"
env_value() { # env_value <file> <NAME>
  [ -r "$1" ] || return 0
  local v
  v="$(sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=[[:space:]]*//p" "$1" 2>/dev/null | tail -n 1 | tr -d '\r')"
  case "$v" in
    \"*) v="${v#\"}"; v="${v%%\"*}" ;;
    \'*) v="${v#\'}"; v="${v%%\'*}" ;;
    \#*) v="" ;;   # `NAME=   # comment` is an empty value
    *) v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}" ;;
  esac
  printf '%s' "$v"
}

# Probes B and C only fit Telegram in long-polling mode (see the header). Prints
# the reason to skip them and returns 1, or returns 0 when they apply.
# Not covered: a Telegram token set only in config.yaml or the unit's own
# Environment=; those gateways are then treated as "not Telegram" (skip B, C),
# which errs toward not restarting.
telegram_polling_configured() {
  if [ ! -r "$PLATFORM_ENV" ]; then
    TG_SKIP_REASON="no readable $PLATFORM_ENV"; return 1
  fi
  if [ -z "$(env_value "$PLATFORM_ENV" TELEGRAM_BOT_TOKEN)" ]; then
    TG_SKIP_REASON="no Telegram bot token in $PLATFORM_ENV (no platform, or a platform that holds no :443 connection while idle)"
    return 1
  fi
  if [ -n "$(env_value "$PLATFORM_ENV" TELEGRAM_WEBHOOK_URL)" ]; then
    TG_SKIP_REASON="Telegram is in webhook mode (TELEGRAM_WEBHOOK_URL is set); it holds no outbound :443 connection while idle"
    return 1
  fi
  return 0
}

run_independent_probes() {
  # Both B and C must pass for the independent signal to read healthy. They
  # only mean something for Telegram long polling; otherwise skip them.
  local TG_SKIP_REASON=""
  if ! telegram_polling_configured; then
    log "probes B and C skipped: $TG_SKIP_REASON"
    return 0
  fi
  probe_b_connection && probe_c_log
}

if [ "$a_failed" -eq 1 ]; then
  # Option A actively said unhealthy. Skip B+C and treat as degraded —
  # but still re-check once to avoid bouncing on a transient blip.
  sleep "$RECHECK_SLEEP"
  if probe_a_status && run_independent_probes; then
    log "→ HEALTHY (recovered after re-check; probe-A blip)"
    exit 0
  fi
  log "→ DEGRADED (probe-A failed twice; restarting $SERVICE)"
  "${SYSTEMCTL[@]}" restart "$SERVICE" >> "$LOG_FILE" 2>&1 || \
    log "restart command failed"
  exit 10
fi

if run_independent_probes; then
  log "→ HEALTHY (uptime=${uptime_s}s)"
  exit 0
fi

# Single in-tick re-check: a poll-cycle blip can briefly drop the :443
# connection. Wait RECHECK_SLEEP and probe once more before restarting.
sleep "$RECHECK_SLEEP"
if run_independent_probes; then
  log "→ HEALTHY (recovered after re-check; independent-probe blip)"
  exit 0
fi

log "→ DEGRADED (independent probes failed twice; restarting $SERVICE)"
"${SYSTEMCTL[@]}" restart "$SERVICE" >> "$LOG_FILE" 2>&1 || \
  log "restart command failed"
exit 10
