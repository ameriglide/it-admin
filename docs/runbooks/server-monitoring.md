# Runbook: onboard an always-on server to monitoring

How to put a sage-* (always-on Windows) server under the tailnet reliability +
host-metrics stack. Everything is driven from `bin/copy` so you don't have to
remember the API calls. Part of the AG-24 epic (tailnet self-healing watchdog +
zombie detector).

## What a monitored server gets

1. **Tailscale watchdog** — self-heals a wedged Tailscale tunnel (restart,
   debounced 2x, backoff). `scripts/tailscale-watchdog.ps1`, run by a SYSTEM
   scheduled task every 5 min.
2. **Better Stack heartbeat** (`tailnet-<server>`) — alerts if the box stops
   beating (i.e. is actually down), routed through escalation policy **114897**.
3. **Memory heartbeat** (`memory-<server>`) — a second SYSTEM scheduled task
   (`AG Memory Heartbeat`, every 5 min) running `scripts/memory-watchdog.ps1`.
   It beats a Better Stack heartbeat **only while commit/memory is healthy**
   (`% Committed Bytes In Use` < 90 **and** available > 512 MB) and withholds
   the beat when commit is exhausted, so an incident fires (same policy
   **114897**). This catches what the liveness heartbeat cannot: a box still
   "up" and answering pings while its commit charge is exhausted — allocations
   fail, DWM crashes, RDP sessions get logged off (the AmeriGlide/IAI sage-iai
   outage, 2026-07-02). Thresholds live in `memory-watchdog.config.json`.
4. **Vector host_metrics** — ships CPU / RAM / disk to a per-host Better Stack
   telemetry source. Each host has a `<server> host metrics` dashboard.
5. **Telemetry chart alerts** — on each host's dashboard, threshold alerts on
   the Vector metrics, routed to policy **114897**: **disk** (`C: free % < 10`)
   and **memory** (`memory used % > 90`), both 5-min sustained. These are the
   *graded early-warning* layer (trend-based); they complement the memory
   heartbeat, which is the *floor* (fires even if a starved box stops shipping
   telemetry). CPU is intentionally not alerted (RDP hosts spike constantly).
   Unlike items 1-4 these are **not** installed by the onboarding one-liner —
   they are created through the Better Stack MCP (or UI) against the host's
   dashboard. To add for a new server: clone an existing `<server> host metrics`
   dashboard (retarget its `source` preset), then add the two chart alerts.

The Headscale **zombie detector** (AG-25) is a separate, fleet-wide backstop
that runs on the headscale host, not per-server — see `ops/headscale/README.md`.

## Tokens (the easy thing to forget)

Better Stack has **two separate APIs with two separate token types.** Both live
in `.env` (gitignored) as **team-scoped** tokens (the old global token was
retired):

| `.env` var                   | API                         | Used for |
|------------------------------|-----------------------------|----------|
| `BETTERSTACK_UPTIME_TOKEN`   | `uptime.betterstack.com`    | heartbeats, incidents, escalation policies |
| `BETTERSTACK_TELEMETRY_TOKEN`| `telemetry.betterstack.com` | telemetry **sources** (Vector host_metrics) |

A uptime token **cannot** create telemetry sources and vice-versa — that is why
source provisioning is its own step.

Per-host source tokens and ingest hosts are stored in the 1Password runtime
item `ag-admin-runtime` (in the vault of the same name) as
`VECTOR_SOURCE_TOKEN_<HOST>` / `VECTOR_SOURCE_INGEST_<HOST>` (e.g.
`VECTOR_SOURCE_TOKEN_SAGE_HOST`), written automatically by the provisioning step
below. They are machine-written, so they do not live in `.env`; `bin/copy`
ignores any stale copy still sitting there (it scrubs `VECTOR_SOURCE_*` before
reading the runtime item).

## Onboarding steps

Run `./bin/copy` and pick, in order:

1. **"Server monitoring — provision Better Stack Vector source (saves token to
   1Password)..."**
   - Choose the server. Creates (or reuses) the `<server> (Vector)` telemetry
     source via the telemetry API (vector platform, `us_east`, 90-day logs +
     metrics), and saves its token and ingest host to `ag-admin-runtime`.
   - Idempotent: re-running reuses the existing source.
   - Skip this for a server that already has both `VECTOR_SOURCE_TOKEN_<HOST>`
     and `VECTOR_SOURCE_INGEST_<HOST>` in `ag-admin-runtime`; re-running is
     harmless if unsure.

2. **"Server monitoring — install watchdog + heartbeat (+ Vector) on a sage-*
   server..."**
   - Choose the server. Copies a PowerShell one-liner to your clipboard.
   - On the server, open an **admin PowerShell** and paste it. It downloads
     `install-tailscale-watchdog.ps1` from the public repo and runs it with the
     uptime token (and the Vector source token + ingest host when both are
     present).
   - If either `VECTOR_SOURCE_TOKEN_<HOST>` or `VECTOR_SOURCE_INGEST_<HOST>` is
     missing from `ag-admin-runtime` (or 1Password is locked), the command uses
     `-SkipVector` (watchdog + heartbeat only) and warns you. Unlock 1Password,
     or provision the source first, to include metrics.

Do the **first server as a live drill** and watch one watchdog
cycle before doing the others (see AG-27).

## Verify

- **Heartbeat:** in Better Stack, `tailnet-<server>` exists and shows escalation
  policy **114897** (set by `install-tailscale-watchdog.ps1`).
- **Memory heartbeat:** `memory-<server>` exists (policy **114897**, period 300s
  / grace 600s) and is `up`; on the server, `Get-ScheduledTask "AG Memory
  Heartbeat"` is `Ready` and `C:\ProgramData\ag-admin\memory-watchdog.log` shows
  `healthy=True` cycles.
- **Scheduled task:** on the server, `Get-ScheduledTask "AG Tailscale Watchdog"`
  is `Ready`; `C:\ProgramData\ag-admin\tailscale-watchdog.log` shows cycles.
- **Metrics:** the `<server> (Vector)` source in Better Stack shows incoming
  data; the Hosts dashboard renders CPU/RAM/disk.

## Linux droplets (native Vector, not the collector)

Linux hosts (e.g. `amg-bjx`, `iai-bjx`) get **host metrics only**, shipped by a
**native Vector systemd service** — the same `host_metrics -> metric_to_log ->
remap -> http "/metrics"` pipeline as the sage-* boxes, just on Linux. They do
**not** get the Tailscale watchdog/heartbeat (that stack is Windows-specific).

We deliberately do **not** use the Better Stack **collector** on these hosts. The
collector only ships as a Docker container, and installing the Docker engine
rewrites iptables in ways that collide with Tailscale's chains (`ts-forward`
etc.) and can knock the host off the tailnet. Native Vector is a single static
binary + systemd unit: no Docker, no eBPF, no iptables changes — just one
outbound HTTPS connection. (Reserve the collector for hosts that already run
containers — DOKS/k8s, or beejax once it's containerized.)

**All Linux hosts ship to ONE shared `Host metrics (Vector)` source** and are told
apart by a `host=` tag (set by the installer's `--host-name`). This is the
standard fleet pattern: a single `Host metrics — fleet` dashboard groups/rolls up
by host, and a single threshold alert (e.g. disk free % < 10) covers every host.
New Linux hosts auto-appear once the installer runs — no new source/dashboard per
host. (This is also the data shape the Better Stack collector produces, so a
future collector swap is seamless.)

Driven by `LINUX_SERVERS_MONITORED` in `.env`. Run `./bin/copy` and pick:

1. **"Server monitoring — provision shared Vector source for Linux hosts (saves
   token + ingest to 1Password)..."**
   - Creates (or reuses) the single `Host metrics (Vector)` source and saves
     `VECTOR_SHARED_SOURCE_TOKEN` + `VECTOR_SHARED_SOURCE_INGEST` to
     `ag-admin-runtime`.
     Run once for the whole fleet, not per host.
2. **"Server monitoring — install Vector host metrics on a Linux host..."**
   - Pick the host. Copies a bash one-liner to your clipboard (shared token +
     ingest + `--host-name <server>`). On the host, run it as root; it fetches
     `install-vector-host-metrics.sh` from the public repo and installs Vector as
     a `systemd` service (`/etc/vector/vector.yaml`, `vector.service`).

**Verify:** `systemctl status vector` is `active (running)`; in the `Host metrics
(Vector)` source, `SELECT tags['host'], count() ... GROUP BY 1` shows the new host
alongside the others; the `Host metrics — fleet` dashboard renders it.

**Alerts:** threshold chart alerts on the fleet dashboard's by-host line charts
(disk free % < 10, memory used % > 90) fire per host and route to escalation
policy **114897** (same as the heartbeats).

## Adding a new always-on server

1. Add its `given_name` to the detector allowlist if it should also be covered
   by the zombie detector: `MONITORED_NODES` in
   `/etc/headscale-zombie-detector.env` on the headscale host (see
   `ops/headscale/README.md`).
2. Run the two `bin/copy` steps above.
