#!/bin/sh
# Tailscale Funnel setup for a self-hosted p2p-chat relay on a home box with
# no port forwarding (PLAN §7 exposure mode 2). See docs/self-host-guide.md,
# Option B.
#
# What this does: exposes the relay's HTTP port (default 8080) to the public
# internet as https://<node>.<tailnet>.ts.net, with a valid publicly-trusted
# TLS certificate provisioned automatically by Tailscale. WebSocket traffic
# (the relay's /ws endpoint) passes through Funnel fully.
#
# The script is idempotent: re-running it replaces the previous serve/funnel
# configuration for port 443 with the same values.
#
# Usage:  ./funnel-setup.sh [relay-port]
#         (default port 8080, matching RELAY_PORT in deploy/.env)

set -euo pipefail

RELAY_PORT="${1:-8080}"
RELAY_LOCAL_URL="http://127.0.0.1:${RELAY_PORT}"

note() { printf '%s\n' "$*"; }
fail() { printf 'funnel-setup: %s\n' "$*" >&2; exit 1; }

# 1. Tailscale must be installed.
if ! command -v tailscale >/dev/null 2>&1; then
    fail "tailscale CLI not found. Install it first: https://tailscale.com/download (then run 'tailscale up' to log in)."
fi

# 2. tailscaled must be running and logged in.
if ! tailscale status >/dev/null 2>&1; then
    fail "tailscaled is not running or not logged in. Run 'tailscale up' and try again."
fi

# 3. Sanity-check that the relay answers locally. Non-fatal: the stack may
#    still be starting (docker compose up -d --build), or you may run the
#    relay by hand. Funnel will happily serve a port that is not listening.
if command -v curl >/dev/null 2>&1; then
    if curl -fsS --max-time 5 "${RELAY_LOCAL_URL}/health" >/dev/null 2>&1; then
        note "OK: relay answers at ${RELAY_LOCAL_URL}/health"
    else
        note "WARNING: no response from ${RELAY_LOCAL_URL}/health (yet)."
        note "         Funnel will be configured anyway; re-run this script once the relay is up."
    fi
fi

# 4. Enable Serve + Funnel in one step. `tailscale funnel` is the same as
#    `tailscale serve` plus funnel-on for that port; the last command for a
#    port wins, so this is safe to re-run.
#    Funnel only accepts ports 443, 8443 and 10000 — we use 443, which maps
#    to the public HTTPS port; the --https target is the local relay port.
note "Enabling Tailscale Funnel: https (443) -> ${RELAY_LOCAL_URL}"
if ! tailscale funnel --https=443 --bg "${RELAY_LOCAL_URL}"; then
    note ""
    note "The funnel command failed. Common causes:"
    note "  - Funnel must be approved once in the Tailscale admin console"
    note "    (https://login.tailscale.com/admin/funnel) before first use."
    note "  - HTTPS certificates must be enabled for the tailnet:"
    note "    https://login.tailscale.com/admin/settings -> HTTPS -> Enable."
    exit 1
fi

# 5. Derive the public ts.net hostname of this node.
#    `tailscale status --json` reports Self.DNSName with a trailing dot,
#    e.g. "mybox-tail-chart.ts.net.". Prefer jq; fall back to a sed scan
#    (Self is the first entry in the JSON document).
NODE_JSON="$(tailscale status --json)"
if command -v jq >/dev/null 2>&1; then
    DNS_NAME="$(printf '%s' "${NODE_JSON}" | jq -r '.Self.DNSName // empty')"
else
    DNS_NAME="$(printf '%s' "${NODE_JSON}" | sed -n 's/.*"DNSName":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
fi
DNS_NAME="${DNS_NAME%.}"

note ""
note "Done. Your relay's public URL:"
note ""
if [ -n "${DNS_NAME}" ]; then
    note "    https://${DNS_NAME}"
    note ""
    note "Paste that URL (no trailing slash) into the app: Settings -> Relay."
    note "It also goes into your contact card as the relay URL."
else
    note "    (hostname not detected — run: tailscale status --json | grep DNSName)"
    note "    then use https://<DNSName-without-trailing-dot> as your relay URL."
fi
note ""
note "Notes:"
note "  - Funnel serves only ports 443, 8443 and 10000; 443 is used here."
note "  - Funnel traffic is proxied through Tailscale's relays and is intended"
note "    for personal-scale use. For a busy server, prefer a VPS + domain"
note "    (deploy/Caddyfile, docs/self-host-guide.md Option A)."
note "  - To disable: tailscale funnel --https=443 off"
note "  - To reconfigure the local port: ./funnel-setup.sh <port>"
