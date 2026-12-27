# Always-on node (headless)

An always-on node is a personal Meshage relay that stays reachable when your
phone is offline or switched off. It is the same `meshage-relay` binary in a
friendly `--node` mode:

- keeps an encrypted inbox (store-and-forward) for you and your household,
- stores encrypted attachments and hosts your signed contact card,
- prints the relay URL, LAN address, identity fingerprint and a scannable
  relay-invite payload on startup,
- runs with zero configuration: data goes to `~/.meshage-node/data` and the
  advertised URL defaults to the machine's LAN address.

It still sees only ciphertext and routing metadata — never message content.

## Docker (recommended)

```sh
docker compose -f deploy/always-on-node.compose.yml up -d --build
docker compose -f deploy/always-on-node.compose.yml logs -f node
```

The log banner shows the relay URL and invite. Set `RELAY_PUBLIC_URL` in
`deploy/always-on-node.compose.yml` (or the environment) to the address your
phones will dial:

- **Same Wi-Fi only:** `http://<lan-ip>:8080` (the default).
- **Home box without port forwarding:** put Caddy or Tailscale Funnel in front
  (see [self-host-guide.md](self-host-guide.md)) and set the public HTTPS URL.
- **VPS:** set the domain URL behind Caddy.

The compose file uses `restart: unless-stopped`, so the node comes back after
reboots or crashes.

## Running the binary directly

```sh
cd relay
swift run Relay --node
# or with an explicit public URL / port / data dir:
RELAY_PUBLIC_URL=https://node.example.com RELAY_PORT=8080 RELAY_DATA_DIR=/var/lib/meshage-node swift run Relay --node
```

`MESHAGE_NODE=1` enables the same mode without the flag. `--healthcheck`
works as before (`relay --healthcheck`), so systemd/launchd/Docker health
checks keep working.

Example systemd unit (Linux home server):

```ini
[Unit]
Description=Meshage always-on node
After=network-online.target

[Service]
ExecStart=/usr/local/bin/relay --node
Environment=RELAY_PUBLIC_URL=https://node.example.com
Environment=RELAY_DATA_DIR=/var/lib/meshage-node
Restart=always

[Install]
WantedBy=multi-user.target
```

## Connecting your phone

1. On the node, read the `Relay invite` line from the banner (or show a QR
   from any device already on that relay: **Settings → Relay → Share this
   relay**).
2. On the phone: **Chats → + → Add contact → Scan their card / paste** the
   `meshage://relay?url=…` invite. The app switches its relay and reconnects.
3. Repeat for each phone; add contacts by scanning their cards as usual.

## Backups

The node's data directory holds `relay.db`, `blobs/` and `relay-identity.json`.
Use the built-in online backup while it is running:

```sh
relay --backup /backups/meshage-node-$(date +%F)
relay --verify /backups/meshage-node-$(date +%F)
relay --restore /backups/meshage-node-$(date +%F)
```

## Adding a backup relay

A node is a single point of failure. For failover, run a second node (or point
at the default relay) and add its URL under **Settings → Relay → Backup
relays** on each phone. Contact cards then advertise the primary + backups;
senders try them in order, and every phone pulls from all of them. See
[protocol-spec.md §12](protocol-spec.md#12-contact-card-v2-and-qr-format).
