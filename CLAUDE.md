# it-admin

IT administration scripts and ops tooling for AmeriGlide. `AGENTS.md` is a
symlink to this file — edit this file, never the symlink.

The repo is `ameriglide/it-admin`, commonly checked out at `~/Projects/ag-admin`;
memories and tooling for it are filed under `it-admin`. Operational detail
(credential locations, monitoring IDs, per-host specifics, API quirks) lives in
mem0 under `app_id=it-admin` and `team-shared`, not here.

## This repo is PUBLIC

Workstation/server setup one-liners `irm` raw files from this repo without auth.

- **Never commit internal network topology**: tailnet/CGNAT IPs (`100.64.0.*`),
  the headscale control URL, or host inventory. They live in `.env` and are
  passed in by `bin/copy`; PowerShell scripts take them as parameters
  (`-Anchors`, `-HeadscaleUrl`), never hardcoded.
- **Never commit secrets.** Hand-authored tokens live in `.env`, machine-written
  ones in the `ag-admin-runtime` 1Password item (below); PowerShell scripts
  receive them as arguments.

`.gitignore` covers `.env*` (except `.env.example`),
`service-account.json`, `*.tbz2`/`*.tar.bz2` secret archives and
`scripts/*.rdp`. Add any new artifact that embeds topology or credentials there
in the same commit.

Specs and plans contain topology, so new ones go in the **private**
`ameriglide/it-admin-docs` repo; clone it for context. `docs/superpowers/`
here holds a pointer README and a few docs from before the move; do not add to it.

## Layout

- `bin/` — entry points: Bun/TypeScript (`onboard`, `offboard`,
  `mem0-secret-scan`, ...) and bash (`copy`, `rotate-ssm-activation`, `ssm-ps`).
- `src/` — TypeScript run by Bun, with shared code in `src/lib/`.
- `scripts/` — PowerShell for Windows workstations and servers, plus one shell
  installer (`install-vector-host-metrics.sh`).
- `ops/` — per-service systemd units and scripts, each with its own `test-*.sh`
  (`headscale/`, `guacamole/`), and Kubernetes manifests under `k8s/<job>/`.
- `docs/runbooks/` — operator runbooks (e.g. `sage-system-table-gap.md` for Sage
  `MAS_System` recovery).
- `test/` — Bun tests (`*.test.ts`) and Pester suites (`*.Tests.ps1`).

## Commands

```bash
bun install
bun test                                              # *.test.ts under test/
pwsh -c "Invoke-Pester -Path test -Output Detailed"   # *.Tests.ps1 under test/
```

For ad-hoc shell work, `source ~/Projects/ag-admin/load-env.sh`; the `bin/`
entry points that need `.env` load it themselves. Never plain-`source` `.env`
(the header of `load-env.sh` explains why).

`.env` is a read-only 1Password Environment mount holding hand-authored config
only. Machine-written values (rotated SSM activations, Tailscale keys, Vector
tokens) live in the 1Password item `ag-admin-runtime`, in a vault of the same
name. `bin/copy`, `bin/rotate-ssm-activation` and the scheduled rotator
(`ops/k8s/ssm-rotate` CronJob) read and write it; TypeScript
reads it through `src/lib/op-runtime.ts`. The CronJob fetches
`bin/rotate-ssm-activation` from `main` on every run, so merging a change to
that script is a production deploy (changes to `cronjob.yaml` itself need a
manual apply). It runs there with no checkout or `.env` on a stripped image, so
keep the script self-contained. Reads take seconds; fetch only one field:

```bash
op item get ag-admin-runtime --vault ag-admin-runtime \
   --account ameriglide.1password.com --fields label=SSM_ACTIVATION_ID --reveal
```

There is no `.env.local`; it was removed on 2026-08-21 because it silently
shadowed stale keys in the Environment. Do not reintroduce it.

## PowerShell

`.ps1` files must be pure ASCII (a leading BOM is allowed; see below): Windows PowerShell 5.1 reads them as ANSI, and
a multi-byte character breaks parsing far from the real line (a misleading
"string is missing the terminator"). In this repo the rule also covers **commit
messages**. Check the scripts with `rg`, not `grep -P` (not portable across the
team's greps):

```bash
rg -n '[^\x00-\x7F]' scripts/*.ps1 test/*.ps1   # should print nothing
```

`rg` ignores a leading UTF-8 BOM, as wanted: `scripts/deploy-gcpw.ps1` carries
one on purpose so PowerShell 5.1 reads it as UTF-8.

The husky `pre-commit` hook stamps `$Script:Revision` in each staged `scripts/*.ps1`
and re-stages it. Keep the `$Script:Revision = "..."` line intact in scripts
that have one.

## Server monitoring

See `docs/runbooks/server-monitoring.md` and the "Server monitoring" entries in
`bin/copy`. Better Stack token scoping is in mem0 (`app_id=it-admin`, topic
`betterstack-team-scoped-tokens`).
