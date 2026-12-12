# claude-jail — Docker jails for Claude Code sessions

Repo facts only. **Session ground rules do not live here** — they live in
[`tools/jail-card.md`](tools/jail-card.md), composed into `CLAUDE.local.md` at container
start (claude-jail#1, homelab FU-117): the mono jail's `tools/jail-entrypoint.sh` writes
the card to `/workspace/CLAUDE.local.md` and homelab's `agents/jail-seat-card.md` to
`/workspace/homelab/CLAUDE.local.md` (seat sessions only); a stack jail's
`tools/stack-jail-init.sh` prepends its rendered per-stack env card instead and gets no
seat card by design.

## What this repo is

- `Dockerfile` + `docker-compose.yml`: one image, two services — `claude` (the **mono
  jail**: all of the host's `~/Projects` mounted at `/workspace`) and `stack` (the
  **per-stack jails**: scoped mounts, per-stack tokens, SA-scoped kubectl; launcher
  `tools/stack-jail.sh`, in-container init `tools/stack-jail-init.sh`).
- The `browser` compose service: the **browser sidecar** — one headless Chromium +
  Playwright MCP container per host, on the external `jail-browser` network, which every
  jail's entrypoint registers as the `browser` MCP server (`tools/mcp-register.py`); host
  verbs in `tools/jail-browser.sh`. Nothing browser-related is baked into the jail image.
- The `node-exporter` compose service: optional **host metrics** for a LAN Prometheus, host
  verbs in `tools/jail-metrics.sh`. Mutual TLS only (`tools/node-exporter-web.yml`): it does
  not start without a server certificate and a trusted client CA in `.node-exporter/`.
- `.aliases`: host-side launch shortcuts, one per session type. Each publishes its own
  upload port; only `main` maps the OAuth callback port 54545, so log in there once —
  every other session shares the token via the `.credentials.json` single-file mount.
- `tools/`: the entrypoint, the stack launcher/init pair, the upload server, the
  cross-jail handoff protocol (`tools/handoff.md`), and the jail card. The stack launcher's
  host-side helpers: `stack-lock.sh` (one launch per stack), `forgejo-mint.sh` (a scoped
  jail's launch-minted Forgejo bot token; `forgejo-git.sh` routes it in the container), `secret-cmd.sh` (`<NAME>_CMD`
  tokens from a wallet), `git_audit.py` (what a session left in `.git` that the host would
  run), `pin-aliases.sh` (`jail-pin`: the host shell sources a reviewed copy of `.aliases`).
- The image is `debian:trixie` with native Claude Code and Codex binaries and no Node runtime;
  the user is still called `node` because `/home/node` is in every mount and launcher.
- This directory doubles as the host's `~/Projects`: project repos are cloned
  side-by-side and gitignored here: the top-level `.gitignore` is an allowlist of this
  repo's own files, so no clone needs listing (a new top-level repo file needs a `!` line).
- The **work variant** (`RasmusSoot/claude-jail-work`, forked from here at `98051c0`) is a
  separate repo with its own Claude and its own rules. Changes move by **pull only**: each side
  reads the other and takes what it likes; neither writes to the other. Its clone at
  `claude-jail-work/` is a read-only reference; `tools/work-variant.sh` shows what is new there
  since the commit recorded in `tools/work-variant.rev`.
- Credential boundary (HARD RULE): no credential in any jail may reach beyond the
  `teststuffstash` org — fine-grained PATs with that resource owner, or App installation
  tokens.
- Forgejo credential boundary (HARD RULE): a scoped jail's Forgejo credential reaches only
  its declared repos; only mono jails (Claude, and Codex with `--mono`) hold the operator's
  Forgejo identity — the SSH and GPG keys, and through the wallet the account password. No
  jail carries a standing Forgejo API token in its environment; repos are created by
  homelab's `tofu/forgejo`, which mints and revokes its own token per run. A scoped jail whose
  scope has a bot user (`jail-<scope>`: the stack name, or a Codex project jail's `--name`) gets
  that bot's token: its launcher mints it at launch, hands it over as one read-only file and
  revokes it on exit (`tools/forgejo-mint.sh`, homelab ADR-174); a scope with no bot holds no
  Forgejo credential. Minting runs on the host with the admin kubeconfig; a launch that mounts
  the homelab checkout read-write (the platform stack) holds that kubeconfig, so it is never
  given a bot token and is not bounded by this rule's first sentence.
