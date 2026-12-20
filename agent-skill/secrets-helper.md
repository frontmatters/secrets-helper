# secrets-helper — Password Management for AI Agents

This document teaches you how to use `secrets-helper`, a tiered macOS Keychain wrapper. When this tool is installed on the user's machine, you should use it as the **single source of truth** for API tokens, credentials, and signing keys — not `.env` files, not chat, not memory.

## What `secrets-helper` is

`secrets-helper` is a thin CLI on top of macOS Keychain. It stores secrets across multiple keychains ("tiers"), each with a different security policy. Users configure tiers during setup; you discover them at runtime.

**The user's threat model:** different secrets need different friction. A dev API key should be readable without prompting (ergonomics). A production deploy token should require a session unlock (caution). A signing certificate should prompt every time (paranoia). One keychain can't satisfy all three — hence tiers.

## When to use this skill

Activate this skill when the user (or your task) involves:

- **Reading credentials** to authenticate to an external service (GitHub, Anthropic, OpenAI, cloud providers, internal APIs)
- **Storing a new credential** the user has just received or generated
- **Looking for an existing token** ("the GitHub token", "my Anthropic key")
- **Mentions of `.env` files** for secret storage on macOS — redirect the user to keychain-based storage
- **Auditing how secrets are stored** in a project

Do **not** activate when:
- The user is on Linux/Windows (this tool is macOS-only)
- The "secret" is non-sensitive config (URL, port, feature flag) — `.env` is fine for that
- The tool is not installed (check first — see Detection below)

## Detection — is `secrets-helper` available?

Always verify before using. If absent, fall back gracefully (ask user, suggest installing, do not invent commands).

```bash
command -v secrets >/dev/null 2>&1 && echo "installed" || echo "missing"
```

If missing, suggest the user install it from their `secrets-helper` repo (`./setup.sh`) before proceeding.

## The tier model

Each tier maps to one macOS keychain with one of three policies:

| Policy | Behavior | Typical contents |
|--------|----------|------------------|
| `auto-unlock` | Always accessible once user is logged in. No prompts. | Dev API keys, AI tool tokens, low-risk credentials. **Safe for agents to read silently.** |
| `session` | Unlocked once per shell session, locks on sleep or after 1h idle. | Production credentials, deploy tokens, infrastructure access. **May prompt user.** |
| `prompt` | Asks for password every access. | Code signing, app passwords, high-risk credentials. **Will prompt user — do not call without explicit user request.** |

Tier names are user-defined. Common defaults: `dev-secrets`, `prod-secrets`, `signing-secrets` — but never assume; always discover.

## Discovery flow

Before reading any secret, run discovery. This is cheap and prevents guessing.

```bash
# 1. List configured tiers and their policies
secrets tiers

# 2. List secrets in a specific tier (returns service names, not values)
secrets list dev-secrets
```

When the user asks for "the GitHub token", search across tiers:

```bash
for tier in $(secrets tiers | tail -n +2 | awk '{print $1}'); do
    secrets list "$tier" 2>/dev/null | grep -i github && echo "  found in: $tier"
done
```

## Reading a secret

```bash
$(secrets get <tier> <name>)   # only inside the command that uses the value
```

**Critical security rules** when consuming the value:

1. **Never run `secrets get` on its own, and never `echo` the value.** Its output IS the secret: whatever your shell tool prints lands in the conversation transcript and its logs. Only ever use it inside `$(...)` that feeds the consuming command.
2. **Hand the value over without putting it in an argument list.** Arguments are visible to anyone listing processes (`ps`). For curl, pass the header through a file descriptor:
   ```bash
   curl -K <(printf 'header = "Authorization: token %s"\n' "$(secrets get dev-secrets GITHUB_TOKEN)") https://api.github.com/user
   ```
   (`printf` is a shell builtin, so the value never becomes a process argument.)
3. **Do not assign to environment variables** unless strictly necessary. If you must, scope tightly:
   ```bash
   GITHUB_TOKEN=$(secrets get dev-secrets GITHUB_TOKEN) gh repo list  # scoped to one command
   ```
   Avoid `export GITHUB_TOKEN=...` which leaks to all subsequent processes.
4. **Do not write the value to a file** — not `.env`, not a config file, not a temp file. The keychain IS the storage.
5. **Do not pass the value as a function argument** that gets logged. Many shells log argv to history.
6. **Never include the value in commit messages, git diffs, error messages, or chat output**, even when debugging.

## Adding a new secret

When the user gives you a new token (paste in chat, file, or generate workflow):

1. **Confirm the tier with the user** before storing. Defaults vary; security policy matters:
   - Dev tools / API keys for AI: `auto-unlock` tier
   - Production / deploy: `session` tier
   - Signing / Apple / high-risk: `prompt` tier
2. **Let the user type the value.** Ask them to run, in their own terminal:
   ```bash
   secrets add <tier> <NAME> --note "Service, account, scope; used by ..."   # asks for the value, hidden
   ```
   The value is never an argument (`secrets add <tier> <NAME> <VALUE>` is refused). If it is in a file: `secrets add <tier> <NAME> < file`. Do not store a token the user pasted into chat on their behalf without saying that it is now in the transcript and should be rotated.

   For a **new** account password, the agent may generate it itself, because nobody has to type it:
   ```bash
   secrets gen <tier> <NAME> [--length N] [--symbols] [--clip] [--note "what it is for"]
   ```
   The value is never printed. `--clip` puts it on the clipboard so the user pastes it into the
   signup form; the agent never fills a password field itself. `gen` refuses to replace an existing
   secret unless `--force` is given: an existing value may be the only copy of a live login.
3. **Naming convention**: UPPER_SNAKE_CASE, and always the service **and the account** it belongs to:
   `<SERVICE>_<KIND>_<ACCOUNT>` (`GITHUB_TOKEN_WORK`, `CLOUDFLARE_DNS_TOKEN_ACME`, `STRIPE_SECRET_KEY_PROD`).
   People often hold tokens for several accounts at one service; a bare `CLOUDFLARE_API_KEY` or
   `NETLIFY_TOKEN` leaves the next agent guessing which account it can reach.
4. **Suggest the user clear the source**: if they pasted the token in chat, suggest scrolling that out of view; if it was in a file, suggest deleting the file after `secrets add` succeeds.
5. **Verify the write** with `secrets get` — but pipe through a length check, not a print:
   ```bash
   v=$(secrets get <tier> <NAME>); echo "stored: ${#v} chars"; unset v
   ```
6. **Record what it is for** right away (or pass `--note` to `add`), so the name still makes sense a year later:
   `secrets note <tier> <NAME> "Service, account, scope; used by <script or host>"`.
   Printable ASCII, no `"` or `\`. Before asking for a credential, `secrets list <tier> --notes`
   shows what is already there.

## Listing and managing

```bash
secrets tiers                     # show all configured tiers + policies
secrets list <tier>               # show service names in a tier (no values)
secrets list <tier> --notes       # names with what each is for (no values)
secrets note <tier> <NAME> "..."  # record what a secret is for: service, account, scope, used by
secrets del <tier> <name>         # delete a secret (irreversible)
secrets move <from> <to> <name>   # promote a secret to another tier
secrets create-tier <tier>        # create the keychain for a configured tier
secrets lock <tier>               # manually lock a keychain
secrets unlock <tier>             # manually unlock (prompts for password)
secrets help                      # built-in usage
secrets --version                 # check installed version
```

## Across machines

```bash
secrets remote-list <host> <tier>            # names on another machine, no values
secrets pull <host> <tier> <NAME>            # copy one secret here
secrets pull <host> <tier> 'PREFIX_*'        # or a whole family
secrets push <host> [<tier>...]              # copy what the other machine is missing
```

Value goes keychain → ssh → keychain: it is never written to a file and never
printed, so it cannot end up in a transcript. Existing local keys are skipped
unless `--force`.

This only reaches `auto-unlock` tiers. A protected tier cannot be unlocked over
ssh at all, and `pull` will say so rather than half-work. If the user asks you to
pull from a protected tier, tell them it has to be done by hand on that machine —
do not suggest ways around the keychain password.

`push` is the other direction, for whole tiers: it adds only what is missing there,
never overwrites an item that exists (a different value may be a token per host), and
compares both sides by hash afterwards. A protected tier needs its password on both
machines, so `push` asks for them in a terminal: let the user run it in their own
terminal, never type or pass a keychain password for them. Values over about 4 KB are
skipped; see "Long values" in the README.

**Do not offer `pull` or `push` as a way to spread credentials widely.** Each copy is
another place to compromise. Pull the one key the task needs.

## Common workflows

### GitHub authentication
```bash
# Multi-account: one name per account (GITHUB_TOKEN_WORK, GITHUB_TOKEN_PERSONAL);
# see which exist with: secrets list dev-secrets

# In a curl call (preferred): the header through a file descriptor, not argv
curl -K <(printf 'header = "Authorization: token %s"\n' "$(secrets get dev-secrets GITHUB_TOKEN_WORK)") https://api.github.com/user

# With gh CLI (one-shot env var)
GH_TOKEN=$(secrets get dev-secrets GITHUB_TOKEN) gh repo list
```

### Anthropic / OpenAI / LLM APIs
```bash
ANTHROPIC_API_KEY=$(secrets get dev-secrets ANTHROPIC_API_KEY) claude "..."
OPENAI_API_KEY=$(secrets get dev-secrets OPENAI_API_KEY) python my_script.py
```

### Cloud / production credentials (session tier)
```bash
# May prompt for keychain password if locked
HCLOUD_TOKEN=$(secrets get prod-secrets HCLOUD_TOKEN) hcloud server list
```

### Signing (prompt tier — only on explicit user request)
```bash
# Will ALWAYS prompt — only run when user has asked for a signing operation
APPLE_APP_PASSWORD=$(secrets get signing-secrets APPLE_APP_PASSWORD) xcrun notarytool submit ...
```

## Troubleshooting

| Symptom | Cause | Resolution |
|---------|-------|------------|
| `command not found: secrets` | Tool not installed or not in PATH | Ask user to run `secrets-helper/setup.sh` and add `bin/` to PATH |
| `Error: unknown tier 'X'` | Tier not configured | Run `secrets tiers` to see configured tiers; may need different name |
| Keychain prompts for password | Tier is `session` or `prompt` policy and is locked | Either run `secrets unlock <tier>` first (with user consent) or accept the prompt |
| `Error: config not found` | Setup hasn't been run | Direct user to run `setup.sh` |
| Secret retrieved but request still fails | Wrong tier or stale token | Re-check with `secrets list <tier>`; user may need to rotate the token |

## Anti-patterns to avoid

These are mistakes agents commonly make. Do not do them.

1. **Reading `.env` files when secrets-helper is installed.** Do not open them: their values would land in the transcript. Suggest migration instead, done by the user: `secrets add dev-secrets NAME` for each key, typing or piping the value in.
2. **Asking the user to paste a secret in chat** when you could read it from the keychain.
3. **Using `export` for credentials** at top of a script. Use scoped per-command env vars instead.
4. **Logging the value during debugging, or any part of it.** Not even a prefix: a prefix narrows a guess and identifies the token. Log the length only:
   ```bash
   v=$(secrets get dev-secrets X); echo "present: ${#v} chars"; unset v
   ```
5. **Saving secrets to a "memory" or notes file.** They live in the keychain only.
6. **Hardcoding tier names** without discovery. Names are user-configurable.
7. **Calling `secrets get` on a `prompt` tier without user awareness** — will pop up a system password prompt unexpectedly.

## What `secrets-helper` deliberately does NOT do

- Sync across machines (each Mac has its own keychain — by design)
- Work on Linux or Windows
- Replace Vault / 1Password / cloud secret managers for team-shared secrets
- Encrypt anything itself — relies on macOS Keychain Services
- Rotate tokens automatically — that's the user's responsibility

If the user needs any of those, suggest the appropriate alternative tool (HashiCorp Vault for shared secrets, 1Password for team password management, AWS Secrets Manager for cloud apps).

## Quick reference card

```
DISCOVERY     secrets tiers
              secrets list <tier>

READ          $(secrets get <tier> <NAME>)            ← shell substitution, never echo

WRITE         secrets add <tier> <NAME> --note "..."  ← the user types the value; confirm tier first
NOTE          secrets note <tier> <NAME> ["..."]      ← what it is for; list <tier> --notes shows all

DELETE        secrets del <tier> <NAME>               ← irreversible, confirm

MAINTAIN      secrets lock <tier>
              secrets unlock <tier>
              secrets --version
```

When in doubt: discover the tier structure first (`secrets tiers`), then list contents (`secrets list <tier>`), then read with `$(secrets get ...)` inside the consuming command. Never print, never persist, never commit.
