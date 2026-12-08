# Self-hosted Matrix + WhatsApp stack (VPN-only)

This project lets you read and send your WhatsApp messages from an open-source [Matrix](https://matrix.org) client instead of the official app, with all your chat data stored on a server you own.

It is two guided bash scripts. The first deploys a Synapse homeserver, a Postgres database and one mautrix-whatsapp bridge per WhatsApp account. The second adds push notifications through a self-hosted [ntfy](https://github.com/binwiederhier/ntfy) gateway, for Android phones without Google services.

It is designed for one specific, private setup: a server in a place you control, such as your home, that is reachable **only** through WireGuard or Tailscale. Matrix itself is never exposed to the internet, so there is no domain to buy and no certificates to manage; the only thing reachable from outside is the VPN. Optionally, the bridges' traffic to WhatsApp leaves through a commercial VPN using [gluetun](https://github.com/qdm12/gluetun).

The scripts ask for every value on the terminal with an example, explain why each step is needed, check that the bridges really started, and are safe to run again over an existing deployment.

- Everything is plain HTTP inside the tunnel.
- No federation: the homeserver is for you and your own devices.
- Each bridge gets its own bot, port and database.

```
phone ──VPN──▶ Synapse :8008 ──▶ Postgres
          └──▶ ntfy    :2586      │
                                  ▼
               mautrix-whatsapp bridges ──(optional gluetun)──▶ WhatsApp
```

> **WhatsApp terms.** Third-party clients and bridges are against WhatsApp's terms of service. Accounts can be restricted or banned. Use this at your own risk.

## Intended network setup

The scripts do not set up the VPN. They expect this to be working first:

```
phone / laptop                      your network
(WireGuard or Tailscale app) ──internet──▶ router ──▶ server (WireGuard or Tailscale)
        VPN client                                      └─ Synapse, ntfy: VPN only
```

1. **A VPN on the server**, so you can reach it from outside. Either a WireGuard server, or Tailscale installed on the machine.
2. **The VPN app on every device you will chat from** (phone, laptop), set up as a client of that WireGuard server or signed in to the same Tailscale network.
3. **WireGuard only: a port forward on your router.** Forward the WireGuard UDP port (51820 by default) to the server. This is the only port opened to the internet.
4. **WireGuard only: an address the clients can find.** In each client's configuration, `Endpoint` must point to your home connection:
   - If your public IP never changes, use it directly: `Endpoint = 203.0.113.10:51820`.
   - If your provider rotates it, set up a dynamic DNS (DDNS) name that follows the IP, and use the name: `Endpoint = myhome.example.org:51820`.

Tailscale needs neither step 3 nor step 4: it connects the devices without a port forward or a public address. It is also the option to choose if your provider does not give you a public IP of your own (CGNAT), because a port forward cannot work there.

Once a device connects through the VPN and can ping the server's VPN-side IP, you are ready. That IP is the one both scripts ask for.

## Requirements

- A Linux server with Docker and the Compose v2 plugin (`docker compose version` works).
- Your user in the `docker` group. The scripts never call `sudo`.
- `curl` and `sed`.
- A WireGuard or Tailscale interface that is already up, so the server has a stable VPN-side IPv4 address.
- Optional: a running gluetun container, if the bridges should exit through a VPN provider.

Tested on Debian and Arch Linux.

## Quick start

```bash
git clone <URL-of-this-repository>
cd <repository>
bash 01-setup-matrix-whatsapp-stack.sh        # Synapse, Postgres, bridges
bash 02-setup-fluffychat-notifications.sh     # optional: ntfy push gateway
```

Both scripts ask for every value on the terminal, show an example or a default for each one, and print the remaining manual steps (install the app, scan the WhatsApp QR code) at the end. Both are safe to run again over an existing deployment: they keep users, passwords and data, and say what they found.

### Answers to have ready

| Script | Question | Example |
| --- | --- | --- |
| 01, 02 | VPN-side IP of the server | `10.8.0.1` (WireGuard), `100.101.102.5` (Tailscale), `192.168.0.10` (LAN reached through the VPN) |
| 01 | Working directory | `~/matrix` |
| 01 | Timezone | `Europe/Berlin` |
| 01 | Number of WhatsApp accounts | `2` |
| 01 | Use an existing gluetun container | `n`, or `y` and its name (`gluetun`) |
| 01 | Matrix username and password | `alice` |
| 01 | Postgres password | letters, digits and symbols like `. _ - + = !`; not `@ : / ? # % ' " \ \| & $` or spaces |
| 02 | ntfy port and phone username | `2586`, `phone` |

**The IP is permanent.** It becomes the Matrix `server_name` and is part of every user and room ID (`@alice:10.8.0.1`). Script 01 lists the server's addresses and only accepts one that is assigned to the server. Changing it later means starting over.

## What each script does

**`01-setup-matrix-whatsapp-stack.sh`**

1. Creates the shared Docker network and writes `compose.yml` and a `.env` with the Postgres password (both mode 600) in the working directory.
2. Starts Postgres and creates one database for Synapse and one per bridge.
3. Generates the Synapse configuration, switches it to Postgres and creates your Matrix user.
4. For each bridge: generates and edits `config.yaml`, pauses so you can review it in your editor, and registers the bridge with Synapse.
5. Starts everything and checks that every bridge really started. It exits with an error if one did not.

**`02-setup-fluffychat-notifications.sh`**

1. Starts an ntfy server that denies everything by default, with a write-only rule for Synapse and a user for your phone.
2. Allows Synapse to reach it and removes message content from the push payload.
3. Tests the path and prints the steps for the phone.

## Optional: gluetun

Script 01 does not create gluetun; it attaches to a container that is already running. `docker-compose-gluetun.yml` is a working example for Mullvad over WireGuard:

```bash
cp .env.example .env && chmod 600 .env        # then fill in your own values
docker network create matrix_net
docker network create --subnet 172.30.0.0/24 gluetun
docker compose -f docker-compose-gluetun.yml up -d
```

The file publishes no ports on purpose. The bridges live inside gluetun's network namespace and Synapse reaches them over the Docker network.

After gluetun **restarts**, restart the bridges. After gluetun is **recreated**, recreate them:

```bash
docker compose up -d --force-recreate mautrix-whatsapp mautrix-whatsapp-2
```

## Software used

The scripts contain no third-party code. They download and configure these container images:

| Component | Image | Source repository | Licence |
| --- | --- | --- | --- |
| Matrix homeserver | `matrixdotorg/synapse` | [element-hq/synapse](https://github.com/element-hq/synapse) | AGPL-3.0 |
| WhatsApp bridge | `dock.mau.dev/mautrix/whatsapp` | [mautrix/whatsapp](https://github.com/mautrix/whatsapp) | AGPL-3.0 |
| Database | `postgres:16-alpine` | [docker-library/postgres](https://github.com/docker-library/postgres) (image), [postgres/postgres](https://github.com/postgres/postgres) | PostgreSQL Licence |
| Push gateway (script 02) | `binwiederhier/ntfy` | [binwiederhier/ntfy](https://github.com/binwiederhier/ntfy) | Apache-2.0 / GPL-2.0 |
| VPN client (optional) | `qmcgaw/gluetun` | [qdm12/gluetun](https://github.com/qdm12/gluetun) | MIT |
| Helper for root-owned files | `debian:12-slim` | [debuerreotype/docker-debian-artifacts](https://github.com/debuerreotype/docker-debian-artifacts) | various (Debian) |

Apps for the phone, installed by hand:

| App | Source repository |
| --- | --- |
| FluffyChat (Matrix client) | [krille-chan/fluffychat](https://github.com/krille-chan/fluffychat) |
| ntfy for Android (UnifiedPush distributor) | [binwiederhier/ntfy-android](https://github.com/binwiederhier/ntfy-android) |

Bridge documentation: <https://docs.mau.fi/bridges/go/whatsapp/>.

## Uninstall

Run these in the working directory of script 01 (`~/matrix` by default).

Stop and remove the containers but **keep all data** (chats, media, linked WhatsApp sessions). Running script 01 again brings everything back:

```bash
docker compose down
```

Remove the containers **and delete all data**. This cannot be undone:

```bash
docker compose down -v
```

If you used script 02, do the same for ntfy in its directory (`~/ntfy` by default), with or without `-v`:

```bash
docker compose -f compose-ntfy.yml down
```

To remove the last traces, delete the two directories and the shared network (`docker network rm matrix_net`; disconnect gluetun from it first if you use it). On your phone, remove the bridges under WhatsApp > Linked devices.

## Security model and limits

- **Keep the server somewhere only you can reach.** Nothing is encrypted at rest: the database, the media files and the linked WhatsApp sessions sit unencrypted on the server's disk, and bridged WhatsApp messages are stored there in readable form. Anyone with physical or root access to the machine can read them. Use full-disk encryption (for example LUKS) if the machine could be stolen or accessed by others.
- **The only protection in transit is the VPN tunnel.** Inside it everything is plain HTTP. Do not publish these ports to the internet.
- Synapse and ntfy listen only on the IP you enter.
- The Postgres password is kept out of `compose.yml`: it is stored in `.env` (mode 600) in the working directory. It is also written, in plain text, to Synapse's `homeserver.yaml` and each bridge's `config.yaml` inside the Docker volumes, which only root can read.
- All images use the `latest` tag, so an update can change behaviour. The review pause in script 01 exists for that reason.
- Interactive only: there is no unattended mode.

## Licence

Copyright (C) 2026 the authors of this project.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU Affero General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY. See [LICENSE](LICENSE) for the full text.
