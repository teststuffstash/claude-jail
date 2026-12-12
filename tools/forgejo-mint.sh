# shellcheck shell=bash
# forgejo-mint — sourced by the scoped launchers (tools/stack-jail.sh, tools/codex-jail.sh): the
# Forgejo credential of a SCOPED jail, minted when it launches and revoked when its launcher exits
# (homelab ADR-174). The minting itself is homelab's scripts/forgejo-jail-token.sh, which runs on
# the HOST: it reads a cluster Secret with the admin kubeconfig, which a scoped jail does not
# hold — except a jail that mounts the homelab checkout read-write (the platform stack): that
# one holds tofu/kubeconfig and could also rewrite the helper, so the launchers never mint for a
# launch whose mounts include that checkout.
#
#   forgejo_mint <scope> <label> <homelab checkout>
#       On success sets FORGEJO_SCOPE, FORGEJO_TOKEN_ID and FORGEJO_TOKEN_FILE; otherwise leaves
#       all three empty. ALWAYS returns 0: a Forgejo fault never blocks a launch.
#         helper exit 0     → the token is written to FORGEJO_TOKEN_FILE
#         helper exit 2     → this scope has no bot: no credential, nothing printed
#         anything else     → a warning on stderr (an outage or a timeout), no credential
#   forgejo_revoke
#       Removes the token file and revokes the token. For the launcher's EXIT trap; safe to call
#       when nothing was minted, and twice. A failed revoke is a loud warning with the scope and
#       the token id.
#
# WHERE THE TOKEN LIVES. Never in argv, never in an environment variable, never in ~/Projects:
# one 0600 file in a 0700 directory under $XDG_RUNTIME_DIR (a per-user tmpfs — gone at logout or
# reboot), else under ~/.local/state. The launcher bind-mounts that one file read-only into the
# container. So `docker inspect` shows a path, not a value, and no process environment holds it.
# Beside it sits `id`, the token's id: when a launcher dies without its trap (kill -9, power
# loss), the next launch of the same scope finds the directory, revokes that id and removes it.
#
# Every helper call is bounded by FORGEJO_JAIL_TIMEOUT seconds (default 30). The token is never
# echoed; messages name the scope and the token id only.

FORGEJO_SCOPE="" FORGEJO_TOKEN_ID="" FORGEJO_TOKEN_FILE=""
_FJ_HOMELAB="" _FJ_DIR=""

_fj_warn() { echo "⚠ forgejo: $*" >&2; }

_fj_helper() { # <verb> <scope> [args…] → the helper's stdout and exit status (124/137: timed out)
  local t="${FORGEJO_JAIL_TIMEOUT:-30}"
  [[ $t =~ ^[0-9]+$ ]] || t=30
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    timeout -k 5 "$t" sh "$_FJ_HOMELAB/scripts/forgejo-jail-token.sh" "$@"
  else
    # No curl or jq on this host: homelab's devbox has them. devbox may print to stdout, so only
    # the last line is the payload (the kube mint in stack-jail.sh learned this the hard way).
    (cd "$_FJ_HOMELAB" && timeout -k 5 "$t" devbox run -q forgejo-jail-token -- "$@") | tail -1
    return "${PIPESTATUS[0]}"
  fi
}

_fj_proc_start() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null; }   # <pid> → empty when there is no such process

_fj_base() { # the directory that holds the per-launch token directories
  local run="${XDG_RUNTIME_DIR:-}"
  if [[ -n $run && -d $run && -w $run ]]; then
    printf '%s/claude-jail' "$run"
  else
    printf '%s/claude-jail/secrets' "${XDG_STATE_HOME:-$HOME/.local/state}"
  fi
}

_fj_manual() { # <scope> <id> → the hand command for a token that could not be revoked
  printf 'sh %q/scripts/forgejo-jail-token.sh revoke %s %s' "$_FJ_HOMELAB" "$1" "$2"
}

forgejo_mint() { # <scope> <label> <homelab checkout>
  local scope="$1" label="$2" base d pid owner id tok out err rc=0
  FORGEJO_SCOPE="" FORGEJO_TOKEN_ID="" FORGEJO_TOKEN_FILE="" _FJ_DIR=""
  _FJ_HOMELAB="$3"
  # The helper's own rule for a scope; anything else cannot name a bot, so nothing is called.
  [[ $scope =~ ^[a-z0-9][a-z0-9-]{0,33}$ ]] || return 0
  [[ $label =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ ]] || label=launch
  [ -f "$_FJ_HOMELAB/scripts/forgejo-jail-token.sh" ] || return 0
  base="$(_fj_base)"
  if ! (umask 077 && mkdir -p "$base" && chmod 700 "$base"); then
    _fj_warn "cannot create $base — launching WITHOUT a Forgejo credential"; return 0
  fi

  # Leftovers of launchers that died without their trap: revoke, then remove. A directory whose
  # launcher is alive (a --second session beside the first) is left alone.
  for d in "$base/forgejo-$scope".*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    pid="${d##*.}"
    [[ $pid =~ ^[0-9]+$ ]] || continue
    # Its launcher alive = left alone. Alive means the same pid AND the same start time as the
    # `owner` line records (the lock's test, tools/stack-lock.sh): a recycled pid is not it.
    owner="$(cat "$d/owner" 2>/dev/null || true)"
    if [[ $pid != "$$" && -n $owner && "$(_fj_proc_start "$pid")" == "$owner" ]]; then continue; fi
    rm -f "$d/token"
    id="$(cat "$d/id" 2>/dev/null || true)"
    if [[ $id =~ ^[0-9]+$ ]] && ! _fj_helper revoke "$scope" "$id" >/dev/null 2>&1; then
      _fj_warn "token $id of jail-$scope, left by a launcher that died, could NOT be revoked — the next launch retries; by hand: $(_fj_manual "$scope" "$id")"
      continue
    fi
    rm -rf "$d"
  done

  err="$(mktemp)" || { _fj_warn "mktemp failed — launching WITHOUT a Forgejo credential"; return 0; }
  out="$(_fj_helper mint "$scope" --label "$label" 2>"$err")" || rc=$?
  id="" tok=""
  if [[ $out =~ ^([0-9]+)\ ([A-Za-z0-9._~+/=-]+)$ ]]; then
    id="${BASH_REMATCH[1]}" tok="${BASH_REMATCH[2]}"
  fi
  out=""; [[ $scope =~ ^. ]] || true   # a second match: BASH_REMATCH no longer holds the token
  if [[ $rc == 2 && -z $id ]]; then
    rm -f "$err"; return 0   # no bot for this scope: not a fault
  fi
  if [[ $rc != 0 || -z $id ]]; then
    case $rc in
      0) _fj_warn "the mint helper for jail-$scope exited 0 without a '<token-id> <token>' line — launching WITHOUT a Forgejo credential" ;;
      124 | 137) _fj_warn "minting for jail-$scope timed out — launching WITHOUT a Forgejo credential. The helper said:" ;;
      *) _fj_warn "minting for jail-$scope failed (exit $rc) — launching WITHOUT a Forgejo credential. The helper said:" ;;
    esac
    sed 's/^/    /' "$err" >&2
    rm -f "$err"
    # A token that was printed by a helper that then failed is live: revoke it.
    if [[ -n $id ]]; then FORGEJO_SCOPE="$scope" FORGEJO_TOKEN_ID="$id"; forgejo_revoke; fi
    FORGEJO_SCOPE=""
    return 0
  fi
  rm -f "$err"

  d="$base/forgejo-$scope.$$"
  FORGEJO_SCOPE="$scope" FORGEJO_TOKEN_ID="$id" _FJ_DIR="$d"
  # printf is a shell builtin: the token reaches the file without ever being an argument.
  if ! (umask 077 && rm -rf "$d" && mkdir "$d" && printf '%s\n' "$id" > "$d/id" &&
    _fj_proc_start "$$" > "$d/owner" && printf '%s' "$tok" > "$d/token"); then
    tok=""
    _fj_warn "cannot write the token file under $base — launching WITHOUT a Forgejo credential"
    forgejo_revoke
    FORGEJO_SCOPE=""
    return 0
  fi
  tok=""
  FORGEJO_TOKEN_FILE="$d/token"
  echo "→ minted Forgejo token $id for jail-$scope (revoked when this launcher exits)" >&2
}

forgejo_revoke() {
  local rc=0
  [ -z "$_FJ_DIR" ] || rm -f "$_FJ_DIR/token"
  # shellcheck disable=SC2034  # read by the launchers that source this file
  FORGEJO_TOKEN_FILE=""
  [ -n "$FORGEJO_TOKEN_ID" ] || return 0
  # The helper's stderr passes through: it says what happened and never holds a token.
  _fj_helper revoke "$FORGEJO_SCOPE" "$FORGEJO_TOKEN_ID" >/dev/null || rc=$?
  if [[ $rc == 0 ]]; then
    [ -z "$_FJ_DIR" ] || rm -rf "$_FJ_DIR"
  else
    echo "⚠⚠ forgejo: token $FORGEJO_TOKEN_ID of jail-$FORGEJO_SCOPE was NOT revoked (exit $rc) and MAY STILL BE LIVE." >&2
    echo "    Revoke it by hand: $(_fj_manual "$FORGEJO_SCOPE" "$FORGEJO_TOKEN_ID")" >&2
    echo "    (the next launch of this scope retries; homelab sweeps it once it is 72 h old)" >&2
    # Without a directory the next launch would have nothing to retry from.
    if [ -n "$_FJ_DIR" ] && [ ! -d "$_FJ_DIR" ]; then
      (umask 077 && mkdir -p "$_FJ_DIR" && printf '%s\n' "$FORGEJO_TOKEN_ID" > "$_FJ_DIR/id" &&
        _fj_proc_start "$$" > "$_FJ_DIR/owner") 2>/dev/null || true
    fi
  fi
  FORGEJO_TOKEN_ID=""
}
