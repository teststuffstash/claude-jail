#!/usr/bin/env bash
# jail-metrics — host-side verbs for the host's node-exporter (docker-compose.yml service
# `node-exporter`): this machine's CPU / memory / disk pressure, clock speeds and temperatures,
# scraped by a Prometheus elsewhere on the LAN. It serves MUTUAL TLS ONLY — there is no
# plaintext mode, and `up` refuses to start it until both halves of the trust exist:
#
#   tools/jail-metrics.sh init            make this host's server key + self-signed certificate
#   tools/jail-metrics.sh server-cert     print the server certificate (public: the scraper pins it)
#   tools/jail-metrics.sh trust <ca.pem>  install the scraper's client CA certificate (public)
#   tools/jail-metrics.sh up              start (or update) the exporter, then prove it refuses strangers
#   tools/jail-metrics.sh check           re-run that proof against the running exporter
#   tools/jail-metrics.sh down            stop + remove it
#   tools/jail-metrics.sh status | logs [-f] | pull
#   tools/jail-metrics.sh rebuild [build flags]   build the claude jail images, then record them
#   tools/jail-metrics.sh image           record the built images' claude-code version (no build)
#
# Two public certificates cross between the machines and no private key ever does: the scraper
# gets server.crt (and verifies it with server name `jail-node-exporter`, so the address is not
# the identity), this host gets the CA that signs the scraper's client certificate. State lives
# in ~/Projects/.node-exporter/ (gitignored, mode 0700). Needs openssl and curl on the host.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
CONTAINER=jail-node-exporter
SERVER_NAME=jail-node-exporter
# `image` writes one textfile-collector sample per claude jail image (service claude, stack):
#   jail_image_built_timestamp_seconds{service,tool="claude-code",version} <image build time>
# homelab's version-set belt reads it as the seat's member (VersionSetBehindPin: "rebuild the
# jail"). It is the BUILT image, not a running session: a stopped jail is not a stale member, and
# a rebuild clears the verdict at once. The file lives in $DIR/textfile/ (mode 0755: the exporter
# runs as nobody) and survives until the next `image`; `rebuild` is build + image in one step.
#
# Exported: the compose service's bind mounts and listen port read the same two variables.
export JAIL_METRICS_DIR="${JAIL_METRICS_DIR:-$ROOT/.node-exporter}"
export JAIL_METRICS_PORT="${JAIL_METRICS_PORT:-9100}"
DIR="$JAIL_METRICS_DIR"
compose=(docker compose -f "$ROOT/docker-compose.yml")

die() { echo "jail-metrics: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is not installed on this host"; }

# Both halves of the trust, or no exporter. The compose service fails the same way on its own
# (its bind mounts are create_host_path: false); this just says which step is missing.
require_trust() {
  [ -s "$DIR/server.key" ] && [ -s "$DIR/server.crt" ] \
    || die "no server certificate in $DIR — run: tools/jail-metrics.sh init"
  [ -s "$DIR/client-ca.crt" ] \
    || die "no client CA in $DIR — nothing could authenticate, so the exporter stays down.
  Get the scraper's client CA certificate and run: tools/jail-metrics.sh trust <ca.pem>"
}

# The proof that the exporter is closed to anyone without a client certificate: neither a TLS
# client without one nor a plaintext client may see a single metric. A plain-HTTP request to a
# TLS port can still exit 0 (Go answers it with a 400), so the test is the body, not the exit code.
check() {
  need curl
  local url="127.0.0.1:$JAIL_METRICS_PORT/metrics" body listening=no
  for _ in 1 2 3 4 5 6 7 8 9 10; do  # running and listening yet?
    if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ] \
      && (exec 3<>"/dev/tcp/127.0.0.1/$JAIL_METRICS_PORT") 2>/dev/null; then
      listening=yes
      break
    fi
    sleep 1
  done
  if [ "$listening" = no ]; then
    echo "jail-metrics: $CONTAINER is not serving on :$JAIL_METRICS_PORT — see: tools/jail-metrics.sh logs" >&2
    return 1
  fi
  for body in "$(curl -sk --max-time 5 "https://$url" 2>/dev/null || true)" \
              "$(curl -s --max-time 5 "http://$url" 2>/dev/null || true)"; do
    if grep -q '^node_' <<<"$body"; then
      echo "jail-metrics: the exporter answered a client WITHOUT a certificate" >&2
      return 1
    fi
  done
  echo "jail-metrics: up on :$JAIL_METRICS_PORT — clients without a certificate from the trusted CA are refused"
}

# The claude jail images, by compose service. Codex images carry no claude and are not members.
IMAGE_SERVICES=(claude stack)

# The service's own image: its `image:` if set, else compose's default <project>-<service>. Not
# `config --images <svc>`: that also lists the images of the services it depends on (browser).
image_of() {
  "${compose[@]}" config --format json 2>/dev/null | python3 -c '
import json, sys
d, svc = json.load(sys.stdin), sys.argv[1]
s = d["services"].get(svc)
if s is None:
    sys.exit(1)
print(s.get("image") or f"{d['"'"'name'"'"']}-{svc}")
' "$1"
}

record_images() {
  local out="$DIR/textfile" tmp svc img created ts ver n=0
  mkdir -p "$out"
  chmod 755 "$out"
  tmp="$(mktemp "$out/.jail-image.XXXXXX")"
  {
    echo "# HELP jail_image_built_timestamp_seconds Build time of a claude jail image, labelled with the claude-code it ships."
    echo "# TYPE jail_image_built_timestamp_seconds gauge"
  } >"$tmp"
  for svc in "${IMAGE_SERVICES[@]}"; do
    img="$(image_of "$svc")" || img=""
    created="$(docker image inspect -f '{{.Created}}' "$img" 2>/dev/null)" || {
      echo "jail-metrics: $svc: no built image${img:+ ($img)} — skipped" >&2
      continue
    }
    ts="$(date -d "$created" +%s)" || die "$svc: cannot parse the image build time '$created'"
    ver="$(docker run --rm --pull never --network none --entrypoint /home/node/.local/bin/claude "$img" --version 2>/dev/null \
      | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' | head -n1)" || ver=""
    [ -n "$ver" ] || die "$svc: '$img' has no runnable claude --version"
    printf 'jail_image_built_timestamp_seconds{service="%s",tool="claude-code",version="%s"} %s\n' "$svc" "$ver" "$ts" >>"$tmp"
    echo "jail-metrics: $svc ($img) ships claude-code $ver, built $created" >&2
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] || { rm -f "$tmp"; die "no claude jail image is built — run: tools/jail-metrics.sh rebuild"; }
  chmod 644 "$tmp"
  mv -f "$tmp" "$out/jail-image.prom"
}

case "${1:-}" in
  rebuild)
    shift
    "${compose[@]}" build "$@" "${IMAGE_SERVICES[@]}"
    record_images
    ;;
  image)
    record_images
    ;;
  init)
    need openssl
    [ ! -e "$DIR/server.key" ] || [ "${2:-}" = --force ] \
      || die "$DIR/server.key exists. A new key means the scraper must re-pin the certificate; if that is what you want: init --force"
    mkdir -p "$DIR"
    chmod 700 "$DIR"
    # The files are 0644 inside a 0700 directory: the directory keeps other local users out,
    # while the container (which runs as `nobody` and gets each file as its own bind mount)
    # can still read them. A leaf certificate, not a CA: this key can vouch for nothing else.
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -subj "/CN=$SERVER_NAME" \
      -addext "subjectAltName=DNS:$SERVER_NAME" \
      -addext "basicConstraints=critical,CA:FALSE" \
      -addext "keyUsage=critical,digitalSignature" \
      -addext "extendedKeyUsage=serverAuth" \
      -keyout "$DIR/server.key" -out "$DIR/server.crt" 2>/dev/null
    chmod 644 "$DIR/server.key" "$DIR/server.crt"
    cat >&2 <<MSG
jail-metrics: server key + certificate written to $DIR
  1. give the scraper this host's certificate (public):  tools/jail-metrics.sh server-cert
     it must verify with server name "$SERVER_NAME"
  2. install the scraper's client CA certificate:        tools/jail-metrics.sh trust <ca.pem>
  3. start the exporter:                                 tools/jail-metrics.sh up
MSG
    ;;
  server-cert)
    [ -s "$DIR/server.crt" ] || die "no server certificate yet — run: tools/jail-metrics.sh init"
    cat "$DIR/server.crt"
    ;;
  trust)
    need openssl
    src="${2:-}"
    [ -n "$src" ] || die "usage: tools/jail-metrics.sh trust <ca.pem>   (- reads stdin)"
    [ -d "$DIR" ] || die "run tools/jail-metrics.sh init first"
    pem="$(cat -- "$src")" || die "cannot read $src"
    # Only the CA's public certificate belongs here. A key in the paste means the scraper's
    # private half just left its machine — refuse it rather than quietly store it.
    ! grep -q 'PRIVATE KEY' <<<"$pem" || die "$src contains a PRIVATE KEY. Only the CA certificate is needed; that key should never have left the scraper"
    text="$(openssl x509 -noout -text <<<"$pem" 2>/dev/null)" || die "$src is not a PEM certificate"
    grep -q 'CA:TRUE' <<<"$text" || die "$src is not a CA certificate (basicConstraints CA:TRUE missing) — pass the CA that signs the scraper's client certificate, not the client certificate itself"
    printf '%s\n' "$pem" >"$DIR/client-ca.crt"
    chmod 644 "$DIR/client-ca.crt"
    echo "jail-metrics: trusting clients signed by: $(openssl x509 -noout -subject -enddate <<<"$pem" | paste -sd' ')" >&2
    echo "jail-metrics: apply with: tools/jail-metrics.sh up" >&2
    ;;
  up)
    require_trust
    mkdir -p "$DIR/textfile"   # the textfile collector's mount (create_host_path: false)
    chmod 755 "$DIR/textfile"
    # --force-recreate: each PEM is a single-file bind mount pinned to an inode, so a replaced
    # certificate only reaches the exporter through a new container.
    "${compose[@]}" up -d --quiet-pull --force-recreate node-exporter
    if ! check; then
      "${compose[@]}" rm -sf node-exporter >/dev/null 2>&1 || true
      die "the exporter failed its closed-door check and was stopped"
    fi
    ;;
  check)
    check
    ;;
  down)
    "${compose[@]}" rm -sf node-exporter
    ;;
  status)
    docker ps -a --filter "name=^${CONTAINER}$" --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
    ;;
  logs)
    shift
    docker logs "$@" "$CONTAINER"
    ;;
  pull)
    "${compose[@]}" pull node-exporter
    ;;
  *)
    sed -n '2,20p' "$0" >&2
    exit 2
    ;;
esac
