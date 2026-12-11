#!/usr/bin/env bash
# tests/gen.test.sh — `secrets gen`, a random password stored without ever being printed.
#
# The properties that matter: the value is in no output and no argument list, it has the
# requested length and character classes, and an existing secret is never replaced by accident.
set -uo pipefail
cd "$(dirname "$0")/.."
# These tests drive the keychain backend through a stand-in `security`, whatever OS runs them.
export SECRETS_BACKEND=keychain

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
nope() { FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [[ "$2" == "$3" ]] && ok "$1" || nope "$1" "expected: $3
     actual:   $2"; }
contains(){ [[ "$2" == *"$3"* ]] && ok "$1" || nope "$1" "expected to contain: $3
     actual: $2"; }
lacks(){ [[ "$2" != *"$3"* ]] && ok "$1" || nope "$1" "must NOT contain: $3"; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/config.sh" <<'EOF'
TIER_NAMES=("dev-secrets" "prod-secrets" "quarantine")
TIER_POLICIES=("1" "2" "2")
TIER_DESCS=("Dev tokens" "Infra" "Leaked, pending revocation")
EOF

# A `security` stand-in backed by one file per tier, so a move is observable.
cat > "$WORK/security" <<'EOF'
#!/usr/bin/env bash
DIR="${FAKE_KC_DIR:?}"
# `security -i`: commands on stdin, one per line, split as the real one does
# (shlex); each runs as its own call. Argument lists are recorded (not the
# inner calls), so a test can prove a value never reached one.
[[ -z "${FAKE_INNER:-}" ]] && printf '%s\n' "$*" >> "${FAKE_ARGV_LOG:-/dev/null}"
if [[ "${1:-}" == -i ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    args=()
    while IFS= read -r -d '' a; do args+=("$a"); done < <(printf '%s' "$line" | python3 -c 'import shlex,sys; sys.stdout.write("".join(a + "\0" for a in shlex.split(sys.stdin.read())))')
    [[ ${#args[@]} -gt 0 ]] && { FAKE_INNER=1 "$0" "${args[@]}" || exit $?; }
  done
  exit 0
fi
sub="$1"; shift
name=""; value=""; kc=""; want_value=0; prev=""
for a in "$@"; do
  case "$prev" in -s) name="$a" ;; -w) [[ "$sub" == add-generic-password ]] && value="$a" ;; esac
  [[ "$a" == -w && "$sub" != add-generic-password ]] && want_value=1
  [[ "$a" == *.keychain-db ]] && kc="$a"
  prev="$a"
done
store="$DIR/$(basename "${kc%.keychain-db}").store"
case "$sub" in
  find-generic-password)
    grep -q "^${name}=" "$store" 2>/dev/null || exit 44
    # FAKE_LOCKED names tiers that are locked until unlock-keychain opens them
    # (only with an empty password, unless FAKE_HAS_PASSWORD names the tier too)
    t="$(basename "${kc%.keychain-db}")"
    if (( want_value )) && [[ " ${FAKE_LOCKED:-} " == *" $t "* ]] && [[ ! -f "$DIR/$t.open" ]]; then exit 36; fi
    # `(( 0 ))` exits 1, and as the last command in this branch that would make a
    # successful lookup look like a failure. Guard it with an explicit exit.
    if (( want_value )); then sed -n "s/^${name}=//p" "$store"; fi
    exit 0
    ;;
  add-generic-password)
    # FAKE_WRITE_FAILS_IN names a tier whose writes fail (disk full, locked, ...).
    [[ "$(basename "${kc%.keychain-db}")" == "${FAKE_WRITE_FAILS_IN:-}" ]] && { echo "security: write failed" >&2; exit 36; }
    # FAKE_CORRUPT_WRITE stores something else, to prove verification catches it.
    [[ -n "${FAKE_CORRUPT_WRITE:-}" ]] && value="mangled"
    grep -v "^${name}=" "$store" > "$store.t" 2>/dev/null || true; mv "$store.t" "$store" 2>/dev/null || : > "$store"
    echo "${name}=${value}" >> "$store"
    ;;
  delete-generic-password)
    grep -v "^${name}=" "$store" > "$store.t" 2>/dev/null || true; mv "$store.t" "$store"
    ;;
  create-keychain) : > "$kc"; exit 0 ;;
  unlock-keychain)
    [[ "${FAKE_UNLOCK_FAILS:-0}" == 1 ]] && { echo "SecKeychainUnlock failed" >&2; exit 51; }
    t="$(basename "${kc%.keychain-db}")"
    [[ " ${FAKE_HAS_PASSWORD:-} " == *" $t "* ]] && exit 51
    : > "$DIR/$t.open"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORK/security"

run() {
  ( export SECRETS_HELPER_CONFIG="$WORK/config.sh" \
           SECRETS_KEYCHAIN_DIR="$WORK/keychains" \
           FAKE_KC_DIR="$WORK/keychains" \
           FAKE_ARGV_LOG="$WORK/argv.log" \
           PATH="$WORK:$PATH"
    ./bin/secrets "$@" </dev/null 2>&1 )
}
# run_in INPUT args...: the same, with INPUT on stdin (not a terminal)
run_in() {
  local input="$1"; shift
  ( export SECRETS_HELPER_CONFIG="$WORK/config.sh" \
           SECRETS_KEYCHAIN_DIR="$WORK/keychains" \
           FAKE_KC_DIR="$WORK/keychains" \
           FAKE_ARGV_LOG="$WORK/argv.log" \
           PATH="$WORK:$PATH"
    printf '%s' "$input" | ./bin/secrets "$@" 2>&1 )
}

reset() {
  rm -rf "$WORK/keychains"; mkdir -p "$WORK/keychains"
  for t in dev-secrets prod-secrets quarantine; do
    : > "$WORK/keychains/$t.keychain-db"
    : > "$WORK/keychains/$t.store"
  done
  echo "NAS_PASSWORD=hunter2" > "$WORK/keychains/dev-secrets.store"
}
val() { sed -n "s/^$2=//p" "$WORK/keychains/$1.store" 2>/dev/null; }

# A pbcopy stand-in that writes the clipboard to a file
printf '#!/usr/bin/env bash\ncat > "%s/clipboard"\n' "$WORK" > "$WORK/pbcopy"; chmod +x "$WORK/pbcopy"

echo "== secrets gen =="

reset; : > "$WORK/argv.log"
out=$(run gen dev-secrets NEW_PASSWORD)
v=$(val dev-secrets NEW_PASSWORD)
check    "stores 28 characters by default"            "${#v}" "28"
contains "reports name and tier"                      "$out" "Generated 'NEW_PASSWORD' in 'dev-secrets'"
lacks    "never prints the value"                     "$out" "$v"
lacks    "the value is in no argument list"           "$(cat "$WORK/argv.log")" "$v"
check    "has lower, upper and digits"                "$([[ $v =~ [a-z] && $v =~ [A-Z] && $v =~ [0-9] ]] && echo yes)" "yes"
check    "letters and digits only without --symbols"  "$([[ $v =~ ^[A-Za-z0-9]+$ ]] && echo yes)" "yes"

reset
out=$(run gen dev-secrets SYM --length 40 --symbols)
v=$(val dev-secrets SYM)
check    "--length sets the length"                   "${#v}" "40"
check    "--symbols adds at least one symbol"         "$([[ $v =~ [^A-Za-z0-9] ]] && echo yes)" "yes"
check    "no quote, backslash, backtick or space"     "$([[ $v == *[\"\'\\\`\ ]* ]] && echo bad || echo yes)" "yes"

reset
out=$(run gen dev-secrets NAS_PASSWORD)
check    "refuses to replace an existing secret"      "$(val dev-secrets NAS_PASSWORD)" "hunter2"
contains "says how to replace it"                     "$out" "--force"
out=$(run gen dev-secrets NAS_PASSWORD --force)
v=$(val dev-secrets NAS_PASSWORD)
check    "--force replaces it"                        "$([[ $v != hunter2 && ${#v} -eq 28 ]] && echo yes)" "yes"

reset
out=$(run gen dev-secrets SHORT --length 8);  contains "rejects a length under 12"  "$out" "12 to 128"
out=$(run gen dev-secrets BAD --length abc);  contains "rejects a non-number length" "$out" "12 to 128"
out=$(run gen nope-tier X);                   contains "rejects an unknown tier"     "$out" "nope-tier"
out=$(run gen dev-secrets);                   contains "needs a name"                "$out" "Usage"
check    "stores nothing on bad input"                "$(cat "$WORK/keychains/dev-secrets.store" | wc -l | tr -d ' ')" "1"

reset; rm -f "$WORK/clipboard"
out=$(run gen dev-secrets CLIPPED --clip)
check    "--clip puts exactly the stored value on the clipboard" "$(cat "$WORK/clipboard")" "$(val dev-secrets CLIPPED)"
lacks    "--clip still prints no value"               "$out" "$(val dev-secrets CLIPPED)"

v1=$(reset; run gen dev-secrets A >/dev/null; val dev-secrets A); v2=$(reset; run gen dev-secrets A >/dev/null; val dev-secrets A)
check    "two runs give different values"             "$([[ $v1 != "$v2" ]] && echo yes)" "yes"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
