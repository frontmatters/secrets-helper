#!/usr/bin/env bash
# tests/add.test.sh — writing to a tier that macOS has locked.
#
# Every keychain but login starts locked after a reboot, and a new ssh session sees it locked
# too. `get` opens an auto-unlock tier (empty password) by itself; `add`, `gen` and `note`
# must do the same, or a write over ssh fails with "could not store" on a tier that needs
# no password at all. A protected tier must say it is locked, not that storing failed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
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
    # FAKE_LOCKED: a locked tier refuses writes until unlock-keychain opened it
    t="$(basename "${kc%.keychain-db}")"
    [[ " ${FAKE_LOCKED:-} " == *" $t "* && ! -f "$DIR/$t.open" ]] && { echo "security: User interaction is not allowed." >&2; exit 36; }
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
  show-keychain-info)
    t="$(basename "${kc%.keychain-db}")"
    [[ " ${FAKE_LOCKED:-} " == *" $t "* && ! -f "$DIR/$t.open" ]] && exit 36
    exit 0 ;;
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

echo "== secrets add on a locked tier =="

reset
out=$(FAKE_LOCKED="dev-secrets" run_in $'s3cret\n' add dev-secrets NEW_TOKEN)
contains "add opens a locked auto-unlock tier"        "$out" "Added 'NEW_TOKEN' to 'dev-secrets'"
check    "and the value is stored"                    "$(val dev-secrets NEW_TOKEN)" "s3cret"

reset
out=$(FAKE_LOCKED="dev-secrets" run gen dev-secrets NEW_PASSWORD)
contains "gen opens a locked auto-unlock tier"        "$out" "Generated 'NEW_PASSWORD' in 'dev-secrets'"

reset
out=$(FAKE_LOCKED="dev-secrets" run note dev-secrets NAS_PASSWORD "nas, admin")
lacks    "note opens a locked auto-unlock tier"       "$out" "Error"

reset
out=$(FAKE_LOCKED="prod-secrets" FAKE_HAS_PASSWORD="prod-secrets" run_in $'s3cret\n' add prod-secrets NEW_TOKEN)
contains "a locked protected tier says it is locked"  "$out" "'prod-secrets' is locked"
contains "and how to open it"                          "$out" "unlock prod-secrets"
check    "and nothing is stored"                      "$(val prod-secrets NEW_TOKEN)" ""

# An auto-unlock tier whose keychain was given a password anyway (setup accepts one): the
# empty-password unlock fails, and that must end in a message, not a silent exit.
reset
out=$(FAKE_LOCKED="dev-secrets" FAKE_HAS_PASSWORD="dev-secrets" run_in $'s3cret\n' add dev-secrets NEW_TOKEN); rc=$?
contains "add on a passworded auto tier says it is locked" "$out" "'dev-secrets' is locked"
check    "and exits 1"                                      "$rc" "1"
reset
out=$(FAKE_LOCKED="dev-secrets" FAKE_HAS_PASSWORD="dev-secrets" run gen dev-secrets NEW_PASSWORD)
contains "gen on a passworded auto tier says it is locked" "$out" "'dev-secrets' is locked"

reset
echo "OLD=v" >> "$WORK/keychains/dev-secrets.store"
out=$(FAKE_LOCKED="dev-secrets" run del dev-secrets OLD)
contains "del opens a locked auto-unlock tier"             "$out" "Deleted 'OLD' from 'dev-secrets'"

# Asking the keychain whether it is locked (show-keychain-info) opens a password dialog on a
# desktop, a second one after the write already failed. The error must come from the write.
reset; : > "$WORK/argv.log"
out=$(FAKE_LOCKED="prod-secrets" FAKE_HAS_PASSWORD="prod-secrets" run_in $'s3cret\n' add prod-secrets NEW_TOKEN)
lacks    "a failed write does not ask whether the tier is locked" "$(cat "$WORK/argv.log")" "show-keychain-info"

# A write that fails for another reason does not claim the tier is locked.
reset
out=$(FAKE_WRITE_FAILS_IN="dev-secrets" run_in $'s3cret\n' add dev-secrets NEW_TOKEN)
contains "another failure says it could not store"         "$out" "could not store 'NEW_TOKEN' in 'dev-secrets'"
lacks    "and does not say the tier is locked"             "$out" "'dev-secrets' is locked"

echo "== secrets add with a long value =="

# security -i reads lines of at most 4096 bytes; a longer value cannot be stored that way.
reset; : > "$WORK/argv.log"
long=$(printf 'a%.0s' {1..5000})
out=$(run_in "$long"$'\n' add dev-secrets LONG_KEY); rc=$?
contains "a value over 4 KB is refused with the reason"    "$out" "too long for the keychain (5000 bytes"
contains "and points to the alternative"                   "$out" "Long values"
check    "and exits 1"                                      "$rc" "1"
check    "and nothing is stored"                           "$(val dev-secrets LONG_KEY)" ""
lacks    "and the value never reached an argument"         "$(cat "$WORK/argv.log")" "aaaaaaaaaa"

reset
fits=$(printf 'b%.0s' {1..3900})
out=$(run_in "$fits"$'\n' add dev-secrets LONG_KEY)
check    "a value just under the limit is stored"          "$(val dev-secrets LONG_KEY)" "$fits"

echo; echo "add: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
