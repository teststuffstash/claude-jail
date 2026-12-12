# shellcheck shell=sh
# forgejo-git — sourced (POSIX sh) INSIDE a scoped jail, by tools/stack-jail-init.sh and by
# tools/codex-entrypoint.sh: routes git to Forgejo over HTTPS as the scope's bot user
# `jail-<scope>`, with the token its launcher minted for this launch (tools/forgejo-mint.sh,
# homelab ADR-174). Never sourced in a mono jail: those keep the operator's SSH identity.
#
# In:  JAIL_FORGEJO_SCOPE   the scope; set by the launcher only when it minted a token
#      /run/secrets/forgejo-token   the token, one read-only bind-mounted file
# Out: JAIL_FORGEJO_SCOPE   exported; EMPTY when this session holds no Forgejo credential
#      JAIL_FORGEJO_REPOS   exported; the repos the bot can push to, when Forgejo said (else empty)
#
# What it writes is the container's own ~/.gitconfig, nothing in a mounted checkout:
#   - a credential helper for https://forgejo.teststuff.net ONLY, which reads the token file each
#     time git asks. The token is in no config file, no remote URL, no environment variable and
#     no command line. The empty helper before it resets the helper list for that host, so no
#     generic `store` helper is ever handed the token to write down.
#   - url.insteadOf for the two SSH spellings of that host, so a checkout whose remote is the
#     operator's SSH URL works unchanged, and its .git/config is not touched.
# git matches a credential section by scheme and host, so the helper answers for no other host.
# The helper is also exported as GIT_CONFIG_* (see below), so it outranks a checkout's config.
# Always succeeds; a fault here costs the session its Forgejo access and nothing else.

_fjg_host=forgejo.teststuff.net
_fjg_file="${JAIL_FORGEJO_TOKEN_FILE:-/run/secrets/forgejo-token}"
JAIL_FORGEJO_REPOS=""
case "${JAIL_FORGEJO_SCOPE:-}" in
  '' | -* | *[!a-z0-9-]*) JAIL_FORGEJO_SCOPE="" ;;
esac
case "$_fjg_file" in
  /*) ;;
  *) JAIL_FORGEJO_SCOPE="" ;;
esac
case "$_fjg_file" in
  *[!A-Za-z0-9_./-]*) JAIL_FORGEJO_SCOPE="" ;; # the path is written into the helper's command line
esac

if [ -n "$JAIL_FORGEJO_SCOPE" ] && [ ! -s "$_fjg_file" ]; then
  echo "forgejo-git: scope '$JAIL_FORGEJO_SCOPE' was announced but $_fjg_file is missing or empty — no Forgejo credential this session" >&2
  JAIL_FORGEJO_SCOPE=""
fi

if [ -n "$JAIL_FORGEJO_SCOPE" ]; then
  _fjg_cred="credential.https://$_fjg_host"
  _fjg_helper="!f() { test \"\$1\" = get && printf 'username=%s\\npassword=%s\\n' 'jail-$JAIL_FORGEJO_SCOPE' \"\$(cat '$_fjg_file')\"; }; f"
  if git config --global --replace-all "$_fjg_cred.helper" '' &&
    git config --global --add "$_fjg_cred.helper" "$_fjg_helper" &&
    git config --global --replace-all "$_fjg_cred.username" "jail-$JAIL_FORGEJO_SCOPE" &&
    git config --global --replace-all "url.https://$_fjg_host/.insteadOf" "ssh://git@$_fjg_host/" &&
    git config --global --add "url.https://$_fjg_host/.insteadOf" "git@$_fjg_host:"; then
    # The same reset and helper once more through the environment, which git reads AFTER a
    # checkout's own .git/config: a helper planted there (by another scope, in a checkout
    # mounted here) is dropped from the list before it could be handed the token. The values
    # hold the file's path, never the token. Appended: an injected GIT_CONFIG_* set is kept.
    _fjg_n=${GIT_CONFIG_COUNT:-0}
    case "$_fjg_n" in '' | *[!0-9]*) _fjg_n=0 ;; esac
    export "GIT_CONFIG_KEY_${_fjg_n}=$_fjg_cred.helper" "GIT_CONFIG_VALUE_${_fjg_n}="
    export "GIT_CONFIG_KEY_$((_fjg_n + 1))=$_fjg_cred.helper" "GIT_CONFIG_VALUE_$((_fjg_n + 1))=$_fjg_helper"
    export GIT_CONFIG_COUNT=$((_fjg_n + 2))
    # Which repos: asked of Forgejo as the bot, for the session card only. The token travels in a
    # header read from stdin (`-H @-`), never in curl's arguments. Any failure leaves it empty.
    if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      JAIL_FORGEJO_REPOS=$(printf 'Authorization: token %s\n' "$(cat "$_fjg_file")" |
        curl -fsS --max-time 5 --proto '=https' -H @- "https://$_fjg_host/api/v1/user/repos?limit=50" 2>/dev/null |
        jq -r '[.[] | select(.permissions.push == true) | .full_name] | join(" ")' 2>/dev/null |
        tr -cd 'A-Za-z0-9._/ -' | cut -c1-400) || JAIL_FORGEJO_REPOS=""
    fi
  else
    echo "forgejo-git: could not write the container git config — no Forgejo credential this session" >&2
    git config --global --unset-all "$_fjg_cred.helper" 2>/dev/null || true
    JAIL_FORGEJO_SCOPE=""
  fi
fi
export JAIL_FORGEJO_SCOPE JAIL_FORGEJO_REPOS
unset _fjg_host _fjg_file _fjg_cred _fjg_helper _fjg_n
true
