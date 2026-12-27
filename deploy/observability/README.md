# deploy/observability

Prometheus + Grafana assets for a meshage relay.

- `alerts.yml` — Prometheus alert rules (relay down, `/ready` probe failure,
  low free space, high inbox depth, p95 route latency, rejection rate, push
  hook failures).
- `grafana-dashboard.json` — Grafana dashboard (relay health, sessions, inbox
  depth, storage, traffic, latencies, queue age, rejections, eviction /
  quarantine, HTTP fallback API).

Scrape `/metrics` with the read-only admin token (or the full admin token):

```yaml
scrape_configs:
  - job_name: meshage-relay
    metrics_path: /metrics
    authorization:
      type: Bearer   # ignored by the relay; the header below carries the token
    static_configs:
      - targets: ["chat.example.com"]
    # Prometheus needs a custom header via relabeling or a small proxy;
    # alternatively set RELAY_METRICS_PUBLIC=true on a private network.
```

The relay expects `X-Admin-Token: $RELAY_ADMIN_READ_TOKEN` (or
`$RELAY_ADMIN_TOKEN`). If your Prometheus cannot set custom headers, scrape
through a local reverse proxy that adds the header, or set
`RELAY_METRICS_PUBLIC=true` only on a network you trust.

The alert rule for readiness uses `probe_success{job="meshage-relay-ready"}`
from a blackbox exporter hitting `/ready`; adjust the job name to match your
scrape config.
