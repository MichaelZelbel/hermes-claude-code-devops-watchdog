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

check "bare Read is allowed (logs must be readable)" \
  '[] if "Read" in rules["allow"] else ["Read missing from allow"]'

check "no Read/Edit rule starts with a single slash (that anchors at the settings file, not the filesystem root)" \
  '[r for _, r in allrules if re.match(r"(Read|Edit)\(/(?!/)", r)]'

check "no Bash rule ends in a space or = before the closing parenthesis (it would match one exact command)" \
  '[r for _, r in allrules if re.match(r"Bash\(.*[ =]\)$", r)]'

check "the Hermes secrets are denied in every layout" \
  '[w for w in ["Read(//opt/data/.env)","Read(//opt/data/auth.json)","Read(//home/*/.hermes/.env)","Read(//home/*/.hermes/**/.env)","Read(//home/*/.hermes/auth.json)","Read(//home/*/.hermes/**/auth.json)","Read(~/.hermes/.env)","Read(~/.hermes/**/.env)","Read(~/.hermes/auth.json)","Read(~/.hermes/**/auth.json)","Read(//**/.env)"] if w not in rules["deny"]]'

check "no secret path is allowed" \
  '[r for r in rules["allow"] if re.search(r"\.env|auth\.json|config\.yaml", r)]'

printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
