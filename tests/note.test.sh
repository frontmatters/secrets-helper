#!/usr/bin/env bash
# tests/note.test.sh — `secrets note` and `secrets list --notes`: what a secret is for,
# kept in the keychain item's comment.
#
# Runs against a real, throwaway keychain: the risk is in parsing what the real
# `security dump-keychain` prints, which a stand-in would only imitate. macOS only.
set -uo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin ]] || { echo "SKIP note tests: they need the macOS keychain"; exit 0; }
export SECRETS_BACKEND=keychain

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
nope() { FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [[ "$2" == "$3" ]] && ok "$1" || nope "$1" "expected: $3
     actual:   $2"; }
contains(){ [[ "$2" == *"$3"* ]] && ok "$1" || nope "$1" "expected to contain: $3
     actual: $2"; }
lacks(){ [[ "$2" != *"$3"* ]] && ok "$1" || nope "$1" "must NOT contain: $3"; }

WORK=$(mktemp -d)
KC="$WORK/keychains/dev-secrets.keychain-db"
# create-keychain adds the keychain to the user's search list; put the list back.
SEARCH=$(security list-keychains -d user | tr -d '"' | xargs)
cleanup() {
  security delete-keychain "$KC" 2>/dev/null
  # shellcheck disable=SC2086  # one argument per keychain path
  security list-keychains -d user -s $SEARCH
  rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WORK/keychains"
cat > "$WORK/config.sh" <<'EOF'
TIER_NAMES=("dev-secrets")
TIER_POLICIES=("1")
TIER_DESCS=("Dev tokens")
EOF
security create-keychain -p "" "$KC"

run() {
  ( export SECRETS_HELPER_CONFIG="$WORK/config.sh" SECRETS_KEYCHAIN_DIR="$WORK/keychains"
    ./bin/secrets "$@" </dev/null 2>&1 )
}
run_in() {
  local input="$1"; shift
  ( export SECRETS_HELPER_CONFIG="$WORK/config.sh" SECRETS_KEYCHAIN_DIR="$WORK/keychains"
    printf '%s' "$input" | ./bin/secrets "$@" 2>&1 )
}

echo "== secrets note =="

run_in 'value-one' add dev-secrets API_TOKEN >/dev/null
run_in 'value-two' add dev-secrets OTHER_TOKEN >/dev/null

check    "no note yet: prints nothing"               "$(run note dev-secrets API_TOKEN)" ""
out=$(run note dev-secrets API_TOKEN "Example API, read-only, used by deploy.sh")
contains "reports the note"                          "$out" "Noted 'API_TOKEN' in 'dev-secrets'"
check    "shows the note"                            "$(run note dev-secrets API_TOKEN)" "Example API, read-only, used by deploy.sh"
check    "keeps the value"                           "$(run get dev-secrets API_TOKEN)" "value-one"

run note dev-secrets API_TOKEN "Example API, rotated" >/dev/null
check    "replaces an earlier note"                  "$(run note dev-secrets API_TOKEN)" "Example API, rotated"
check    "still the same value"                      "$(run get dev-secrets API_TOKEN)" "value-one"
check    "one item, not a second one"                "$(run list dev-secrets | grep -c '^API_TOKEN$')" "1"

out=$(run note dev-secrets MISSING "text")
contains "refuses an unknown name"                   "$out" "'MISSING' not found in 'dev-secrets'"
out=$(run note dev-secrets API_TOKEN 'say "hi"')
contains "refuses a double quote"                    "$out" "printable ASCII"
out=$(run note dev-secrets API_TOKEN 'C:\path')
contains "refuses a backslash"                       "$out" "printable ASCII"
out=$(run note dev-secrets API_TOKEN "caf$(printf '\303\251')")
contains "refuses non-ASCII"                         "$out" "printable ASCII"
check    "a refused note leaves the old one"         "$(run note dev-secrets API_TOKEN)" "Example API, rotated"

echo "== secrets list --notes =="

out=$(run list dev-secrets --notes)
contains "lists the noted secret with its note"      "$out" "Example API, rotated"
contains "marks a secret without a note"             "$(grep OTHER_TOKEN <<<"$out")" " -"
lacks    "never shows a value"                       "$out" "value-one"
lacks    "never shows the other value"               "$out" "value-two"
check    "plain list is unchanged"                   "$(run list dev-secrets | xargs)" "API_TOKEN OTHER_TOKEN"

echo "== secrets add --note =="

out=$(run_in 'value-three' add dev-secrets THIRD_TOKEN --note "Example, account demo; used by tests")
contains "add stores the value"                      "$out" "Added 'THIRD_TOKEN' to 'dev-secrets'"
lacks    "no tip when a note was given"              "$out" "Tip:"
check    "add --note stores the note"                "$(run note dev-secrets THIRD_TOKEN)" "Example, account demo; used by tests"
check    "and the value"                             "$(run get dev-secrets THIRD_TOKEN)" "value-three"

run_in 'value-four' add dev-secrets THIRD_TOKEN >/dev/null
check    "a new value without --note keeps the note" "$(run note dev-secrets THIRD_TOKEN)" "Example, account demo; used by tests"
check    "and takes the new value"                   "$(run get dev-secrets THIRD_TOKEN)" "value-four"

out=$(run_in 'value-five' add dev-secrets FOURTH_TOKEN)
contains "without a note: a tip to add one"          "$out" "Tip: say what it is for"
out=$(run_in 'value-six' add dev-secrets FIFTH_TOKEN --note 'bad "quote"')
contains "add refuses a bad note"                    "$out" "printable ASCII"
check    "and stores nothing"                        "$(run list dev-secrets | grep -c '^FIFTH_TOKEN$')" "0"

echo
echo "note: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
