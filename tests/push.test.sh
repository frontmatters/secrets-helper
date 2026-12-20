#!/usr/bin/env bash
# tests/push.test.sh — `secrets push`.
#
# Two machines, both faked: a stand-in `security` keeps each keychain as a file, and
# the stand-in ssh runs the script push sends with the OTHER machine's HOME, USER and
# keychains. So the remote half is exercised as written, not re-implemented here.
# What matters: only missing items travel, nothing there is overwritten, both sides
# are compared afterwards, and a value never reaches an argument or the output.

set -uo pipefail
cd "$(dirname "$0")/.."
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
HERE="$WORK/here"; THERE="$WORK/there"

cat > "$WORK/config.sh" <<'EOF'
TIER_NAMES=("dev-secrets" "prod-secrets" "quarantine")
TIER_POLICIES=("1" "1" "1")
TIER_DESCS=("Dev tokens" "Infra" "LEAKED credentials pending revocation")
EOF

# A `security` stand-in. Each keychain is <dir>/<tier>.store with "acct<TAB>name<TAB>value"
# lines; <tier>.pw holds its password (none: empty); <tier>.open marks it unlocked.
cat > "$WORK/security" <<'EOF'
#!/usr/bin/env bash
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
acct=""; name=""; value=""; pw=""; kc=""; want=""; prev=""
for a in "$@"; do
  case "$prev" in -a) acct="$a" ;; -s) name="$a" ;; -p) pw="$a" ;; -w) [[ "$sub" == add-generic-password ]] && value="$a" ;; esac
  [[ "$a" == -w && "$sub" == find-generic-password ]] && want=w
  [[ "$a" == -g ]] && want=g
  [[ "$a" == *.keychain-db ]] && kc="$a"
  prev="$a"
done
base="${kc%.keychain-db}"; store="$base.store"; t=$(basename "$base")
is_open() { [[ ! -s "$base.pw" || -f "$base.open" ]]; }
case "$sub" in
  dump-keychain)
    while IFS=$'\t' read -r a n v; do
      printf 'keychain: "%s"\nclass: "genp"\nattributes:\n    "acct"<blob>="%s"\n    "svce"<blob>="%s"\n' "$kc" "$a" "$n"
    done < "$store" ;;
  find-generic-password)
    line=$(awk -F'\t' -v a="$acct" -v n="$name" '$1 == a && $2 == n' "$store")
    [[ -n "$line" ]] || exit 44
    [[ -z "$want" ]] && exit 0
    is_open || { echo "security: User interaction is not allowed." >&2; exit 36; }
    v=$(cut -f3- <<<"$line")
    if [[ "$want" == w ]]; then printf '%s\n' "$v"
    elif [[ "$v" == *[\"\\]* ]]; then printf 'password: 0x%s  "..."\n' "$(printf '%s' "$v" | xxd -p | tr -d '\n' | tr a-f A-F)" >&2
    else printf 'password: "%s"\n' "$v" >&2; fi ;;
  add-generic-password)
    is_open || { echo "security: User interaction is not allowed." >&2; exit 36; }
    if awk -F'\t' -v a="$acct" -v n="$name" '$1 == a && $2 == n {f=1} END {exit !f}' "$store"; then
      # -U replaces an existing item, as the real one does; without it the add fails.
      [[ " $* " == *" -U "* ]] || { echo "security: The specified item already exists in the keychain." >&2; exit 45; }
      awk -F'\t' -v a="$acct" -v n="$name" '!($1 == a && $2 == n)' "$store" > "$store.t" && mv "$store.t" "$store"
    fi
    printf '%s\t%s\t%s\n' "$acct" "$name" "$value" >> "$store" ;;
  delete-generic-password) ;;
  unlock-keychain)
    [[ "$pw" == "$(cat "$base.pw" 2>/dev/null)" ]] || exit 51
    : > "$base.open" ;;
  show-keychain-info) is_open || exit 36 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORK/security"

# The stand-in ssh: a new session on the other machine, so every keychain there starts
# locked, and the script runs with that machine's HOME and USER.
cat > "$WORK/ssh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -- ]] && shift
host="$1"; shift
printf '%s\n' "$*" >> "${FAKE_SSH_LOG:-/dev/null}"
[[ "${FAKE_UNREACHABLE:-0}" == 1 ]] && { echo "ssh: connect to host $host port 22: Operation timed out" >&2; exit 255; }
rm -f "$FAKE_THERE"/Library/Keychains/*.open
HOME="$FAKE_THERE" USER=them FAKE_ARGV_LOG="$FAKE_THERE_ARGV" exec sh -c "$1"
EOF
chmod +x "$WORK/ssh"

reset() {
  rm -rf "$HERE" "$THERE" "$WORK"/*.log
  mkdir -p "$HERE/Library/Keychains" "$THERE/Library/Keychains"
  for t in dev-secrets prod-secrets quarantine; do
    : > "$HERE/Library/Keychains/$t.keychain-db"; : > "$HERE/Library/Keychains/$t.store"
    : > "$THERE/Library/Keychains/$t.keychain-db"; : > "$THERE/Library/Keychains/$t.store"
  done
}
here()  { printf '%s\t%s\t%s\n' "$USER" "$2" "$3" >> "$HERE/Library/Keychains/$1.store"; }
there() { printf 'them\t%s\t%s\n' "$2" "$3" >> "$THERE/Library/Keychains/$1.store"; }
val_there() { awk -F'\t' -v n="$2" '$1 == "them" && $2 == n { print $3 }' "$THERE/Library/Keychains/$1.store"; }

run() {
  ( export SECRETS_HELPER_CONFIG="$WORK/config.sh" \
           SECRETS_KEYCHAIN_DIR="$HERE/Library/Keychains" \
           SECRETS_SSH="$WORK/ssh" \
           FAKE_THERE="$THERE" \
           FAKE_THERE_ARGV="$WORK/there-argv.log" \
           FAKE_ARGV_LOG="$WORK/here-argv.log" \
           FAKE_SSH_LOG="$WORK/ssh.log" \
           PATH="$WORK:$PATH"
    ./bin/secrets push "$@" </dev/null 2>&1 )
}

TRICKY='q"uo\te $HOME `id` '"'"'s'

echo "== secrets push =="

reset
here dev-secrets SHARED same-on-both;  there dev-secrets SHARED same-on-both
here dev-secrets NEW_TOKEN s3cret-one
here dev-secrets TRICKY "$TRICKY"
here dev-secrets PER_HOST value-here;  there dev-secrets PER_HOST value-there
there dev-secrets ONLY_THERE kept
out=$(run otherhost dev-secrets); rc=$?
contains "it says what is missing on the other machine"   "$out" "missing on otherhost: 2"
check    "a missing item arrives with its value"          "$(val_there dev-secrets NEW_TOKEN)" "s3cret-one"
check    "a value with quotes, \\, \$ and backticks arrives exactly" "$(val_there dev-secrets TRICKY)" "$TRICKY"
check    "an item that is there with another value is left alone" "$(val_there dev-secrets PER_HOST)" "value-there"
contains "and it is named as different"                  "$out" "different value on otherhost (left alone): PER_HOST"
contains "an item only there is kept and named"          "$out" "only on otherhost (left alone): ONLY_THERE"
contains "both sides are compared afterwards"            "$out" "added: 2, same on both: 3, different: 1, still missing on otherhost: 0"
check    "and it exits 0"                                "$rc" "0"
lacks    "no value is printed"                           "$out" "s3cret-one"
lacks    "no value reached an argument here"             "$(cat "$WORK/here-argv.log")" "s3cret-one"
lacks    "no value reached an argument there"            "$(cat "$WORK/there-argv.log")" "s3cret-one"
lacks    "no value was in the script sent over ssh"      "$(cat "$WORK/ssh.log")" "s3cret-one"

out=$(run otherhost dev-secrets)
contains "a second run finds nothing to do"              "$out" "complete"

# A lowercase name sorts differently per locale; comm must not take it for missing.
reset
here dev-secrets brick-host h; there dev-secrets brick-host h
here dev-secrets ZZ_NEW n
out=$(LC_ALL=en_US.UTF-8 run otherhost dev-secrets)
contains "names in mixed case are compared in one collation" "$out" "missing on otherhost: 1"
lacks    "and a shared lowercase name is not taken for missing" "$out" "already there"

# An empty tier must not end the run: the default push covers every tier.
reset
here prod-secrets DB_PASSWORD hunter2
out=$(run otherhost dev-secrets prod-secrets); rc=$?
contains "an empty tier is reported, not fatal"          "$out" "here 0, on otherhost 0"
check    "and the next tier is still pushed"             "$(val_there prod-secrets DB_PASSWORD)" "hunter2"
check    "and it exits 0"                                "$rc" "0"

echo "== a protected tier on the other machine =="

reset
here prod-secrets DB_PASSWORD hunter2
printf 'their-password' > "$THERE/Library/Keychains/prod-secrets.pw"
out=$(run otherhost prod-secrets); rc=$?
contains "without a terminal to ask, the tier is skipped" "$out" "did not unlock on otherhost"
check    "nothing is written"                            "$(val_there prod-secrets DB_PASSWORD)" ""
check    "and it exits 1"                                "$rc" "1"
lacks    "an unlock never puts a password in an argument there" "$(cat "$WORK/there-argv.log")" "unlock-keychain -p"

echo "== what is not pushed =="

reset
here dev-secrets LONG_KEY "$(printf 'k%.0s' {1..5000})"
printf 'otheruser\tBOT_TOKEN\tother-account\n' >> "$HERE/Library/Keychains/dev-secrets.store"
out=$(run otherhost dev-secrets)
contains "a value too long for the keychain is skipped with the way out" "$out" "LONG_KEY (too long for the keychain"
check    "and not written"                               "$(val_there dev-secrets LONG_KEY)" ""
contains "an item under another account is counted, not pushed" "$out" "1 item(s) here under another account"

reset
here quarantine LEAKED leaked-value
out=$(run otherhost quarantine)
contains "a quarantine tier is never pushed"             "$out" "pending revocation"
check    "and nothing travels"                           "$(val_there quarantine LEAKED)" ""

reset
rm "$THERE/Library/Keychains/prod-secrets.keychain-db"
here prod-secrets DB_PASSWORD hunter2
out=$(run otherhost prod-secrets)
contains "a tier missing there says how to create it"     "$out" "create-tier prod-secrets"

reset
here dev-secrets NEW_TOKEN s3cret-one
out=$(FAKE_UNREACHABLE=1 run otherhost dev-secrets); rc=$?
contains "an unreachable host says so"                   "$out" "cannot reach otherhost"
check    "and exits 1"                                   "$rc" "1"

out=$(run -oProxyCommand=x dev-secrets); rc=$?
contains "a host that looks like an ssh option is refused" "$out" "is not a host name"

echo; echo "push: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
