#!/usr/bin/env bash
# stack-jail — host-side launcher for a per-stack jail (the credential airlock).
#
#   stack-jail.sh <stack> [--codex] [--build | --login] [-- CODEX_ARGS...]
#   stack-jail.sh <stack> --second    a SECONDARY Claude jail beside the running one (homelab's second-jail skill)
#
# One launch per stack and runtime at a time (tools/stack-lock.sh; --second takes no lock). The
# stack's repos are the host's own checkouts, so each one's .git/hooks is mounted read-only and
# tools/git_audit.py reports, when the session ends, what it left that host git or an IDE would
# run (config keys, nested repos, a rebase in progress). A token in .env.<stack> may be a
# <NAME>_CMD line that reads it from a wallet (tools/secret-cmd.sh).
#
# Forgejo (homelab ADR-174): the scope is the STACK NAME. When homelab declares a bot user
# `jail-<stack>`, the launcher mints its token at launch, hands it over as one read-only file
# and revokes it on exit (tools/forgejo-mint.sh). A stack with no bot gets no Forgejo credential.
#
# Per-stack jails supersede launching everything through the mono claude-jail.
# Middle-ground permission model (decided 2026-07-12):
#   - git: a per-stack fine-grained PAT with the OWNER's identity (resource owner
#     teststuffstash, ONLY the stack's repos, Contents+PRs+Issues+Workflows R/W) →
#     direct push to master works (owner bypasses rulesets). Plus an optional
#     homelab token that is branch+PR-only BY IDENTITY (minted from the agents App —
#     a single user PAT cannot be PR-only anywhere, the owner bypasses everything).
#   - filesystem: only the stack dirs are mounted; homelab is shallow-cloned inside
#     the jail (the host checkout holds gitignored secrets: tofu state, kubeconfigs).
#   - kubectl: a namespace-admin ServiceAccount; THIS script mints its short-lived
#     token with YOUR host kubeconfig and injects it — the privileged credential
#     never enters the jail, only the bounded (72h) derivative does.
# HARD RULE either way: no credential in any jail may reach beyond the teststuffstash
# org (fine-grained PAT with that resource owner, or an App installation token).
#
# ADDING A STACK (since 2026-08-03): REPOS/MOUNTS/KUBE_NS/SA/MAIN_DIR derive from
# homelab's agents/stacks.json (the claims mirror) — the case block below carries ONLY the
# jail-owned overlay: UPLOAD_PORT (host allocation) + extra read-only mounts — private repos
# (e.g. teststuff:ro), which must never appear in the public homelab repo, and cross-stack
# reference repos (e.g. oracle reading the sleep stack's Grafana setup). So: one overlay entry + `.env.<stack>`
# (created on first run) + the PAT mint. The compose service is generic (`stack`); everything
# stack-specific travels via `docker compose run -v/-e`. Definition of done:
# `devbox run stack-lint <stack>` in homelab.
#
# Login is shared with the mono jail (.credentials.json single-file mount — the
# proven login-once pattern; multiple jail sessions already share it live).
# --login: publish the OAuth callback port 54545 for re-auth edge cases only
# (collides with the mono jail's `main` session if that is running).
set -euo pipefail

PROJECTS="${HOME}/Projects"
STACK="${1:-}"; shift || true
LOGIN=0
RUNTIME=claude
BUILD=0
SECOND=0
ARGS=()
while (($#)); do
  case "$1" in
    --codex) RUNTIME=codex; shift;;
    --login) LOGIN=1; shift;;
    --build) BUILD=1; shift;;
    --second) SECOND=1; shift;;
    --) shift; ARGS=("$@"); break;;
    *) echo "Unknown option: $1" >&2; exit 2;;
  esac
done
if [[ $SECOND == 1 && ( $RUNTIME == codex || $LOGIN == 1 || $BUILD == 1 ) ]]; then
  echo '--second takes no other option (Claude only)' >&2; exit 2
fi
if [[ $RUNTIME == claude && ${#ARGS[@]} != 0 ]]; then
  echo 'Extra CLI arguments currently require --codex' >&2; exit 2
fi
if [[ $BUILD == 1 ]]; then
  if [[ $RUNTIME == codex ]]; then
    JAIL_UID="$(id -u)" JAIL_GID="$(id -g)"
    export JAIL_UID JAIL_GID JAIL_ROOT="$PROJECTS"
    exec docker compose --env-file /dev/null -p codex-jail -f "$PROJECTS/docker-compose.codex-stack.yml" build codex-stack
  fi
  exec docker compose -f "$PROJECTS/docker-compose.yml" build stack
fi

# ── Derived half: stacks.json is the authority for what a stack IS ──────────────────────────
STACKS_JSON="$PROJECTS/homelab/agents/stacks.json"
[ -f "$STACKS_JSON" ] || { echo "FATAL: $STACKS_JSON missing (homelab checkout is the stack authority)" >&2; exit 2; }
derived="$(python3 - "$STACK" "$STACKS_JSON" <<'PY'
import json, sys
name, path = sys.argv[1], sys.argv[2]
rows = [s for s in json.load(open(path))["stacks"] if s["name"] == name]
if not rows:
    known = " ".join(s["name"] for s in json.load(open(path))["stacks"])
    sys.exit(f"unknown stack {name!r} (stacks.json knows: {known})")
s = rows[0]
print(" ".join(s["repos"]))
PY
)" || { echo "$derived" >&2; exit 2; }
REPOS="$derived"
MOUNTS="$REPOS"
MASKS=""

# ── Jail-owned overlay: port allocation, the PRIMARY (cwd) repo, PRIVATE mounts — the facts
# that are jail ergonomics or must never appear in the public homelab repo ──────────────────
case "$STACK" in
  oracle)
    UPLOAD_PORT=8017
    PRIMARY=oracle-fleet
    MOUNTS="$MOUNTS teststuff:ro"   # the private strategy repo rides along read-only
    # Cross-stack reference (2026-09-01): the sleep stack already did the Grafana setup
    # (kind + cluster) that oracle-fleet needs — mount it read-only so oracle reads how it
    # was done instead of reinventing it. Read-only by design: the oracle PAT does not
    # cover these repos, so nothing could be pushed anyway; changes go via the sleep jail.
    MOUNTS="$MOUNTS sleep-tracking:ro snore-recorder:ro sleep-iac:ro"
    # A reference mount is the HOST checkout, gitignored secrets included — mask them
    # (the sleep stack's OpenRouter key is not oracle's to hold).
    MASKS="$MASKS sleep-tracking/.openrouter.env"
    ;;
  sleep)     UPLOAD_PORT=8018; PRIMARY=sleep-tracking ;;
  platform)  UPLOAD_PORT=8019; PRIMARY=openrouter-operator ;;
  circles)   UPLOAD_PORT=8020; PRIMARY=circles
    MOUNTS="$MOUNTS life:ro"        # the data repo (renamed from therapy 2026-08-03), read-only — jail only
    ;;
  *)
    echo "stack '$STACK' has no jail overlay yet — add a UPLOAD_PORT/PRIMARY (+ private mounts) case entry" >&2
    exit 2
    ;;
esac
MAIN_DIR="/workspace/$PRIMARY"
KUBE_NS="$PRIMARY"                  # workbench SA namespace (= the stack's primary-repo ns)
KUBE_SA="$STACK-workbench" 

ENV_FILE="$PROJECTS/.env.$STACK"
STATE_DIR="$PROJECTS/.claude-data-$STACK"
[[ $RUNTIME == codex ]] && STATE_DIR="$PROJECTS/.codex-jail/stack-$STACK"
CLAUDE_JSON="$PROJECTS/.claude-data-$STACK.json"
PREFIX=$(printf '%s' "$STACK" | tr 'a-z-' 'A-Z_')
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # beside this script, wherever it is run from
# shellcheck source=tools/stack-lock.sh
. "$TOOLS_DIR/stack-lock.sh"
# shellcheck source=tools/secret-cmd.sh
. "$TOOLS_DIR/secret-cmd.sh"
# shellcheck source=tools/forgejo-mint.sh
. "$TOOLS_DIR/forgejo-mint.sh"

# Launcher state lives OUTSIDE ~/Projects: the mono jail mounts all of that read-write, and
# neither the lock nor the git audit's snapshot may be something a session can rewrite.
RUN_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-jail/$STACK"
mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
# One launch per stack and runtime: a second one would mint tokens and then die on the upload
# port. (Codex next to Claude is fine, hence the runtime in the name.) Held until this script
# exits; a lock whose holder is gone — a reboot, a closed terminal — is taken over with a
# warning. --second is a deliberate second session: no lock.
LOCK="$RUN_DIR/lock-$RUNTIME"
# Every exit path: revoke the Forgejo token this launch minted (a no-op before the mint and for
# a stack with no bot), then release the lock. Signals are ignored while it runs.
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
  trap '' INT TERM HUP
  forgejo_revoke || true
  [[ $SECOND == 1 ]] || lock_release "$LOCK"
}
if [[ $SECOND == 0 ]]; then
  if ! _holder=$(lock_take "$LOCK"); then
    echo "FATAL: $STACK ($RUNTIME) is already being launched or running (pid ${_holder%% *}, lock $LOCK). One at a time — or: $STACK --second" >&2
    exit 2
  fi
fi
trap cleanup EXIT

# Pre-create bind-mount targets so docker doesn't create them root-owned.
# .claude.json must be VALID JSON — an empty file reads as "corrupted: Unexpected
# EOF" and gets backed up + reset on every launch. Seed {} if missing/empty.
mkdir -p "$STATE_DIR"
if [[ $RUNTIME == claude ]]; then
  [ -s "$CLAUDE_JSON" ] || echo '{}' > "$CLAUDE_JSON"
  touch "$PROJECTS/.claude-data-$STACK.bash_history"
fi
# Cross-jail handoff channel: only this stack's subtree is mounted.
mkdir -p "$PROJECTS/.handoff/$STACK"/{inbox,doing,done}

if [[ $RUNTIME == claude ]]; then
# Bootstrap the stack jail's Claude config from the mono jail's solved state —
# otherwise every new stack jail re-runs onboarding (theme/trust prompts) and
# loses the bypass-permissions setup. Two pieces, both idempotent:
#  1. settings.json (permissions allow-list, skipDangerousModePermissionPrompt,
#     model, theme, statusline): copied ONCE if absent, so per-stack overrides
#     stick. The statusline script is copied alongside and the command repointed
#     (the mono path /workspace/.claude/statusline.sh doesn't exist in a stack
#     jail — only the stack dirs are mounted).
#  2. .claude.json: additive merge — set onboarding-done + trust flags for the
#     stack's dirs only where missing; never overwrites state the jail wrote.
if [ ! -f "$STATE_DIR/settings.json" ] && [ -f "$PROJECTS/.claude-data/settings.json" ]; then
  python3 - "$PROJECTS/.claude-data/settings.json" "$STATE_DIR/settings.json" <<'PYEOF'
import json, sys
s = json.load(open(sys.argv[1]))
if "statusLine" in s:
    s["statusLine"]["command"] = "/home/node/.claude/statusline.sh"
json.dump(s, open(sys.argv[2], "w"), indent=2)
PYEOF
  if [ -f "$PROJECTS/.claude/statusline.sh" ]; then
    cp "$PROJECTS/.claude/statusline.sh" "$STATE_DIR/statusline.sh"
    chmod +x "$STATE_DIR/statusline.sh"
  fi
  echo "→ bootstrapped $STATE_DIR/settings.json from the mono jail"
fi
TRUST_DIRS="/workspace/homelab"
for m in $MOUNTS; do TRUST_DIRS="$TRUST_DIRS /workspace/${m%%:*}"; done
# TRUST_DIRS: one argument per directory, by design
# shellcheck disable=SC2086
python3 - "$CLAUDE_JSON" "$PROJECTS/.claude-data.json" $TRUST_DIRS <<'PYEOF'
import json, os, sys
target, mono_path, dirs = sys.argv[1], sys.argv[2], sys.argv[3:]
d = json.load(open(target))
mono = json.load(open(mono_path)) if os.path.exists(mono_path) else {}
for k in ("hasCompletedOnboarding", "lastOnboardingVersion", "theme"):
    if k not in d and k in mono and mono[k] is not None:
        d[k] = mono[k]
projects = d.setdefault("projects", {})
for p in dirs:
    entry = projects.setdefault(p, {})
    entry.setdefault("hasTrustDialogAccepted", True)
    entry.setdefault("hasCompletedProjectOnboarding", True)
json.dump(d, open(target, "w"), indent=2)
PYEOF

fi

if [ ! -f "$ENV_FILE" ]; then
  cat > "$ENV_FILE" <<EOF
# $STACK stack-jail credentials (gitignored; sourced by tools/stack-jail.sh).
# ${PREFIX}_PAT — fine-grained PAT, YOUR identity. Resource owner: teststuffstash.
#   Repository access: ONLY $REPOS.
#   Permissions: Contents R/W, Pull requests R/W, Issues R/W, Workflows R/W,
#   Actions R/W, Commit statuses R. (Workflows is required to push under
#   .github/workflows/; Actions for \`gh run watch\`/rerun. Known limit:
#   fine-grained PATs have NO Checks permission — that API is Apps-only — so
#   \`gh pr checks\` 403s; use \`gh run watch\` + PR mergeStateStatus instead.)
${PREFIX}_PAT=
# ${PREFIX}_HOMELAB_TOKEN — optional; enables pushing agent/* branches + PRs to
# homelab from inside the jail. Use a token that is branch+PR-only BY IDENTITY
# (minted from the homelab-agents App), NOT a PAT with your identity — your
# pushes bypass the rulesets everywhere. Read access is not needed (homelab is
# public; the clone is tokenless).
${PREFIX}_HOMELAB_TOKEN=
# Either token may instead be a COMMAND that prints it, so the value lives in a wallet and
# not in this file (set the value or the _CMD line, never both; tools/secret-cmd.sh):
#   ${PREFIX}_PAT_CMD="secret-tool lookup service claude-jail stack $STACK"
EOF
  chmod 600 "$ENV_FILE"
  echo "→ created $ENV_FILE — fill in the tokens, then re-run. Continuing without git credentials." >&2
fi

# Normalize the per-stack env names to the generic STACK_* contract that
# tools/stack-jail-init.sh consumes inside the jail.
pat_var="${PREFIX}_PAT"; hl_var="${PREFIX}_HOMELAB_TOKEN"
unset "${pat_var}_CMD" "${hl_var}_CMD"   # only the env file may name a command to run, never the calling shell
set -a
# per-stack .env.<stack>, chosen at run time
# shellcheck source=/dev/null
. "$ENV_FILE"
set +a
resolve_secret_cmds "$pat_var" "$hl_var" || exit 2   # <NAME>_CMD → <NAME>; a locked wallet stops the launch
export STACK_NAME="$STACK"
export JAIL_NAME="${STACK}-stack"   # per-jail OTLP identity (homelab#566) — compose maps it into OTEL_RESOURCE_ATTRIBUTES
# --second: a full second container beside the running one — own mints, own ephemeral /workspace,
# shared .claude-data-<stack>/. The stack repos are the SAME host checkouts, so the session runs
# under homelab's second-jail skill (clone-only, PR lane), which stack-jail-init.sh puts on its card.
export STACK_JAIL_SECOND=""
if [[ $SECOND == 1 ]]; then
  JAIL_NAME="${STACK}-stack-2"; STACK_JAIL_SECOND=1
fi
export STACK_PAT="${!pat_var:-}"
export STACK_HOMELAB_TOKEN="${!hl_var:-}"
export STACK_REPOS="$REPOS"
export STACK_KUBE_NS="$KUBE_NS"
export UPLOAD_DIR="$MAIN_DIR/uploads"

# Kube token airlock: mint a short-lived SA token with the HOST-side homelab
# devbox — the SAME mechanism as `devbox run k9s` (devbox.json sets
# KUBECONFIG=$PWD/tofu/kubeconfig; regenerate it with `devbox run kubeconfig`).
# Degrades gracefully (warns + continues), but SHOWS the real kubectl error —
# "SA not found" (not deployed/synced yet) reads very differently from
# "connection refused" (cluster/kubeconfig problem).
STACK_KUBE_TOKEN="" STACK_KUBE_SERVER="" STACK_KUBE_CA=""
HOMELAB="$PROJECTS/homelab"
if [ -d "$HOMELAB" ]; then
  # `devbox run` writes its own chatter to STDOUT, so a bare $(devbox run -- ...) capture can
  # swallow it into the value. It bit us on 2026-08-05: devbox's python plugin printed "Directory
  # exists but is not a valid virtual environment. Creating a new one..." (the venv is shared
  # between the host and the jails, and its bin/python symlink is an ABSOLUTE path into whichever
  # project root created it — fixed in homelab devbox.json by moving VENV_DIR under $HOME), the
  # line landed in front of the JWT, and the whitespace strip below then WELDED it into one
  # token-shaped string. -q silences devbox; `tail -1` keeps only the payload line whatever else
  # a future plugin decides to print.
  kdev() { (cd "$HOMELAB" && devbox run -q -- kubectl "$@" | tail -1); }
  # 72h: sessions are sometimes left open for days; still a bounded derivative.
  kube_err=$(mktemp)
  if STACK_KUBE_TOKEN=$(kdev -n "$KUBE_NS" create token "$KUBE_SA" --duration=72h 2>"$kube_err"); then
    # tr: the captured output has arrived line-wrapped in practice (2026-07-13 oracle
    # jail: token split across two lines → invalid kubeconfig YAML). Tokens/CA are
    # single opaque strings — strip ALL whitespace, whatever injected it.
    STACK_KUBE_TOKEN=$(printf '%s' "$STACK_KUBE_TOKEN" | tr -d '[:space:]')
    STACK_KUBE_SERVER=$(kdev config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}' | tr -d '[:space:]')
    STACK_KUBE_CA=$(kdev config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | tr -d '[:space:]')
    # SHAPE GATE, not a formality: a contaminated token still LOOKS like a string and produces a
    # kubeconfig that fails later with a bare 401 — which reads as "expired", sending you after
    # the wrong thing (2026-08-05). A k8s SA token is a JWT: three dot-separated base64url parts.
    if ! printf '%s' "$STACK_KUBE_TOKEN" | grep -qE '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$'; then
      echo "⚠ minted token is NOT a JWT — something wrote to stdout during the mint." >&2
      echo "    got: $(printf '%s' "$STACK_KUBE_TOKEN" | cut -c1-60)..." >&2
      echo "    continuing WITHOUT kubectl rather than shipping a kubeconfig that 401s." >&2
      STACK_KUBE_TOKEN=""
    else
      echo "→ minted 72h kube token for $KUBE_SA@$KUBE_NS"
    fi
  else
    STACK_KUBE_TOKEN=""
    echo "⚠ could not mint kube token for $KUBE_SA@$KUBE_NS; continuing without kubectl. kubectl said:" >&2
    sed 's/^/    /' "$kube_err" >&2
  fi
  rm -f "$kube_err"
else
  echo "⚠ $HOMELAB not found; continuing without kubectl" >&2
fi
export STACK_KUBE_TOKEN STACK_KUBE_SERVER STACK_KUBE_CA

# Shared-login mount source must EXIST as a file, or docker creates a root-owned
# directory at the target and login breaks in every jail.
if [[ $RUNTIME == claude ]] && [ ! -f "$PROJECTS/.claude-data/.credentials.json" ]; then
  echo "⚠ $PROJECTS/.claude-data/.credentials.json missing — log in via the mono jail (main) first" >&2
  exit 1
fi

VOLS=(-v "$PROJECTS/.handoff/$STACK:/workspace/.handoff")
if [[ $RUNTIME == codex ]]; then
  chmod 700 "$STATE_DIR"
  VOLS+=(-v "$STATE_DIR:/home/node/.codex")
else
  VOLS+=(
    -v "$STATE_DIR:/home/node/.claude"
    -v "$CLAUDE_JSON:/home/node/.claude.json"
    -v "$PROJECTS/.claude-data-$STACK.bash_history:/home/node/.bash_history"
  )
fi
AUDIT_DIRS=()
for m in $MOUNTS; do
  dir="${m%%:*}"; suffix=""
  [ "$m" != "$dir" ] && suffix=":${m#*:}"
  VOLS+=(-v "$PROJECTS/$dir:/workspace/$dir$suffix")
  [ -z "$suffix" ] || continue                       # a read-only mount cannot be written: nothing to protect or audit
  AUDIT_DIRS+=("$PROJECTS/$dir")
  # .git/hooks read-only over the read-write checkout: a hook a session writes there would run
  # on the HOST at the next commit, checkout or merge, and no diff would show it. Hooks are
  # installed from the host (`pre-commit install` in the jail fails, on purpose). .git/config
  # stays writable — sessions set upstreams all day — and the exit audit reads it instead.
  g="$PROJECTS/$dir/.git"
  if [ -d "$g" ] && [ ! -L "$g" ]; then
    if [ -L "$g/hooks" ]; then
      echo "FATAL: $g/hooks is a symlink — a mount there would be written through on the host. Inspect it before launching." >&2; exit 2
    fi
    mkdir -p "$g/hooks"                                # docker would create a missing source root-owned
    VOLS+=(-v "$g/hooks:/workspace/$dir/.git/hooks:ro")
  fi
done
# Secret files inside mounted host checkouts: shadow each with an empty read-only file.
# Only existing ones — a missing target would make docker create it in the ro mount.
for f in $MASKS; do
  if [ -e "$PROJECTS/$f" ]; then VOLS+=(-v "/dev/null:/workspace/$f:ro"); fi
done

# Browser sidecar (docker-compose.yml `browser`, claude-jail#5), both runtimes: the external
# `jail-browser` network must exist before either compose project joins it — `up` creates it.
# A failed up (offline first pull) is a warning: the jail still launches without a browser.
# Claude's compose service carries the URL itself (and depends_on the sidecar, optionally);
# Codex gets it only when the sidecar is up, and its entrypoint registers it in config.toml.
export JAIL_BROWSER_MCP_URL=""
if [ -x "$PROJECTS/tools/jail-browser.sh" ]; then
  if "$PROJECTS/tools/jail-browser.sh" up >&2; then
    JAIL_BROWSER_MCP_URL=http://jail-browser:8931/mcp
  else
    echo "⚠ browser sidecar did not come up — this session's browser MCP server will be unreachable" >&2
  fi
fi

# Git audit (tools/git_audit.py): snapshot the read-write checkouts now, compare when the session
# ends. A snapshot still lying there belongs to a session whose launcher never got to its audit
# (a closed terminal, a reboot): that one is compared first, late but not lost.
AUDIT_SNAP="$RUN_DIR/git-audit-$RUNTIME.json"
[[ $SECOND == 0 ]] || AUDIT_SNAP="$RUN_DIR/git-audit-second-$$.json"
git_audit() { # <when>
  local hits
  [ -f "$AUDIT_SNAP" ] || return 0
  if ! hits=$(python3 "$TOOLS_DIR/git_audit.py" compare "$AUDIT_SNAP" ${AUDIT_DIRS[@]+"${AUDIT_DIRS[@]}"}); then
    echo "⚠ git audit ($1) DID NOT RUN — what the session left in .git was not checked" >&2; return 0
  fi
  if [ -n "$hits" ]; then
    echo "⚠ git audit ($1) — inspect these BEFORE running git or opening the repo in an IDE on the host:" >&2
    printf '%s\n' "$hits" | sed 's/^/    /' >&2
  fi
  rm -f "$AUDIT_SNAP"
}
if [ ${#AUDIT_DIRS[@]} -gt 0 ]; then
  git_audit "a previous session that ended without one"
  python3 "$TOOLS_DIR/git_audit.py" snapshot "$AUDIT_SNAP" "${AUDIT_DIRS[@]}" \
    || echo "⚠ git audit: no snapshot taken — this session will end without an audit" >&2
fi
# Forgejo: mint this stack's bot token, as late as possible. One read-only file in the container
# (tools/forgejo-mint.sh says why a file and not an environment variable); the scope name, which
# is no secret, travels as JAIL_FORGEJO_SCOPE. Never fatal. Not for --login: nothing pushes there.
export JAIL_FORGEJO_SCOPE=""
# Not for a stack that mounts the homelab checkout read-write either (platform): its session
# could rewrite the helper this launcher runs at exit, and holds the kubeconfig the helper mints
# with, so a per-scope token would bound nothing there.
if [[ $LOGIN == 0 && " $MOUNTS " != *" homelab "* ]]; then
  _fj_label="$RUNTIME"; [[ $SECOND == 0 ]] || _fj_label=second
  forgejo_mint "$STACK" "$_fj_label" "$HOMELAB"
  if [ -n "$FORGEJO_TOKEN_FILE" ]; then
    JAIL_FORGEJO_SCOPE="$FORGEJO_SCOPE"
    VOLS+=(-v "$FORGEJO_TOKEN_FILE:/run/secrets/forgejo-token:ro")
  fi
fi
# Not exec'd: the launcher outlives the session to run the audit, revoke and release the lock.
run_session() { # <command…> → exits with the session's status
  local rc=0
  "$@" || rc=$?
  git_audit "after session" || true
  exit "$rc"
}

if [[ $RUNTIME == codex ]]; then
  JAIL_UID="$(id -u)" JAIL_GID="$(id -g)"
  export JAIL_UID JAIL_GID JAIL_ROOT="$PROJECTS"
  export STACK_MAIN_DIR="$MAIN_DIR"
  COMMAND=(codex --dangerously-bypass-approvals-and-sandbox "${ARGS[@]}")
  [[ $LOGIN == 0 ]] || COMMAND=(codex login --device-auth)
  # 8037..8040: a distinct port range from the Claude stacks and mono Codex.
  run_session docker compose --env-file /dev/null -p codex-jail -f "$PROJECTS/docker-compose.codex-stack.yml" run --rm \
    -p "127.0.0.1:$((UPLOAD_PORT + 20)):8000" "${VOLS[@]}" \
    -e UPLOAD_DIR -e STACK_MAIN_DIR -e STACK_NAME -e STACK_PAT -e STACK_HOMELAB_TOKEN -e STACK_REPOS \
    -e STACK_KUBE_TOKEN -e STACK_KUBE_SERVER -e STACK_KUBE_CA -e STACK_KUBE_NS -e JAIL_FORGEJO_SCOPE \
    codex-stack "${COMMAND[@]}"
fi

PORTS=(-p "127.0.0.1:$UPLOAD_PORT:8000")   # loopback only: the upload server has no auth
[[ $SECOND == 1 ]] && PORTS=()      # no published port, so any number of --second jails can run
[ "$LOGIN" = 1 ] && PORTS+=(-p 127.0.0.1:54545:54545)

run_session docker compose -f "$PROJECTS/docker-compose.yml" run --rm \
  "${PORTS[@]}" "${VOLS[@]}" \
  -e UPLOAD_DIR -e JAIL_NAME -e STACK_JAIL_SECOND -e STACK_NAME -e STACK_PAT -e STACK_HOMELAB_TOKEN -e STACK_REPOS \
  -e STACK_KUBE_TOKEN -e STACK_KUBE_SERVER -e STACK_KUBE_CA -e STACK_KUBE_NS -e JAIL_FORGEJO_SCOPE \
  stack \
  bash -c "source /workspace/tools/stack-jail-init.sh && cd $MAIN_DIR && exec claude --dangerously-skip-permissions"
