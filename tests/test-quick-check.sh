#!/usr/bin/env bash
# quick-check.sh driven through the cases that matter, with a stub systemctl,
# ss and pgrep. No network, no real Hermes, no real systemd. Needs Linux (GNU
# date, stat). On Windows run it under WSL.
# The pause-file ownership cases need root. On a CI runner (no root, passwordless
# sudo) run this whole file again as root rather than skip them.
if [ "$(id -u)" != 0 ] && [ -z "${RERUN_AS_ROOT:-}" ] && command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
  exec sudo -n env RERUN_AS_ROOT=1 bash "$0"
fi
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/templates/quick-check.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }
W=""

new_world() {
  [ -n "$W" ] && rm -rf "$W"
  W="$(mktemp -d)"
  mkdir -p "$W/bin" "$W/stub" "$W/home/logs" "$W/state" "$W/log"
  export STUB_DIR="$W/stub"
  NOW="$(date +%s)"
  : > "$STUB_DIR/active"                                   # the unit is active
  date -u -d "@$((NOW-3600))" '+%Y-%m-%d %H:%M:%S UTC' > "$STUB_DIR/start"   # since an hour
  cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
cmd="${1:-}"
case "$cmd" in
  is-active) [ -f "$STUB_DIR/active" ] ;;
  show)
    case "$*" in
      *ActiveEnterTimestamp*) cat "$STUB_DIR/start" ;;
      *MainPID*) echo 4242 ;;
    esac ;;
  restart) echo "restart" >> "$STUB_DIR/calls" ;;
esac
STUB
  # ss -tnp state established: one outbound :443 line for the gateway when STUB_CONN is set.
  cat > "$W/bin/ss" <<'STUB'
#!/usr/bin/env bash
if [ -f "$STUB_DIR/conn" ]; then
  echo '0 0 10.0.0.5:51234 149.154.167.220:443 users:(("python3",pid=4242,fd=9))'
fi
echo '0 0 10.0.0.5:22 10.0.0.9:50000 users:(("sshd",pid=999,fd=4))'
STUB
  cat > "$W/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
echo 4242
STUB
  chmod +x "$W/bin/systemctl" "$W/bin/ss" "$W/bin/pgrep"
}
connected() { touch "$STUB_DIR/conn"; }     # the gateway holds an outbound :443 connection
handshake() {                               # "Connected to Telegram" logged 50 minutes ago (after the start)
  printf '%s INFO gateway.platforms.telegram: [Telegram] Connected to Telegram (polling mode)\n' \
    "$(date -u -d "@$((NOW-3000))" '+%Y-%m-%d %H:%M:%S')" > "$W/home/logs/agent.log"
}
envfile() { printf '%s\n' "$@" > "$W/home/.env"; }
run() { # run [VAR=value ...]  prints the exit code
  env PATH="$W/bin:$PATH" TZ=UTC HERMES_HOME="$W/home" HERMES_BIN="$W/nope" HERMES_USER="$(id -un)" \
      STATE_DIR="$W/state" LOG_FILE="$W/log/quick.log" PAUSE_FILE="$W/paused" \
      GRACE_SECONDS=120 RECHECK_SLEEP=0 "$@" \
      bash "$SCRIPT" >/dev/null 2>&1; echo $?
}
calls() { cat "$STUB_DIR/calls" 2>/dev/null; }
logged() { grep -q -- "$1" "$W/log/quick.log" 2>/dev/null; }

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; connected; handshake
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged "HEALTHY (uptime" && ok "1 Telegram polling, connection and handshake present: healthy, no restart" || bad "1 healthy polling" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; handshake
rc=$(run)
[ "$rc" = 10 ] && [ "$(calls)" = restart ] && ok "2 Telegram polling with no :443 connection is restarted (exit 10)" || bad "2 no connection" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; connected
printf '%s INFO gateway.run: gateway started\n' "$(date -u -d "@$((NOW-3000))" '+%Y-%m-%d %H:%M:%S')" > "$W/home/logs/agent.log"
rc=$(run)
[ "$rc" = 10 ] && [ "$(calls)" = restart ] && ok "3 Telegram polling with no handshake line in the log is restarted" || bad "3 no handshake" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; connected
printf '%s INFO [Telegram] Connected to Telegram (polling mode)\n' "$(date -u -d "@$((NOW-7200))" '+%Y-%m-%d %H:%M:%S')" > "$W/home/logs/agent.log"
rc=$(run)
[ "$rc" = 10 ] && ok "3b a handshake from before the last start does not count" || bad "3b stale handshake" "rc=$rc"

new_world; envfile 'DISCORD_BOT_TOKEN=xyz' 'DISCORD_ALLOWED_USERS=1'
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged "probes B and C skipped" && ok "4 a Discord-only gateway with no :443 connection and no Telegram line is not restarted" || bad "4 discord-only" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc' 'TELEGRAM_WEBHOOK_URL=https://bot.example.org/telegram' 'TELEGRAM_WEBHOOK_SECRET=s'
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged "webhook mode" && ok "5 Telegram in webhook mode is not restarted for lacking an outbound connection" || bad "5 webhook" "rc=$rc calls=$(calls)"

new_world
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged "probes B and C skipped" && ok "6 no .env at all: B and C skipped, unit state decides" || bad "6 no platform" "rc=$rc calls=$(calls)"

new_world; envfile 'export TELEGRAM_BOT_TOKEN="123:abc"'
rc=$(run)
[ "$rc" = 10 ] && ok "7 an export prefix and a quoted token still count as a Telegram token" || bad "7 export + quotes" "rc=$rc calls=$(calls)"

new_world; envfile "TELEGRAM_BOT_TOKEN='123:abc'  # my bot"
rc=$(run)
[ "$rc" = 10 ] && ok "7b a single-quoted token followed by a comment still counts" || bad "7b single quotes" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=' 'TELEGRAM_BOT_TOKEN_2=x'
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "8 an empty token is not configured" || bad "8 empty token" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=""'
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "8b a token of two quotes is not configured" || bad "8b quoted empty" "rc=$rc calls=$(calls)"

new_world; envfile '# TELEGRAM_BOT_TOKEN=123:abc'
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "8c a commented-out token is not configured" || bad "8c commented token" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc' 'TELEGRAM_WEBHOOK_URL='
rc=$(run)
[ "$rc" = 10 ] && ok "9 an empty TELEGRAM_WEBHOOK_URL leaves polling mode on" || bad "9 empty webhook url" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc' 'TELEGRAM_WEBHOOK_URL=   # not set yet'
rc=$(run)
[ "$rc" = 10 ] && ok "9b a webhook URL that is only a comment is empty" || bad "9b comment-only value" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc' "TELEGRAM_WEBHOOK_URL=''"
rc=$(run)
[ "$rc" = 10 ] && ok "9c a webhook URL of two single quotes is empty" || bad "9c quoted empty webhook" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc' 'TELEGRAM_BOT_TOKEN='
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "9d the last assignment wins: a later empty token switches Telegram off" || bad "9d last wins" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=' 'TELEGRAM_BOT_TOKEN=123:abc'
rc=$(run)
[ "$rc" = 10 ] && ok "9e the last assignment wins: a later token switches Telegram on" || bad "9e last wins" "rc=$rc"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; rm -f "$STUB_DIR/active"
rc=$(run)
[ "$rc" = 10 ] && [ "$(calls)" = restart ] && ok "10 an inactive unit is restarted whatever the platform" || bad "10 inactive unit" "rc=$rc calls=$(calls)"

new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; date -u -d "@$((NOW-10))" '+%Y-%m-%d %H:%M:%S UTC' > "$STUB_DIR/start"
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged "warm-up grace" && ok "11 inside the warm-up grace nothing is restarted" || bad "11 grace" "rc=$rc calls=$(calls)"

# Pause file (2026-12-09)
new_world; envfile 'TELEGRAM_BOT_TOKEN=123:abc'; rm -f "$STUB_DIR/active"; touch "$W/paused"
rc=$(run)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && logged PAUSED && ok "12 a fresh pause file: one log line, exit 0, even for a stopped unit" || bad "12 paused" "rc=$rc calls=$(calls)"

new_world; rm -f "$STUB_DIR/active"; touch -d "@$((NOW-90000))" "$W/paused"
rc=$(run)
[ "$rc" = 10 ] && [ "$(calls)" = restart ] && logged "older than" && ok "13 a pause older than PAUSE_MAX_SECONDS is logged and ignored" || bad "13 expired pause" "rc=$rc calls=$(calls)"

new_world; rm -f "$STUB_DIR/active"; touch -d "@$((NOW-90000))" "$W/paused"
rc=$(run PAUSE_MAX_SECONDS=200000)
[ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "13b PAUSE_MAX_SECONDS is configurable" || bad "13b max seconds" "rc=$rc calls=$(calls)"

new_world; rm -f "$STUB_DIR/active"; : > "$W/real"; ln -s "$W/real" "$W/paused"
rc=$(run)
[ "$rc" = 10 ] && ok "13c a pause file that is a symlink, even to a regular file, is ignored" || bad "13c symlink pause" "rc=$rc"

new_world; rm -f "$STUB_DIR/active"; touch "$W/real"; ln "$W/real" "$W/paused"
rc=$(run)
[ "$rc" = 10 ] && logged "hard links" && ok "13d a pause file with a second hard link is ignored" || bad "13d hard-linked pause honoured" "rc=$rc"

if [ "$(id -u)" = 0 ]; then
  new_world; rm -f "$STUB_DIR/active"; touch "$W/paused"; chmod 777 "$W"
  rc=$(run)
  [ "$rc" = 10 ] && logged "pause directory" && ok "14c as root, a pause file in a directory others can write is ignored" || bad "14c writable directory" "rc=$rc"
  new_world; rm -f "$STUB_DIR/active"; touch "$W/paused"; chown 12345 "$W/paused"
  rc=$(run)
  [ "$rc" = 10 ] && logged "not owned by root" && ok "14 as root, a pause file the Hermes user owns is ignored" || bad "14 non-root pause honoured by root" "rc=$rc"
  new_world; rm -f "$STUB_DIR/active"; touch "$W/paused"
  rc=$(run)
  [ "$rc" = 0 ] && [ -z "$(calls)" ] && ok "14b as root, a root-owned pause file is honoured" || bad "14b root pause ignored" "rc=$rc"
else
  printf '  skip 14 not root: pause-file ownership cannot be simulated\n'
fi

rm -rf "$W"
printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
