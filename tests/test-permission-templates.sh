#!/usr/bin/env bash
# The Claude Code permission templates, checked for the mistakes that made them
# protect nothing (2026-12-09): a single leading slash is not the filesystem root
# in Claude Code path rules, `Read()` is undocumented, and a Bash rule without a
# trailing `*` matches one exact command only. No network. Needs python3.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }

if ! command -v python3 >/dev/null 2>&1; then printf '  skip python3 not installed\n'; exit 0; fi

check() { # check <label> <python expression over `rules` (dict) and `t` (file name)>
  local label="$1" expr="$2" f out
  for f in "$HERE"/templates/claude-settings.*.example.json; do
    out="$(python3 -I - "$f" <<PY 2>&1
import json, re, sys
path = sys.argv[1]
d = json.load(open(path, encoding="utf-8"))
rules = d["permissions"]
allrules = [(k, r) for k in ("allow", "ask", "deny") for r in rules.get(k, [])]
bad = $expr
if bad:
    print("; ".join(bad)); sys.exit(1)
PY
)" && ok "$label ($(basename "$f"))" || bad "$label ($(basename "$f"))" "$out"
  done
}

check "parses and has allow, ask and deny lists" \
  '[k for k in ("allow","ask","deny") if not isinstance(rules.get(k), list)]'

check "no empty Read() or other empty-parentheses rule" \
  '[r for _, r in allrules if re.fullmatch(r"\w+\(\s*\)", r)]'

check "reads are limited by the block, not by a Read allow: blockReadsOutsideWorkingDirectories is true" \
  '[] if rules.get("blockReadsOutsideWorkingDirectories") is True else ["blockReadsOutsideWorkingDirectories is not true"]'

check "no broad Read allow (bare Read, Read(**), Read(//**), Read(~/**) approve reads anywhere; the templates need no Read allow at all)" \
  '[r for r in rules["allow"] if r == "Read" or r.startswith("Read(")]'

check "additionalDirectories lists only log folders, never a whole home, data or system folder" \
  '[w for w in ["~/.hermes","/opt/data","~","~/","/","//","/home","/root","/opt","/proc","/etc","/var"] if w in rules.get("additionalDirectories", [])] + ([] if rules.get("additionalDirectories") else ["additionalDirectories missing"]) + [x for x in rules.get("additionalDirectories", []) if not x.rstrip("/").endswith("logs")]'

# shellcheck disable=SC2016  # the python expression is meant literal
check "the comment names the minimum Claude Code version and where additionalDirectories must live" \
  '[] if "v2.1.257" in d["$comment"] and "USER settings" in d["$comment"] and "--add-dir" in d["$comment"] else ["comment missing version or additionalDirectories placement"]'

# shellcheck disable=SC2016  # the python expression is meant literal
check "the comment does not claim that Read denies skip cat" \
  '["wrong claim in comment"] if "not a Bash command such as cat" in d["$comment"] else []'

check "no Read/Edit rule starts with a single slash (that anchors at the settings file, not the filesystem root)" \
  '[r for _, r in allrules if re.match(r"(Read|Edit)\(/(?!/)", r)]'

check "no Bash rule ends in a space or = before the closing parenthesis (it would match one exact command)" \
  '[r for _, r in allrules if re.match(r"Bash\(.*[ =]\)$", r)]'

check "the Hermes secrets and private data are denied in every layout (Docker /opt/data, any user's ~/.hermes, this user's ~/.hermes)" \
  '[root + "/" + f for root in ("//opt/data", "//home/*/.hermes", "~/.hermes") for f in (".env","auth.json","config.yaml","vault.key","creds.json","mcp.json","webhook_subscriptions.json","state.db",".op.env","google_oauth_pending.json") if "Read(%s/%s)" % (root, f) not in rules["deny"] or "Read(%s/**/%s)" % (root, f) not in rules["deny"]] + [root + "/" + g for root in ("//opt/data", "//home/*/.hermes", "~/.hermes") for g in ("*.db","*.sqlite*","sessions/**","auth/**","auth.json.*","browser-profile/**","webapp/**","pairing/**","whatsapp/**","matrix/**","backend_migration/**") if "Read(%s/%s)" % (root, g) not in rules["deny"]] + [w for w in ["Read(//**/.env)","Read(//**/config.yaml)","Read(~/.ssh/**)","Read(//home/*/.ssh/**)","Read(~/.claude/.credentials.json)","Read(//proc/**)","Bash(printenv*)"] if w not in rules["deny"]]'

check "the token, secret and credential patterns are anchored (an unanchored ** pattern matches only under the settings folder)" \
  '[r for r in rules["deny"] if re.match(r"Read\(\*\*", r)]'

check "no secret path is allowed" \
  '[r for r in rules["allow"] if re.search(r"\.env|auth\.json|config\.yaml", r)]'

check "no wildcard in a Bash allow rule (a wildcard after a flag lets anything be appended, and head/cat/grep * read the denied secrets)" \
  '[r for r in rules["allow"] if r.startswith("Bash(") and "*" in r]'

check "the ask list does not cover a command the allow list names (ask beats allow)" \
  '[a + " is shadowed by " + k for a in rules["allow"] if a.startswith("Bash(") for k in rules["ask"] if k.startswith("Bash(") and re.fullmatch(re.escape(k[5:-1]).replace(r"\*", ".*"), a[5:-1])]'

check "Bash denies for the usual bypasses (privilege, shell -c, absolute rm, crontab, env, reboot)" \
  '[w for w in ["Bash(sudo *)","Bash(doas *)","Bash(crontab *)","Bash(env *)","Bash(bash -c *)","Bash(sh -c *)","Bash(/bin/rm *)","Bash(/usr/bin/rm *)","Bash(reboot *)"] if w not in rules["deny"]]'

check "Bash denies for cat, head, tail, grep on .env, auth.json and config.yaml" \
  '[c + " " + p for c in ("cat","head","tail","grep") for p in (".env","auth.json","config.yaml") if "Bash(%s *%s*)" % (c, p) not in rules["deny"]]'

check "Edit denies cover the Hermes secrets and ~/.claude" \
  '[w for w in ["Edit(//opt/data/.env)","Edit(//home/*/.hermes/.env)","Edit(~/.hermes/.env)","Edit(~/.hermes/auth.json)","Edit(//home/*/.hermes/auth.json)","Edit(~/.hermes/config.yaml)","Edit(~/.claude/**)","Edit(//**/.env)"] if w not in rules["deny"]]'

# shellcheck disable=SC2016  # the python expression is meant literal
check "the comment says a Bash deny list is a speed bump, not a sandbox" \
  '[] if "speed bump" in d["$comment"] and "bypassPermissions" in d["$comment"] else ["comment missing"]'

printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
