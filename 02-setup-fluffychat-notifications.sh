#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# 02-setup-fluffychat-notifications.sh
#
# Run this AFTER 01-setup-matrix-whatsapp-stack.sh, once FluffyChat is
# logged in and the bridges work.
#
# Problem this solves: FluffyChat's default push transport is Google's
# Firebase Cloud Messaging (FCM). On de-Googled Android (LineageOS,
# GrapheneOS, /e/OS, plain AOSP — no Play Services / no microG-FCM),
# push registration fails silently and messages only appear when the
# app is opened.
#
# The fix built here — UnifiedPush via a self-hosted ntfy server:
#   [Synapse] --wakeup POST--> [ntfy server :2586] --persistent conn-->
#   [ntfy app on phone (UnifiedPush distributor)] --> [FluffyChat]
#
# Privacy property: with push.include_content: false, the push leaving
# Synapse is a bare wakeup. FluffyChat fetches the actual (encrypted)
# event from Synapse directly and builds the notification locally, so
# message content never transits the gateway — yet notifications still
# show full content on the phone.
#
set -euo pipefail

# ---------------------------------------------------------------- helpers ---
info() { printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

ask() {
  local prompt="$1" default="${2:-}" ans
  if [ -n "$default" ]; then
    read -rp "$prompt [$default]: " ans; echo "${ans:-$default}"
  else
    read -rp "$prompt: " ans; echo "$ans"
  fi
}

ask_req() { # required input, shows an example instead of a default
  local prompt="$1" example="$2" ans
  while :; do
    read -rp "$prompt (e.g. $example): " ans
    [ -n "$ans" ] && { echo "$ans"; return; }
    warn "This value is required — please enter one." >&2
  done
}

ask_yn() {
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

# --------------------------------------------------------- scenario check ---
cat <<'BANNER'
=====================================================================
  FluffyChat push notifications — self-hosted UnifiedPush via ntfy
=====================================================================
BANNER

if ask_yn "Is your Android phone de-Googled — an AOSP-based OS like LineageOS, GrapheneOS, /e/OS, CalyxOS (no Google Play Services)?" y; then
  info "Then FCM does not exist on your phone and this setup is REQUIRED for notifications."
else
  warn "With Google Play Services present, FluffyChat's default FCM push usually already works."
  if ask_yn "Set up self-hosted push anyway (keeps Google out of the notification path)?" n; then
    info "Proceeding — the setup is identical."
  else
    info "Nothing to do, then. Exiting."
    exit 0
  fi
fi

if ! ask_yn "Do you have Docker (with the compose plugin) and curl installed, and is the Matrix stack from script 01 running?"; then
  echo "Finish script 01 first, then re-run this."
  exit 1
fi
for bin in docker curl; do command -v "$bin" >/dev/null || die "'$bin' not found."; done
docker compose version >/dev/null 2>&1 || die "docker compose v2 plugin not available."
docker info >/dev/null 2>&1 || die "Cannot talk to the Docker daemon (is your user in the 'docker' group?)."

# --- ROOT-OWNED SYNAPSE FILES WITHOUT SUDO -----------------------------------
# WHY: homeserver.yaml lives in Synapse's data dir, writable only by root
# (files are 991:991). Anyone who can talk to the Docker daemon can already
# act as root through it, so instead of requiring sudo each file operation
# runs in a throwaway container (no network) that bind-mounts $SYN_PATH at
# the SAME path. Mounting exactly $SYN_PATH (not Docker's volume dir) also
# covers a Synapse data dir that is a host bind mount anywhere on disk.
# As real root, the commands run directly.
HELPER_IMG="debian:12-slim"
if [ "$(id -u)" -ne 0 ]; then
  docker image inspect "$HELPER_IMG" >/dev/null 2>&1 \
    || docker pull -q "$HELPER_IMG" >/dev/null \
    || die "Could not pull helper image '$HELPER_IMG'."
fi
asroot() {     # run a command as root on Synapse files; never reads our stdin
  if [ "$(id -u)" -eq 0 ]; then "$@" </dev/null
  else docker run --rm --network none -v "$SYN_PATH:$SYN_PATH" "$HELPER_IMG" "$@" </dev/null
  fi
}
asroot_in() {  # same, but feeds our stdin to the command (for tee)
  if [ "$(id -u)" -eq 0 ]; then "$@"
  else docker run --rm -i --network none -v "$SYN_PATH:$SYN_PATH" "$HELPER_IMG" "$@"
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
info "=== Deployment specifics ==="
echo

# WHY validate the IP: it goes into ntfy's base-url and its published port.
# A typo, or an address this server does not have, used to surface only as a
# compose bind error or as a phone app looping on 401/403. Same check as
# script 01: a well-formed IPv4 address assigned to an interface of THIS host.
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
  info "IPv4 addresses found on this server:"
  while read -r addr iface; do
    printf '      %-15s %s\n' "$addr" "${iface:+($iface)}"
  done <<<"$HOST_ADDRS"
  echo
fi

while :; do
  SERVER_IP=$(ask_req "VPN-side IP of this server — the SAME one used as Matrix server_name in script 01" "WireGuard: 10.8.0.1 · Tailscale: 100.101.102.5 · LAN reached through the VPN: 192.168.0.10")
  if ! valid_ipv4 "$SERVER_IP"; then
    warn "'$SERVER_IP' is not an IPv4 address (four numbers from 0 to 255 separated by dots, e.g. 10.8.0.1)."
    continue
  fi
  case "$SERVER_IP" in
    127.*|0.*) warn "'$SERVER_IP' is a loopback/unspecified address — your phone could never reach it."; continue ;;
  esac
  if [ -z "$HOST_ADDRS" ]; then
    warn "Could not list this server's addresses (neither 'ip' nor 'hostname -I' worked), so $SERVER_IP cannot be verified."
    ask_yn "Use $SERVER_IP anyway?" n && break
    continue
  fi
  if awk -v ip="$SERVER_IP" '$1 == ip { found = 1 } END { exit !found }' <<<"$HOST_ADDRS"; then
    ok "$SERVER_IP is assigned to this server."
    break
  fi
  warn "$SERVER_IP is not assigned to any interface of this server (see the list above). Is the WireGuard/Tailscale interface up?"
done

NTFY_PORT=$(ask "Port for the ntfy server on the host" "2586")
NTFY_DIR=$(ask "Directory for the ntfy config + compose file" "$HOME/ntfy")
TZ_VAL=$(ask "Timezone for the container (Area/City format, e.g. America/New_York, Europe/Berlin, Asia/Tokyo)" "$(detect_tz)")
PHONE_USER=$(ask "ntfy username for your phone's subscription (lowercase, no spaces)" "phone")

SYNAPSE_CONTAINER=$(ask "Name of your running Synapse container" "synapse")
docker inspect "$SYNAPSE_CONTAINER" >/dev/null 2>&1 || die "Container '$SYNAPSE_CONTAINER' not found."

# Auto-detect where Synapse's /data volume lives on the host, so we can edit
# homeserver.yaml (and re-apply the 991:991 ownership rule afterwards).
SYN_PATH=$(docker inspect "$SYNAPSE_CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}')
if [ -z "$SYN_PATH" ] || ! asroot test -f "$SYN_PATH/homeserver.yaml"; then
  warn "Could not auto-detect the Synapse data path."
  SYN_PATH=$(ask "Host path of the Synapse data volume (contains homeserver.yaml)" "")
  asroot test -f "$SYN_PATH/homeserver.yaml" || die "homeserver.yaml not found there."
fi
ok "Synapse data volume: $SYN_PATH"

# WHY compare with server_name: a server often has several valid addresses
# (LAN, WireGuard, Tailscale). Registering the pusher on one while the phone
# used another was a real failure: two addresses for one service, and the ntfy
# app looping on 401/403. A different IP can still be intentional, so this
# asks instead of refusing.
SYN_SERVER_NAME=$(asroot sed -n 's/^server_name:[[:space:]]*//p' "$SYN_PATH/homeserver.yaml" | tr -d "\"'[:space:]" || true)
if [ -n "$SYN_SERVER_NAME" ] && [ "$SYN_SERVER_NAME" != "$SERVER_IP" ]; then
  warn "Synapse's server_name is '$SYN_SERVER_NAME', but you entered $SERVER_IP for ntfy."
  ask_yn "Use $SERVER_IP for ntfy anyway? (Your phone must use exactly this address for ntfy)" n \
    || die "Aborted — re-run and enter $SYN_SERVER_NAME."
elif [ -n "$SYN_SERVER_NAME" ]; then
  ok "$SERVER_IP matches Synapse's server_name."
fi

echo
info "Summary:"
echo "  ntfy gateway   : http://$SERVER_IP:$NTFY_PORT"
echo "  ntfy directory : $NTFY_DIR"
echo "  phone user     : $PHONE_USER"
echo "  synapse        : container '$SYNAPSE_CONTAINER', data at $SYN_PATH"
ask_yn "Proceed?" y || die "Aborted."

# ----------------------------------------------------------- ntfy config ----
mkdir -p "$NTFY_DIR"
cd "$NTFY_DIR"

info "Writing $NTFY_DIR/server.yml (locked down from FIRST boot)..."
# WHY deny-all from the start: ntfy is an open pub/sub relay by default —
# anyone reachable can publish/subscribe to ANY topic. deny-all inverts it:
# nothing works unless explicitly granted, and we poke exactly two holes
# below. WireGuard/Tailscale-only reachability makes this defense-in-depth,
# not the only wall — but "open to everyone on the tunnel" is still looser
# than necessary.
# WHY base-url must be EXACTLY the reachable URL: the ntfy Android app binds
# stored credentials to a server-URL string; any mismatch produces 401/403
# loops even with a correct password (real bug hit during the original build).
cat > server.yml <<EOF
# ~/ntfy/server.yml — generated $(date -Iseconds)
base-url: "http://$SERVER_IP:$NTFY_PORT"
cache-file: "/var/cache/ntfy/cache.db"
cache-duration: "12h"
auth-file: "/var/lib/ntfy/user.db"
auth-default-access: "deny-all"
EOF

info "Writing $NTFY_DIR/compose-ntfy.yml..."
cat > compose-ntfy.yml <<EOF
# Generated $(date -Iseconds)
services:
  ntfy:
    image: binwiederhier/ntfy:latest
    container_name: ntfy
    command: serve
    restart: unless-stopped
    environment:
      TZ: '$TZ_VAL'
    volumes:
      - ./server.yml:/etc/ntfy/server.yml:ro
      - ntfy-cache:/var/cache/ntfy
      # Named volume so the user DB (and your grants) survive recreates.
      - ntfy-auth:/var/lib/ntfy
    ports:
      # Bound to the VPN IP only.
      - "$SERVER_IP:$NTFY_PORT:80"
    healthcheck:
      test: ["CMD-SHELL", "wget -q --spider http://localhost:80/v1/health || exit 1"]
      interval: 60s
      timeout: 10s
      retries: 3

volumes:
  ntfy-cache:
  ntfy-auth:
EOF

info "Starting ntfy..."
docker compose -f compose-ntfy.yml up -d
for _ in $(seq 1 20); do
  curl -fs "http://$SERVER_IP:$NTFY_PORT/v1/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fs "http://$SERVER_IP:$NTFY_PORT/v1/health" >/dev/null 2>&1 \
  || die "ntfy health endpoint never answered. Check: docker compose -f $NTFY_DIR/compose-ntfy.yml logs"
# On a re-run the auth DB (named volume) already holds the grants, so "fully
# locked" would be false; say which case we are in.
NTFY_ACL=$(docker exec ntfy ntfy access 2>&1 || true)
if grep -q "access to topic up\*" <<<"$NTFY_ACL"; then
  ok "ntfy is up — existing grants found (re-run); they are re-applied below."
else
  ok "ntfy is up (and fully locked — that's expected at this point)."
fi

# --------------------------------------------------------------- ACL holes ---
# The two actors have OPPOSITE needs and only one can authenticate:
#
#  - Synapse PUBLISHES ANONYMOUSLY. The Matrix pusher registration has no
#    field for ntfy credentials, so its POST to /_matrix/push/v1/notify
#    arrives credential-less -> anonymous WRITE, but only on 'up*':
#    UnifiedPush topics are auto-generated random secrets prefixed 'up'.
#    You can't grant a specific topic in advance (you don't know its name);
#    the randomness itself is the guessing barrier.
#
#  - The PHONE SUBSCRIBES WITH CREDENTIALS. The '$PHONE_USER' user gets
#    read-write on 'up*' so the app can create its topic and hold the
#    read subscription.
#
# Net effect, three independent layers: publishing needs a random secret
# topic name, subscribing needs a login, and it's all VPN-only anyway.
info "Granting anonymous WRITE-ONLY on 'up*' topics (for Synapse)..."
docker exec ntfy ntfy access everyone "up*" write-only

# WHY capture first instead of '| grep -q': under 'set -o pipefail', grep -q
# exits at the first match, 'docker exec' can die of SIGPIPE (141) and the test
# turns false at random — the script then re-adds an existing user and aborts
# (real bug hit on re-run, ~2 in 5). No -t: listing needs no TTY (and a TTY
# would add \r to every line).
NTFY_USERS=$(docker exec ntfy ntfy user list 2>&1 || true)
if grep -q "^user $PHONE_USER " <<<"$NTFY_USERS"; then
  ok "User '$PHONE_USER' already exists — kept as is (password NOT changed)."
else
  info "Creating the '$PHONE_USER' user — you will be prompted for a password."
  info "REMEMBER THIS PASSWORD: you will type it into the ntfy app on the phone."
  docker exec -it ntfy ntfy user add "$PHONE_USER"
fi
docker exec ntfy ntfy access "$PHONE_USER" "up*" read-write

echo
info "Final ACL state (verify: everyone=write-only on up*, $PHONE_USER=read-write on up*, nothing else):"
docker exec ntfy ntfy access
pause "Confirm the ACLs above look right"

# ------------------------------------------------------- synapse settings ---
HS="$SYN_PATH/homeserver.yaml"
CHANGED=false

# (1) include_content: false — see the privacy property in the header.
if asroot grep -qE '^\s*push:' "$HS"; then
  if asroot grep -qE 'include_content:\s*false' "$HS"; then
    ok "push.include_content: false already present."
  else
    warn "A 'push:' block already exists in homeserver.yaml but without"
    warn "'include_content: false'. Add it inside that block manually."
    pause "Press ENTER to open the editor"
    edit_as_root "$HS"
    CHANGED=true
  fi
else
  printf '\npush:\n  include_content: false\n' | asroot_in tee -a "$HS" >/dev/null
  ok "Appended push.include_content: false."
  CHANGED=true
fi

# (2) ip_range_whitelist — THE decisive blocker in the original build.
# WHY: Synapse ships an SSRF guard that silently blocks ALL outbound HTTP to
# private IP ranges. Your ntfy gateway lives on a private IP, so every push
# is rejected before it ever leaves Synapse — no error surfaces anywhere
# except Synapse's own logs. The /32 whitelists exactly this one host,
# keeping the guard intact for everything else.
if asroot grep -qE '^\s*ip_range_whitelist:' "$HS"; then
  if asroot grep -q "$SERVER_IP" "$HS"; then
    ok "ip_range_whitelist already covers $SERVER_IP."
  else
    warn "An ip_range_whitelist already exists but does not include $SERVER_IP."
    warn "Add \"- '$SERVER_IP/32'\" to that list manually."
    pause "Press ENTER to open the editor"
    edit_as_root "$HS"
    CHANGED=true
  fi
else
  printf "\nip_range_whitelist:\n  - '%s/32'\n" "$SERVER_IP" | asroot_in tee -a "$HS" >/dev/null
  ok "Appended ip_range_whitelist for $SERVER_IP/32."
  CHANGED=true
fi

if [ "$CHANGED" = true ]; then
  # The 991:991 rule: host-side edit -> chown -> restart. No exceptions.
  asroot chown -R 991:991 "$SYN_PATH"
  info "Restarting Synapse to load the new settings..."
  docker restart "$SYNAPSE_CONTAINER"
  sleep 5
fi

# ------------------------------------------------------------ verification ---
info "Verifying the gateway from the HOST..."
curl -fs "http://$SERVER_IP:$NTFY_PORT/v1/health" >/dev/null && ok "Host -> ntfy: OK"

# The hairpin test: Synapse (inside Docker) must reach the host-published
# port. nftables/firewall rules can block docker-subnet -> host traffic even
# when the host itself connects fine — this catches that early.
info "Verifying the gateway from INSIDE the Synapse container (hairpin path)..."
if docker exec "$SYNAPSE_CONTAINER" python -c \
  "import urllib.request;urllib.request.urlopen('http://$SERVER_IP:$NTFY_PORT/v1/health',timeout=5)" 2>/dev/null; then
  ok "Synapse container -> ntfy: OK — the server-side chain is complete."
else
  warn "Synapse cannot reach http://$SERVER_IP:$NTFY_PORT from inside Docker."
  warn "Your firewall (nftables/iptables) is likely blocking the Docker"
  warn "subnet from reaching the host's VPN IP. Allow docker-subnet ->"
  warn "$SERVER_IP:$NTFY_PORT and re-run this check:"
  echo "    docker exec $SYNAPSE_CONTAINER python -c \"import urllib.request;urllib.request.urlopen('http://$SERVER_IP:$NTFY_PORT/v1/health',timeout=5)\""
fi

# ------------------------------------------------------------ phone steps ---
cat <<EOF

=====================================================================
  SERVER SIDE: DONE.  NOW ON THE PHONE (cannot be automated):
=====================================================================

  1. Connect the WireGuard/Tailscale tunnel that reaches $SERVER_IP.

  2. Install the ntfy app:
        F-Droid  ->  search "ntfy"  ->  install  ->  open it once.

  3. Point it at YOUR server:
        ntfy -> Settings -> General -> Default server
        set:  http://$SERVER_IP:$NTFY_PORT

  4. Add your login — FOR THAT EXACT URL:
        ntfy -> Settings -> Manage users -> add
          Server URL: http://$SERVER_IP:$NTFY_PORT   (must match EXACTLY)
          Username:   $PHONE_USER
          Password:   (the one you just set)
     WHY exact: the app binds credentials to the URL string; any mismatch
     (different IP, port, trailing slash) = endless 401/403 "Not authorized"
     even though the password is correct.

  5. THE MAKE-OR-BREAK STEP on de-Googled Android — battery exemptions:
        Settings -> Apps -> ntfy      -> Battery -> Unrestricted
        Settings -> Apps -> WireGuard (or Tailscale) -> Battery -> Unrestricted
     WHY: nothing on a de-Googled phone exempts these from being killed;
     if the system reaps the persistent connection or the tunnel, pushes
     stop landing with no error shown anywhere.

  6. Android allows ONE active system VPN at a time — make sure it's the
     tunnel that reaches $SERVER_IP.

  7. Fully swipe-close FluffyChat, then reopen it. It auto-detects the
     UnifiedPush distributor and registers a pusher.
     Verify: FluffyChat -> Settings -> Notifications -> an "ntfy" Pusher
     entry appears at the bottom of the list.

  8. Live test: have someone message one of your bridged WhatsApp
     accounts. The notification banner should arrive.

  TROUBLESHOOTING LADDER (each rung isolates one layer):
    a) 401/403 in the ntfy app  -> test credentials server-side:
         curl -u $PHONE_USER:PASSWORD "http://$SERVER_IP:$NTFY_PORT/uptest/json?poll=1"
       200 = server fine, fix the app's URL/credential binding (step 4).
       401 = password mismatch:
         docker exec -it ntfy ntfy user change-pass $PHONE_USER
    b) Pusher exists, nothing arrives -> read Synapse's logs; look for
       push errors (this is where the SSRF block would have appeared):
         docker logs $SYNAPSE_CONTAINER 2>&1 | grep -i push | tail
    c) Everything 200 server-side, still no banner -> Android notification
       permission for FluffyChat, or re-register the distributor from
       FluffyChat -> Settings -> Notifications.

=====================================================================
EOF
ok "Script finished."
