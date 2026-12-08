#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# 01-setup-matrix-whatsapp-stack.sh
#
# Interactive builder for a self-hosted, LAN/VPN-only Matrix + mautrix-whatsapp
# stack. Designed for servers reachable ONLY through WireGuard or Tailscale:
# no public domain, no port forwarding, no TLS (plaintext HTTP inside the tunnel).
#
# What it builds:
#   - Postgres (one instance; one DB for Synapse + one DB per bridge)
#   - Synapse homeserver (raw IP as server_name, client API on :8008)
#   - N mautrix-whatsapp bridge instances (one per WhatsApp account),
#     optionally sharing an existing gluetun container's network namespace
#     so WhatsApp traffic exits through a commercial VPN.
#
# What it deliberately does NOT do (impossible to automate):
#   - Install FluffyChat on your phone (F-Droid)
#   - Scan the WhatsApp QR codes (!wa login)
# Those steps are printed at the end.
#
set -euo pipefail

# ---------------------------------------------------------------- helpers ---
info() { printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

ask() { # ask "Prompt" "default" -> echoes answer
  local prompt="$1" default="${2:-}" ans
  if [ -n "$default" ]; then
    read -rp "$prompt [$default]: " ans; echo "${ans:-$default}"
  else
    read -rp "$prompt: " ans; echo "$ans"
  fi
}

ask_secret() { # hidden input, asked twice
  local prompt="$1" a b
  while :; do
    read -rsp "$prompt: " a; echo >&2
    read -rsp "Repeat to confirm: " b; echo >&2
    [ "$a" = "$b" ] && [ -n "$a" ] && { echo "$a"; return; }
    warn "Empty or mismatched — try again." >&2
  done
}

ask_req() { # required input, shows an example instead of a default
  local prompt="$1" example="$2" ans
  while :; do
    read -rp "$prompt (e.g. $example): " ans
    [ -n "$ans" ] && { echo "$ans"; return; }
    warn "This value is required — please enter one." >&2
  done
}

ask_yn() { # ask_yn "Prompt" y|n  -> return 0 for yes
  local prompt="$1" default="${2:-y}" hint ans
  [ "$default" = "y" ] && hint="[Y/n]" || hint="[y/N]"
  read -rp "$prompt $hint: " ans
  ans="${ans:-$default}"
  case "${ans,,}" in y|yes) return 0 ;; *) return 1 ;; esac
}

pause() { read -rp "$(printf '\033[1;33m[⏸]\033[0m %s — press ENTER to continue... ' "$*")" _; }

# WHY not just /etc/timezone: it only exists on Debian-family systems; Arch,
# Fedora etc. only have the /etc/localtime symlink (or timedatectl).
detect_tz() {
  local tz=""
  [ -r /etc/timezone ] && tz=$(head -n1 /etc/timezone)
  [ -z "$tz" ] && tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [ -z "$tz" ] && [ -L /etc/localtime ] && tz=$(readlink /etc/localtime | sed 's|.*/zoneinfo/||')
  echo "${tz:-Etc/UTC}"
}

# ------------------------------------------------------- dependency check ---
cat <<'BANNER'
=====================================================================
  Self-hosted Matrix + mautrix-whatsapp stack builder
  (VPN-only / LAN-only deployment — WireGuard or Tailscale ingress)
=====================================================================

This script requires the following on THIS server:

  - docker            (daemon running, and your user allowed to use it —
                       member of the 'docker' group, or root; sudo is
                       NOT needed)
  - docker compose    (the v2 plugin: `docker compose version` works)
  - curl, sed         (standard on any distro)
  - A WireGuard or Tailscale interface already up, so the server has
    a stable VPN-side IP (that IP becomes your Matrix server_name and
    is PERMANENT — it gets baked into every user and room ID).

BANNER

if ! ask_yn "Do you have Docker and the dependencies above installed?"; then
  cat <<'HINT'

Install hints (Debian):
  sudo apt update && sudo apt install -y docker.io docker-compose-plugin curl
  sudo systemctl enable --now docker
  # let your user run docker (this script then needs no sudo at all):
  sudo usermod -aG docker "$USER" && newgrp docker

Re-run this script when ready.
HINT
  exit 1
fi

# Verify for real — a Y answer is not proof.
for bin in docker curl sed; do
  command -v "$bin" >/dev/null || die "'$bin' not found in PATH."
done
docker compose version >/dev/null 2>&1 || die "docker compose v2 plugin not available."
docker info >/dev/null 2>&1 || die "Cannot talk to the Docker daemon (is it running? is your user in the 'docker' group?)."

# --- ROOT-OWNED VOLUME FILES WITHOUT SUDO ------------------------------------
# WHY: the files we must edit (homeserver.yaml, config.yaml, registrations)
# live under Docker's volume directory, which only root can write. Anyone who
# can talk to the Docker daemon can already act as root through it, so
# instead of requiring sudo we run each file operation in a throwaway
# container (no network) that bind-mounts the volume directory at the SAME
# path — every $SYN_PATH / $BRG_PATH below works unchanged. As real root,
# the commands run directly.
VOLROOT="$(docker info -f '{{.DockerRootDir}}')/volumes"
HELPER_IMG="debian:12-slim"   # ships perl-base, sed, grep, coreutils
if [ "$(id -u)" -ne 0 ]; then
  docker image inspect "$HELPER_IMG" >/dev/null 2>&1 \
    || docker pull -q "$HELPER_IMG" >/dev/null \
    || die "Could not pull helper image '$HELPER_IMG'."
fi
asroot() {     # run a command as root on volume files; never reads our stdin
  if [ "$(id -u)" -eq 0 ]; then "$@" </dev/null
  else docker run --rm --network none -v "$VOLROOT:$VOLROOT" "$HELPER_IMG" "$@" </dev/null
  fi
}
asroot_in() {  # same, but feeds our stdin to the command (for tee)
  if [ "$(id -u)" -eq 0 ]; then "$@"
  else docker run --rm -i --network none -v "$VOLROOT:$VOLROOT" "$HELPER_IMG" "$@"
  fi
}
edit_as_root() { # open a root-owned file in the host's editor via a private copy
  local f="$1" tmp
  tmp=$(mktemp); chmod 600 "$tmp"
  asroot cat "$f" > "$tmp"
  "${EDITOR:-nano}" "$tmp"
  # 'cat >' rewrites in place, so the file keeps its owner and mode.
  # shellcheck disable=SC2016  # $1 is expanded by the inner sh, on purpose
  asroot_in sh -c 'cat > "$1"' _ "$f" < "$tmp"
  rm -f "$tmp"
}
ok "Dependencies verified."

# ------------------------------------------------------------ user inputs ---
echo
info "=== Deployment specifics — answer per your scenario ==="
echo

# WHY validate the IP: it becomes the Matrix server_name, which is baked into
# every user and room ID and can never be changed. A typo used to surface only
# later, as an obscure "cannot assign requested address" from compose — or not
# at all until the phone could not connect. So the answer must be a well-formed
# IPv4 address that is assigned to an interface of THIS host right now.
valid_ipv4() {
  local a b c d o
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r a b c d <<<"$1"
  for o in "$a" "$b" "$c" "$d"; do
    [ "$((10#$o))" -le 255 ] || return 1
  done
}
# One "ADDRESS INTERFACE" line per usable IPv4 address of this host. Loopback
# and Docker's own bridges (docker0, br-<id>) are left out: they exist on the
# host, but no phone can reach them, so they must not pass the check.
# 'hostname -I' is the fallback for systems without iproute2 (no interface names).
host_ipv4s() {
  local out=""
  out=$(ip -4 -o addr show 2>/dev/null | awk '$2 !~ /^(lo|docker[0-9]+|br-[0-9a-f]+)$/ { sub(/\/.*/, "", $4); print $4, $2 }' || true)
  [ -n "$out" ] || out=$(hostname -I 2>/dev/null | tr -s ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' || true)
  echo "$out"
}

HOST_ADDRS=$(host_ipv4s)
if [ -n "$HOST_ADDRS" ]; then
  info "IPv4 addresses found on this server (pick the one your phone reaches through the VPN):"
  while read -r addr iface; do
    printf '      %-15s %s\n' "$addr" "${iface:+($iface)}"
  done <<<"$HOST_ADDRS"
  echo
fi

while :; do
  SERVER_IP=$(ask_req "VPN-side IP of this server — becomes the Matrix server_name and CANNOT be changed later" "WireGuard: 10.8.0.1 · Tailscale: 100.101.102.5 · LAN reached through the VPN: 192.168.0.10")
  if ! valid_ipv4 "$SERVER_IP"; then
    warn "'$SERVER_IP' is not an IPv4 address (four numbers from 0 to 255 separated by dots, e.g. 10.8.0.1)."
    continue
  fi
  case "$SERVER_IP" in
    127.*|0.*) warn "'$SERVER_IP' is a loopback/unspecified address — your phone could never reach it."; continue ;;
  esac
  if [ -z "$HOST_ADDRS" ]; then
    warn "Could not list this server's addresses (neither 'ip' nor 'hostname -I' worked), so $SERVER_IP cannot be verified."
    ask_yn "Use $SERVER_IP anyway? Double-check it — it is permanent" n && break
    continue
  fi
  if awk -v ip="$SERVER_IP" '$1 == ip { found = 1 } END { exit !found }' <<<"$HOST_ADDRS"; then
    ok "$SERVER_IP is assigned to this server."
    break
  fi
  warn "$SERVER_IP is not assigned to any interface of this server (see the list above). Is the WireGuard/Tailscale interface up?"
done

WORKDIR=$(ask "Working directory for the stack (its basename becomes the Docker volume prefix)" "$HOME/matrix")
# Compose v2 normalizes project names (lowercase, [a-z0-9_-] only). We pin the
# name explicitly in compose.yml below so the volume prefix is EXACTLY this
# value — guessing from the directory name breaks on e.g. ~/Matrix-Stack.
PROJECT=$(basename "$WORKDIR" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g')
[ -n "$PROJECT" ] || die "Could not derive a valid project name from '$WORKDIR'."

NET_NAME=$(ask "Name of the shared Docker network" "matrix_net")

TZ_VAL=$(ask "Timezone for containers (Area/City format, e.g. America/New_York, Europe/Berlin, Asia/Tokyo)" "$(detect_tz)")

SYNAPSE_PORT=$(ask "Synapse client API port on the host (clients will connect to http://$SERVER_IP:<port>)" "8008")

NUM_BRIDGES=$(ask "How many WhatsApp accounts? (= bridge instances, one per phone number; e.g. 1, 2, 3)" "2")
case "$NUM_BRIDGES" in ''|*[!0-9]*) die "Must be a number." ;; esac
[ "$NUM_BRIDGES" -ge 1 ] || die "Need at least 1 bridge."

BASE_BRIDGE_PORT=$(ask "First bridge appservice port (each next bridge = port+1)" "29318")

USE_GLUETUN=false
GLUETUN_NAME=""
if ask_yn "Route the bridges' WhatsApp traffic through an EXISTING gluetun container?" n; then
  USE_GLUETUN=true
  GLUETUN_NAME=$(ask "Name of the running gluetun container" "gluetun")
  docker inspect "$GLUETUN_NAME" >/dev/null 2>&1 || die "Container '$GLUETUN_NAME' not found. Start gluetun first, then re-run."
  cat <<EOF

  WHY this matters: with network_mode: container:$GLUETUN_NAME the bridges
  live INSIDE gluetun's network namespace. Consequences:
    - Synapse must reach each bridge at  ${GLUETUN_NAME}:<port>  (never the
      bridge's own container name — it has no address of its own).
    - Two bridges in one namespace cannot bind the same port, hence the
      per-bridge port increment ($BASE_BRIDGE_PORT, $((BASE_BRIDGE_PORT+1)), ...).
    - This script will attach gluetun to '$NET_NAME' so Synapse can reach it.
      You do NOT need to publish the bridge ports on gluetun unless you
      also want to reach them from the HOST (you normally don't).

EOF
  pause "Read the above"
fi

MATRIX_USER=$(ask_req "Matrix username to create — localpart only, lowercase, no spaces; full ID becomes @<name>:$SERVER_IP" "alice, bob.smith, family_admin")
MATRIX_PASS=$(ask_secret "Password for @$MATRIX_USER:$SERVER_IP (8+ chars recommended; input is hidden)")

# WHY a strict character check: this password is embedded in each bridge's
# connection URI (where @ : / ? # % change its meaning), in homeserver.yaml and
# in .env inside single quotes, and it passes through sed and perl on the way
# (where ' " \ | & $ \` and spaces break the edit). It used to be advice only;
# a bad character surfaced much later as a bridge that could not connect.
while :; do
  PG_PASS=$(ask_secret "Password for the Postgres 'synapse' superuser — used by Synapse and all bridges (letters, digits and symbols like . _ - + = ! * ^ , are fine; input is hidden)")
  case "$PG_PASS" in
    *[@:/?#%\'\"\\\|\&\$\`[:space:]]*)
      warn "That password contains one of  @ : / ? # % ' \" \\ | & \$ \`  or a space, which break the database connection settings — choose another." ;;
    *) break ;;
  esac
done

echo
info "Summary:"
echo "  server_name / IP : $SERVER_IP"
echo "  workdir / project: $WORKDIR  (volumes prefixed '${PROJECT}_')"
echo "  network          : $NET_NAME"
echo "  synapse port     : $SYNAPSE_PORT"
echo "  bridges          : $NUM_BRIDGES (ports from $BASE_BRIDGE_PORT)"
echo "  gluetun          : $([ "$USE_GLUETUN" = true ] && echo "yes ($GLUETUN_NAME)" || echo no)"
echo "  matrix user      : @$MATRIX_USER:$SERVER_IP"
ask_yn "Proceed with this configuration?" y || die "Aborted."

# --------------------------------------------- naming helpers per bridge i ---
# Bridge 1 keeps the unsuffixed names (matches upstream defaults), bridge N>1
# gets a numeric suffix. WHY: every identity a bridge presents to Synapse
# (appservice id, bot username, ghost-user namespace, tokens, port, database)
# must be unique, or Synapse cannot tell the bridges apart and BOTH break.
svc_name()  { [ "$1" -eq 1 ] && echo "mautrix-whatsapp"        || echo "mautrix-whatsapp-$1"; }
vol_name()  { [ "$1" -eq 1 ] && echo "whatsapp_data"           || echo "whatsapp_data_$1"; }
db_name()   { [ "$1" -eq 1 ] && echo "whatsapp"                || echo "whatsapp$1"; }
as_id()     { [ "$1" -eq 1 ] && echo "whatsapp"                || echo "whatsapp$1"; }
bot_name()  { [ "$1" -eq 1 ] && echo "whatsappbot"             || echo "whatsappbot$1"; }
tmpl_pfx()  { [ "$1" -eq 1 ] && echo "whatsapp"                || echo "whatsapp$1"; }
reg_name()  { [ "$1" -eq 1 ] && echo "whatsapp-registration.yaml" || echo "whatsapp$1-registration.yaml"; }
brg_port()  { echo $((BASE_BRIDGE_PORT + $1 - 1)); }

# ------------------------------------------------------------ the network ---
if ! docker network inspect "$NET_NAME" >/dev/null 2>&1; then
  docker network create "$NET_NAME"
  ok "Created network '$NET_NAME'."
else
  ok "Network '$NET_NAME' already exists."
fi
# WHY external network: its lifetime is decoupled from any one compose project,
# so Synapse, Postgres and gluetun can meet on it regardless of who started what.

if [ "$USE_GLUETUN" = true ]; then
  # WHY check first: the old 'connect || ok "already on"' reported ANY connect
  # failure as success, hiding real errors (e.g. a network name typo).
  # WHY capture first instead of '| grep -q': under 'set -o pipefail', grep -q
  # exits at the first match, the writer can die of SIGPIPE (141) and the whole
  # test turns false at random (real bug hit in script 02's ntfy user check).
  GLUETUN_NETS=$(docker inspect -f '{{json .NetworkSettings.Networks}}' "$GLUETUN_NAME")
  if grep -q "\"$NET_NAME\"" <<<"$GLUETUN_NETS"; then
    ok "'$GLUETUN_NAME' already on '$NET_NAME'."
  elif docker network connect "$NET_NAME" "$GLUETUN_NAME"; then
    ok "Attached '$GLUETUN_NAME' to '$NET_NAME'."
  else
    die "Could not attach '$GLUETUN_NAME' to '$NET_NAME' (see the docker error above)."
  fi
fi

# ------------------------------------------------------ compose generation ---
mkdir -p "$WORKDIR"
cd "$WORKDIR"
COMPOSE="$WORKDIR/compose.yml"

# WHY .env: the Postgres password used to be written inside compose.yml. It
# now lives in a separate .env (mode 600) that compose reads automatically from
# this directory, so compose.yml holds no secret and can be shown or shared.
# Single quotes make compose take the value literally.
# WHY not overwrite the file: the directory may already have a .env with other
# variables; only the POSTGRES_PASSWORD line is replaced.
ENVFILE="$WORKDIR/.env"
info "Writing the Postgres password to $ENVFILE (mode 600)"
touch "$ENVFILE"
chmod 600 "$ENVFILE"
ENV_REST=$(grep -v '^POSTGRES_PASSWORD=' "$ENVFILE" || true)
{
  [ -z "$ENV_REST" ] || printf '%s\n' "$ENV_REST"
  printf "POSTGRES_PASSWORD='%s'\n" "$PG_PASS"
} > "$ENVFILE"

info "Writing $COMPOSE"
# WHY 600: the file no longer holds the password, but it still describes the
# whole deployment; the default umask would make it world-readable (644).
# 'install' also resets the mode of a file left over from a previous run.
install -m 600 /dev/null "$COMPOSE"
cat > "$COMPOSE" <<EOF
# Generated by 01-setup-matrix-whatsapp-stack.sh — $(date -Iseconds)
# WHY 'name': pins the compose project name so named volumes are prefixed
# '${PROJECT}_' exactly, matching what this script looks up with
# 'docker volume inspect' — independent of the directory's actual name.
name: $PROJECT
services:
  postgres:
    image: postgres:16-alpine
    container_name: matrix-postgres
    environment:
      POSTGRES_USER: synapse
      # Read from .env next to this file (mode 600), never written here.
      POSTGRES_PASSWORD: \${POSTGRES_PASSWORD:?not set — $WORKDIR/.env is missing; re-run script 01}
      POSTGRES_DB: synapse
      # WHY locale=C: Synapse refuses to start on a database whose collation
      # is not C — this must be set at initdb time, it cannot be changed later.
      POSTGRES_INITDB_ARGS: "--encoding=UTF8 --locale=C"
      TZ: '$TZ_VAL'
    volumes:
      - postgres_data:/var/lib/postgresql/data
    networks:
      - $NET_NAME
    restart: unless-stopped

  synapse:
    image: matrixdotorg/synapse:latest
    container_name: synapse
    environment:
      SYNAPSE_SERVER_NAME: '$SERVER_IP'
      SYNAPSE_REPORT_STATS: 'no'
      TZ: '$TZ_VAL'
    volumes:
      - synapse_data:/data
    ports:
      # Bound to the VPN IP only — invisible on any other interface.
      - "$SERVER_IP:$SYNAPSE_PORT:8008"
    networks:
      - $NET_NAME
    depends_on:
      - postgres
    restart: unless-stopped
EOF

for i in $(seq 1 "$NUM_BRIDGES"); do
  SVC=$(svc_name "$i"); VOL=$(vol_name "$i")
  if [ "$USE_GLUETUN" = true ]; then
    cat >> "$COMPOSE" <<EOF

  $SVC:
    image: dock.mau.dev/mautrix/whatsapp:latest
    container_name: $SVC
    # WHY: shares gluetun's network namespace so WhatsApp traffic exits the VPN.
    # Side effect: this container has NO name/address on any Docker network;
    # Synapse reaches it at ${GLUETUN_NAME}:$(brg_port "$i").
    network_mode: "container:$GLUETUN_NAME"
    volumes:
      - $VOL:/data
    depends_on:
      - synapse
    restart: unless-stopped
EOF
  else
    cat >> "$COMPOSE" <<EOF

  $SVC:
    image: dock.mau.dev/mautrix/whatsapp:latest
    container_name: $SVC
    volumes:
      - $VOL:/data
    networks:
      - $NET_NAME
    depends_on:
      - synapse
    restart: unless-stopped
EOF
  fi
done

cat >> "$COMPOSE" <<EOF

networks:
  $NET_NAME:
    name: $NET_NAME
    external: true

volumes:
  postgres_data:
  synapse_data:
EOF
for i in $(seq 1 "$NUM_BRIDGES"); do
  echo "  $(vol_name "$i"):" >> "$COMPOSE"
done
ok "Compose file written."

# ------------------------------------------------------------- postgres up ---
info "Starting Postgres..."
# Remember which Postgres container was running: if this 'up' recreates it
# (re-run with a changed password, TZ or image), Synapse must be restarted
# below — see the note at "Starting Synapse".
PG_ID_BEFORE=$(docker inspect -f '{{.Id}}' matrix-postgres 2>/dev/null || true)
docker compose up -d postgres
info "Waiting for Postgres to accept connections..."
for _ in $(seq 1 30); do
  docker exec matrix-postgres pg_isready -U synapse >/dev/null 2>&1 && break
  sleep 2
done
docker exec matrix-postgres pg_isready -U synapse >/dev/null 2>&1 || die "Postgres never became ready."
ok "Postgres is up."

# One database per bridge. WHY: each bridge keeps its own session/portal
# state; sharing a database would collide table-for-table.
for i in $(seq 1 "$NUM_BRIDGES"); do
  DB=$(db_name "$i")
  # Captured first: see the pipefail/SIGPIPE note at the gluetun network check.
  DBS=$(docker exec matrix-postgres psql -U synapse -lqt | cut -d'|' -f1)
  if grep -qw "$DB" <<<"$DBS"; then
    ok "Database '$DB' already exists."
  else
    docker exec matrix-postgres createdb -U synapse -O synapse "$DB"
    ok "Created database '$DB'."
  fi
done

# -------------------------------------------------------- synapse generate ---
info "Generating Synapse config (homeserver.yaml + signing key)..."
docker compose run --rm synapse generate
SYN_PATH=$(docker volume inspect --format '{{.Mountpoint}}' "${PROJECT}_synapse_data")
[ -n "$SYN_PATH" ] || die "Could not locate the synapse_data volume."
# Fail fast here: if generate silently failed, every later step (perl patch,
# registrations, chown) would misfire in confusing ways.
asroot test -f "$SYN_PATH/homeserver.yaml" \
  || die "Synapse 'generate' did not produce $SYN_PATH/homeserver.yaml — check: docker compose logs synapse"
info "Synapse volume on host: $SYN_PATH"

# --- switch database from sqlite to postgres --------------------------------
# WHY: 'generate' always writes an sqlite config; the whole stack standardizes
# on Postgres. The perl slurp replaces the exact generated block.
# On a re-run 'generate' keeps the existing homeserver.yaml, so check first:
# reporting "patched" when nothing was touched hides what actually happened.
if asroot grep -q "name: psycopg2" "$SYN_PATH/homeserver.yaml"; then
  ok "homeserver.yaml already uses Postgres — nothing to patch (re-run)."
else
  info "Patching homeserver.yaml: sqlite -> postgres..."
  asroot perl -0777 -pi -e "s/database:\n  name: sqlite3\n  args:\n    database: [^\n]*\n/database:\n  name: psycopg2\n  args:\n    user: synapse\n    password: '$PG_PASS'\n    database: synapse\n    host: postgres\n    cp_min: 5\n    cp_max: 10\n/s" \
    "$SYN_PATH/homeserver.yaml"
  if asroot grep -q "name: psycopg2" "$SYN_PATH/homeserver.yaml"; then
    ok "Database block patched to Postgres."
  else
    warn "Automatic patch did not match (Synapse changed its generated layout?)."
    warn "Opening the file — replace the 'database:' block manually with:"
    cat <<EOF
database:
  name: psycopg2
  args:
    user: synapse
    password: '$PG_PASS'
    database: synapse
    host: postgres
    cp_min: 5
    cp_max: 10
EOF
    pause "Then save and exit the editor"
    edit_as_root "$SYN_PATH/homeserver.yaml"
  fi
fi

# --- THE 991:991 RULE --------------------------------------------------------
# WHY: Synapse runs as UID/GID 991 inside its container. Any file we touch
# from the host becomes root-owned and Synapse fails with 'permission denied'
# on the signing key. Re-applied after EVERY host-side edit in this script.
asroot chown -R 991:991 "$SYN_PATH"
ok "Ownership fixed (991:991)."

# --------------------------------------------------------------- synapse up ---
info "Starting Synapse..."
# WHY: when the Postgres container is recreated under a Synapse that keeps
# running, Synapse's pooled DB connections point at the dead container
# ("psycopg2.InterfaceError: connection already closed"); every request then
# fails with HTTP 500 until Synapse restarts (real bug hit on a re-run with a
# changed compose.yml — the script died at user creation). No data is lost.
SYN_WAS_RUNNING=$(docker inspect -f '{{.State.Running}}' synapse 2>/dev/null || echo false)
PG_ID_AFTER=$(docker inspect -f '{{.Id}}' matrix-postgres 2>/dev/null || true)
docker compose up -d synapse
if [ "$SYN_WAS_RUNNING" = "true" ] && [ -n "$PG_ID_BEFORE" ] && [ "$PG_ID_BEFORE" != "$PG_ID_AFTER" ]; then
  info "Postgres was recreated under a running Synapse — restarting Synapse to drop its dead DB connections..."
  docker compose restart synapse
fi
info "Waiting for the client API at http://$SERVER_IP:$SYNAPSE_PORT ..."
for _ in $(seq 1 30); do
  curl -fs "http://$SERVER_IP:$SYNAPSE_PORT/_matrix/client/versions" >/dev/null 2>&1 && break
  sleep 2
done
curl -fs "http://$SERVER_IP:$SYNAPSE_PORT/_matrix/client/versions" >/dev/null 2>&1 \
  || die "Synapse client API never answered. Check: docker compose logs synapse"
ok "Synapse is answering."

# ------------------------------------------------------------ matrix user ---
# Registration is closed by default (correct for a private server); the
# generated registration_shared_secret lets us create users administratively.
# WHY capture the output: "already exists" (normal on a re-run) and a real
# failure both exit 1; telling them apart needs Synapse's actual answer.
info "Creating Matrix user @$MATRIX_USER:$SERVER_IP ..."
if REG_OUT=$(docker exec synapse register_new_matrix_user -c /data/homeserver.yaml \
     -u "$MATRIX_USER" -p "$MATRIX_PASS" -a http://localhost:8008 2>&1); then
  ok "User created (as server admin)."
elif grep -q "User ID already taken" <<<"$REG_OUT"; then
  ok "User @$MATRIX_USER:$SERVER_IP already exists — kept as is (password NOT changed)."
else
  # WHY stop here: without this account nobody can log in, and the bridges'
  # admin permission is granted to exactly this Matrix ID — continuing would
  # build a stack no one can use. Everything up to here is idempotent, so
  # fixing the input and re-running is safe.
  warn "User creation FAILED — Synapse said:"
  while IFS= read -r line; do printf '      %s\n' "$line"; done <<<"$REG_OUT" >&2
  die "Cannot continue without the Matrix user @$MATRIX_USER:$SERVER_IP. Fix the cause above and re-run this script."
fi

# ============================================================ bridge loop ===
for i in $(seq 1 "$NUM_BRIDGES"); do
  SVC=$(svc_name "$i"); VOL=$(vol_name "$i"); PORT=$(brg_port "$i")
  ID=$(as_id "$i"); BOT=$(bot_name "$i"); PFX=$(tmpl_pfx "$i")
  DB=$(db_name "$i"); REG=$(reg_name "$i")
  if [ "$USE_GLUETUN" = true ]; then APPHOST="$GLUETUN_NAME"; else APPHOST="$SVC"; fi

  echo
  info "=== Bridge $i/$NUM_BRIDGES: $SVC (port $PORT, db $DB, ghosts '${PFX}_*') ==="

  # The bridge image only GENERATES the example config when none exists; with
  # a config already present, a bare 'run' starts a full second bridge
  # instance on the same database and never exits (real bug hit on re-run:
  # the script hung, and two instances shared one WhatsApp session). So on a
  # re-run, keep the existing config and go straight to the (idempotent) edits.
  BRG_PATH=$(docker volume inspect --format '{{.Mountpoint}}' "${PROJECT}_${VOL}" 2>/dev/null || true)
  if [ -n "$BRG_PATH" ] && asroot test -f "$BRG_PATH/config.yaml"; then
    ok "Existing config.yaml found — keeping it (re-run)."
  else
    info "Generating example config..."
    docker compose run --rm "$SVC" >/dev/null 2>&1 || true
    BRG_PATH=$(docker volume inspect --format '{{.Mountpoint}}' "${PROJECT}_${VOL}")
  fi
  CFG="$BRG_PATH/config.yaml"
  asroot test -f "$CFG" || die "No config.yaml generated for $SVC. Check: docker compose logs $SVC"

  info "Applying config edits (best effort — a review pause follows)..."
  # WHY each edit exists:
  #  address http://synapse:8008 .... how the bridge reaches Synapse (docker net)
  #  domain = $SERVER_IP ............ must equal server_name exactly
  #  hostname 0.0.0.0 ............... the bridge listener MUST bind all
  #                                   interfaces; 127.0.0.1 makes it
  #                                   unreachable from Synapse (real bug hit)
  #  appservice.address ............. the URL SYNAPSE uses to call the bridge;
  #                                   with gluetun this MUST be gluetun:<port>
  #  unique id/bot/username_template  see the uniqueness rule above; the
  #                                   username_template is the critical one —
  #                                   overlapping ghost namespaces break BOTH
  #                                   bridges
  #  database uri ................... bridge fails at startup without it
  #  homeserver.address (scoped) .... matched inside the 'homeserver:' block
  #                                   instead of by literal example value: the
  #                                   example changed to http://example.localhost:8008
  #                                   and the literal seds silently missed it
  #  bridge.permissions ............. the bridge REFUSES TO START (FTL
  #                                   "bridge.permissions not configured")
  #                                   while the example.com entries remain;
  #                                   our server gets 'user', our Matrix
  #                                   account gets 'admin' (needed for login)
  #  network.os_name ................ every bridge showed up identically as
  #                                   "Mautrix-WhatsApp bridge" in WhatsApp >
  #                                   Linked devices, so you couldn't tell which
  #                                   row belonged to which bridge. Takes effect
  #                                   at the next login/relogin only.
  #  network.send_presence_on_typing  the bridge otherwise behaves like a
  #                                   WhatsApp Web tab that is never in the
  #                                   foreground ("full presence bridging is not
  #                                   supported"), so the phone's "last active"
  #                                   for the device stays frozen at the last
  #                                   relogin. Suspected cause of WhatsApp
  #                                   closing the "inactive Desktop session"
  #                                   while list-logins said CONNECTED. Side
  #                                   effect: you show "online" while typing
  #                                   from Matrix, and the phone may hold back
  #                                   its own WhatsApp notifications meanwhile.
  OSN="Mautrix-WhatsApp bridge $i"
  asroot sed -i \
    -e "/^network:/,/^[a-z]/ s|^    os_name: .*|    os_name: $OSN|" \
    -e "/^network:/,/^[a-z]/ s|^    send_presence_on_typing: .*|    send_presence_on_typing: true|" \
    -e "/^homeserver:/,/^[a-z]/ s|^    address: .*|    address: http://synapse:8008|" \
    -e "s|address: https://matrix.example.com|address: http://synapse:8008|" \
    -e "s|address: https://example.com|address: http://synapse:8008|" \
    -e "s|\"example.com\": user|\"$SERVER_IP\": user|" \
    -e "s|\"@admin:example.com\": admin|\"@$MATRIX_USER:$SERVER_IP\": admin|" \
    -e "s|domain: example.com|domain: $SERVER_IP|" \
    -e "s|hostname: 127.0.0.1|hostname: 0.0.0.0|" \
    -e "s|address: http://localhost:29318|address: http://$APPHOST:$PORT|" \
    -e "s|port: 29318|port: $PORT|" \
    -e "s|id: whatsapp$|id: $ID|" \
    -e "s|username: whatsappbot$|username: $BOT|" \
    -e "s|username_template: .*|username_template: ${PFX}_{{.}}|" \
    -e "s|type: sqlite3.*|type: postgres|" \
    -e "s|uri: .*sqlite.*|uri: postgres://synapse:$PG_PASS@postgres/$DB?sslmode=disable|" \
    -e "s|uri: postgres://.*|uri: postgres://synapse:$PG_PASS@postgres/$DB?sslmode=disable|" \
    "$CFG"

  cat <<EOF

  ------------------------------------------------------------------
  MANUAL REVIEW REQUIRED — mautrix-whatsapp's config layout changes
  between releases, so verify these values in the editor that opens:

    network:
      os_name:                 $OSN   <-- name in WhatsApp > Linked devices (next relogin)
      send_presence_on_typing: true
    homeserver:
      address:  http://synapse:8008
      domain:   $SERVER_IP
    appservice:
      address:  http://$APPHOST:$PORT     <-- what SYNAPSE dials
      hostname: 0.0.0.0                   <-- what the BRIDGE binds
      port:     $PORT
      id:       $ID
      bot / username:      $BOT
    username_template:     ${PFX}_{{.}}
    bridge:
      permissions:
        "*": relay
        "$SERVER_IP": user
        "@$MATRIX_USER:$SERVER_IP": admin   <-- bridge won't start without real entries
    database:
      type: postgres
      uri:  postgres://synapse:<password>@postgres/$DB?sslmode=disable
  ------------------------------------------------------------------
EOF
  pause "Press ENTER to open the config in an editor"
  edit_as_root "$CFG"

  info "Generating the appservice registration..."
  docker compose run --rm "$SVC" /usr/bin/mautrix-whatsapp --generate-registration \
    || docker compose run --rm "$SVC" /usr/bin/mautrix-whatsapp -g \
    || die "Registration generation failed for $SVC — check its logs."
  asroot test -f "$BRG_PATH/registration.yaml" || die "registration.yaml missing for $SVC."

  # WHY the copy: registration.yaml is the shared-secret contract (tokens,
  # bot user, ghost namespace, callback URL) between homeserver and bridge —
  # Synapse must be able to read its own copy.
  asroot cp "$BRG_PATH/registration.yaml" "$SYN_PATH/$REG"

  # WHY register only NOW: a half-configured appservice with an overlapping
  # namespace breaks already-working bridges the moment Synapse restarts.
  # This loop fully configures each bridge BEFORE registering it.
  if ! asroot grep -q "^app_service_config_files:" "$SYN_PATH/homeserver.yaml"; then
    printf '\napp_service_config_files:\n' | asroot_in tee -a "$SYN_PATH/homeserver.yaml" >/dev/null
  fi
  if ! asroot grep -q "/data/$REG" "$SYN_PATH/homeserver.yaml"; then
    printf '  - /data/%s\n' "$REG" | asroot_in tee -a "$SYN_PATH/homeserver.yaml" >/dev/null
  fi
  ok "Registered /data/$REG in homeserver.yaml."
done

# --- THE REGENERATION RULE (final leg) ---------------------------------------
# Host-side edits happened -> chown; Synapse only reads registrations at
# startup -> restart. Skipping the restart = messages silently never arrive
# (real bug hit during the original build).
asroot chown -R 991:991 "$SYN_PATH"
info "Restarting Synapse to load the appservice registrations..."
docker compose restart synapse
sleep 5

info "Starting all bridges..."
# Bridges that were ALREADY running (re-run) must be restarted, not just
# 'up -d'-ed: '--generate-registration' rotated their tokens and Synapse now
# holds the new ones, but a running bridge keeps the old ones in memory and
# goes silent (real bug hit on re-run). The restart also produces a fresh
# "Bridge started" for the health gate below, which otherwise times out on
# bridges that 'up -d' left untouched.
RUNNING=""
for i in $(seq 1 "$NUM_BRIDGES"); do
  SVC=$(svc_name "$i")
  [ "$(docker inspect -f '{{.State.Running}}' "$SVC" 2>/dev/null || echo false)" = "true" ] \
    && RUNNING="$RUNNING $SVC"
done
START_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker compose up -d
if [ -n "$RUNNING" ]; then
  info "Restarting already-running bridge(s) to load the new config/tokens:$RUNNING"
  # shellcheck disable=SC2086  # word splitting of the service list is intended
  docker compose restart $RUNNING
fi

# --- HEALTH GATE -------------------------------------------------------------
# WHY: 'up -d' succeeds even when a bridge immediately dies on a config error
# and enters a restart loop (real bug hit: FTL "bridge.permissions not
# configured", while this script still printed "finished"). A bridge only
# counts as healthy when it logged "Bridge started" (which comes after the
# appservice ping to Synapse succeeds) AND it is still running afterwards.
info "Waiting for each bridge to start cleanly (up to 90s each)..."
FAILED=""
for i in $(seq 1 "$NUM_BRIDGES"); do
  SVC=$(svc_name "$i"); state="timeout"
  for _ in $(seq 1 45); do
    LOGS=$(docker logs --since "$START_TS" "$SVC" 2>&1 || true)
    if grep -q "FTL" <<<"$LOGS"; then state="fatal"; break; fi
    if grep -q "Bridge started" <<<"$LOGS"; then
      sleep 3
      [ "$(docker inspect -f '{{.State.Running}} {{.State.Restarting}}' "$SVC")" = "true false" ] \
        && state="ok" || state="crashed"
      break
    fi
    sleep 2
  done
  if [ "$state" = "ok" ]; then
    ok "$SVC: started, appservice ping OK."
  else
    warn "$SVC: NOT healthy ($state). Last log lines:"
    docker logs --since "$START_TS" --tail 15 "$SVC" 2>&1 | sed 's/^/      /' >&2
    FAILED="$FAILED $SVC"
  fi
done
docker compose ps
[ -z "$FAILED" ] || die "Bridge(s) failed to start:$FAILED — fix their config.yaml, then: docker compose -f $COMPOSE restart$FAILED"

# ---------------------------------------------------------- manual steps ----
cat <<EOF

=====================================================================
  SERVER SIDE: DONE.  THE REST CANNOT BE AUTOMATED — DO THIS NOW:
=====================================================================

  1. On your phone, connect the WireGuard/Tailscale tunnel that reaches
     $SERVER_IP.

  2. Install FluffyChat:
        F-Droid  ->  search "FluffyChat"  ->  install
     (Any Matrix client works, but FluffyChat has full Spaces support,
      which is how your WhatsApp chats will be grouped.)

  3. In FluffyChat, log in to YOUR homeserver:
        Homeserver:  http://$SERVER_IP:$SYNAPSE_PORT
        Username:    $MATRIX_USER
        Password:    (the one you entered)

  4. Link each WhatsApp account — one bridge at a time:
EOF
for i in $(seq 1 "$NUM_BRIDGES"); do
  cat <<EOF
        Bridge $i:  start a DM with  @$(bot_name "$i"):$SERVER_IP
                   send:            !wa login
                   then on the phone that owns WhatsApp account $i:
                   WhatsApp -> Settings -> Linked Devices -> scan the QR
EOF
done
cat <<EOF

  5. Your chats appear as rooms inside a "WhatsApp (+number)" Space —
     one Space per bridge/account.

  Note on FluffyChat behavior: enabling "hide rooms that are in a space"
  empties the flat Messages/Groups tabs, because ALL bridged rooms belong
  to the WhatsApp Space. That is by design — tap the Space first.

  Notifications will NOT work yet on a de-Googled phone (LineageOS,
  GrapheneOS, /e/OS, ...). Run the second script for that:
        ./02-setup-fluffychat-notifications.sh

=====================================================================
EOF
ok "Script finished."
