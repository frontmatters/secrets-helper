#!/usr/bin/env bash
# tests/pass.test.sh — the pass (gpg) backend for Linux and WSL.
#
# macOS keeps its keychains; elsewhere `pass` holds the same tiers as
# secrets-helper/<tier>/<NAME> in the password store. A value must never become
# an argument, and the commands that only exist for keychains say so instead of
# half-working. `pass` here is a stand-in backed by files, as `security` is in the
# other tests; tests/pass-real.test.sh runs the real one where it is installed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
nope() { FAIL=$((FAIL+1)); printf '  FAIL %s\n     %s\n' "$1" "${2:-}"; }
check(){ [[ "$2" == "$3" ]] && ok "$1" || nope "$1" "expected: $3
     actual:   $2"; }
contains(){ [[ "$2" == *"$3"* ]] && ok "$1" || nope "$1" "expected to contain: $3
     actual: $2"; }
lacks(){ [[ "$2" != *"$3"* ]] && ok "$1" || nope "$1" "must NOT contain: $3"; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/config.sh" <<'CFG'
TIER_NAMES=("dev-secrets" "prod-secrets")
TIER_POLICIES=("1" "2")
TIER_DESCS=("Dev tokens" "Infra")
CFG
chmod 600 "$WORK/config.sh"
export PASSWORD_STORE_DIR="$WORK/store"; mkdir -p "$PASSWORD_STORE_DIR"
echo "test@example.com" > "$PASSWORD_STORE_DIR/.gpg-id"
mkdir -p "$WORK/bin"
cat > "$WORK/bin/pass" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_ARGV_LOG:?}"
S="${PASSWORD_STORE_DIR:?}"
case "$1" in
  show) [[ -f "$S/$2.gpg" ]] || { echo "Error: $2 is not in the password store." >&2; exit 1; }; cat "$S/$2.gpg" ;;
  insert) p="${*: -1}"; mkdir -p "$(dirname "$S/$p.gpg")"; cat > "$S/$p.gpg" ;;
  rm) p="${*: -1}"; [[ -f "$S/$p.gpg" ]] || exit 1; rm -f "$S/$p.gpg" ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$WORK/bin/pass"
# Fail closed: a stand-in `security` that refuses, and a keychain dir in the temp dir,
# so a run that does not take the pass backend can never reach a real keychain.
printf '#!/bin/sh\necho "security must not run in the pass tests: $*" >&2\nexit 99\n' > "$WORK/bin/security"
chmod +x "$WORK/bin/security"
export SECRETS_KEYCHAIN_DIR="$WORK/kc"
export FAKE_ARGV_LOG="$WORK/argv.log"; : > "$FAKE_ARGV_LOG"
export SECRETS_HELPER_CONFIG="$WORK/config.sh" SECRETS_BACKEND=pass PATH="$WORK/bin:$PATH"
S() { bash bin/secrets "$@"; }

out=$(printf 'tok-123-value\n' | S add dev-secrets API_TOKEN 2>&1); rc=$?
check "add exits 0" "$rc" 0
contains "add confirms" "$out" "Added 'API_TOKEN' to 'dev-secrets'"
check "stored at secrets-helper/<tier>/<NAME>" "$(head -1 "$PASSWORD_STORE_DIR/secrets-helper/dev-secrets/API_TOKEN.gpg")" "tok-123-value"
lacks "the value never reaches an argument" "$(cat "$FAKE_ARGV_LOG")" "tok-123-value"
check "get prints the value" "$(S get dev-secrets API_TOKEN)" "tok-123-value"
out=$(S get dev-secrets MISSING 2>&1); rc=$?
check "get of a missing name fails" "$rc" 1
contains "and says so" "$out" "'MISSING' not found in 'dev-secrets'"
printf 'x\n' | S add dev-secrets OTHER >/dev/null 2>&1
check "list shows the names of one tier" "$(S list dev-secrets | tr '\n' ' ')" "API_TOKEN OTHER "
check "list of an empty tier is empty" "$(S list prod-secrets)" ""
: > "$FAKE_ARGV_LOG"
out=$(S gen prod-secrets DB_PASS --length 20 2>&1); rc=$?
check "gen exits 0" "$rc" 0
v="$(head -1 "$PASSWORD_STORE_DIR/secrets-helper/prod-secrets/DB_PASS.gpg")"
check "gen stores the requested length" "${#v}" 20
lacks "gen prints no value" "$out" "$v"
lacks "gen passes no value as an argument" "$(cat "$FAKE_ARGV_LOG")" "$v"
out=$(S gen prod-secrets DB_PASS 2>&1); rc=$?
check "gen never replaces without --force" "$rc" 1
out=$(S del dev-secrets OTHER 2>&1); rc=$?
check "del exits 0" "$rc" 0
check "del removed it" "$(S list dev-secrets | tr '\n' ' ')" "API_TOKEN "
out=$(S get nope-tier X 2>&1); rc=$?
check "an unknown tier is refused" "$rc" 1
contains "naming the tiers" "$out" "Available tiers: dev-secrets prod-secrets"
for c in "move dev-secrets prod-secrets API_TOKEN" "pull host" "backup x"; do
  # shellcheck disable=SC2086
  out=$(S $c 2>&1); rc=$?
  check "'${c%% *}' refuses on pass" "$rc" 1
  contains "'${c%% *}' says it is keychain-only" "$out" "macOS keychain"
done
mv "$PASSWORD_STORE_DIR/.gpg-id" "$WORK/gpg-id.off"
out=$(printf 'v\n' | S add dev-secrets NEW 2>&1); rc=$?
check "an uninitialised store is refused" "$rc" 1
contains "and says how to start it" "$out" "pass init"
mv "$WORK/gpg-id.off" "$PASSWORD_STORE_DIR/.gpg-id"

# Backend choice: Linux with pass -> pass; macOS -> keychain; SECRETS_BACKEND wins.
printf '#!/bin/sh\necho Linux\n' > "$WORK/bin/uname"; chmod +x "$WORK/bin/uname"
check "Linux with pass picks pass" "$(SECRETS_BACKEND="" S get dev-secrets API_TOKEN 2>&1)" "tok-123-value"
printf '#!/bin/sh\necho Darwin\n' > "$WORK/bin/uname"
out=$(SECRETS_BACKEND="" SECRETS_KEYCHAIN_DIR="$WORK/kc" S get dev-secrets API_TOKEN 2>&1)
lacks "macOS keeps the keychain" "$out" "tok-123-value"

# Linux without pass: one clear message, never a missing `security`.
printf '#!/bin/sh\necho Linux\n' > "$WORK/bin/uname"
mv "$WORK/bin/pass" "$WORK/pass.off"; hash -r
out=$(SECRETS_BACKEND="" S get dev-secrets API_TOKEN 2>&1); rc=$?
check "Linux without pass fails" "$rc" 1
contains "and says to install pass" "$out" "apt-get install pass"
lacks "without reaching security" "$out" "security must not run"
mv "$WORK/pass.off" "$WORK/bin/pass"; hash -r

echo "pass backend: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
