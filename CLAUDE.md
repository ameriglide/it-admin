# it-admin

IT administration scripts and ops tooling for AmeriGlide. `AGENTS.md` is a
symlink to this file — edit this file, never the symlink.

The repo is `ameriglide/it-admin`, commonly checked out at `~/Projects/ag-admin`;
memories and tooling for it are filed under `it-admin`. Operational detail
(credential locations, monitoring IDs, per-host specifics, API quirks) lives in
mem0 under `app_id=it-admin` and `team-shared`, not here.

## This repo is PUBLIC

Workstation and server setup one-liners `irm` raw files from it without auth.

- **Never commit internal network topology**: tailnet/CGNAT IPs (`100.64.0.*`),
  the headscale control URL, or host inventory. They live in `.env` and are
  passed in by `bin/copy`; PowerShell scripts take them as parameters
  (`-Anchors`, `-HeadscaleUrl`) and must not hardcode them.
- **Never commit secrets.** Tokens live in `.env` and are passed as arguments.

`.gitignore` already covers `.env*` (except `.env.example`),
`service-account.json`, `*.tbz2`/`*.tar.bz2` secret archives and
`scripts/*.rdp`. If you add an artifact that embeds topology or credentials,
add it there in the same commit.

New specs and plans go in the **private** `ameriglide/it-admin-docs` repo,
because they contain topology. (`docs/superpowers/` here still holds one older
spec/plan pair; do not add to it.)

## Layout

- `bin/` — bash entry points (`copy`, `onboard`, `offboard`, `ssm-ps`,
  `rotate-ssm-activation`, `mem0-secret-scan`, ...).
- `src/` — TypeScript run by Bun, with shared code in `src/lib/`.
- `scripts/` — PowerShell for Windows workstations and servers, plus a couple
  of shell installers.
- `ops/` — systemd units, scripts and manifests per service (`headscale/`,
  `guacamole/`, `k8s/`).
- `docs/runbooks/` — operator runbooks.
- `test/` — Bun tests (`*.test.ts`) and Pester suites (`*.Tests.ps1`).

## Commands

```bash
bun install
bun test                                              # *.test.ts under test/
pwsh -c "Invoke-Pester -Path test -Output Detailed"   # *.Tests.ps1 under test/
```

Load the environment with `source ~/Projects/ag-admin/load-env.sh`. Do **not**
plain-`source` `.env` — see the mem0 note on how that file is mounted.

`.env` is a read-only 1Password Environment mount holding hand-authored config
only. Machine-written values (rotated SSM activations, Tailscale keys, Vector
tokens) live in the 1Password item `ag-admin-runtime`, in a vault of the same
name; `bin/copy`, `bin/rotate-ssm-activation` and `src/lib/op-runtime.ts` read
and write it. Reads take seconds, so fetch only the field you need:

```bash
op item get ag-admin-runtime --vault ag-admin-runtime \
   --account ameriglide.1password.com --fields label=SSM_ACTIVATION_ID --reveal
```

There is no `.env.local`; it was removed on 2026-08-21 because it silently
shadowed stale keys in the Environment. Do not reintroduce it.

## PowerShell

The pure-ASCII rule also covers **commit messages** in this repo. Check with
`rg`, not `grep -P` (not portable across the team's greps):

```bash
rg -n '[^\x00-\x7F]' scripts/*.ps1   # should print nothing
```

`rg` ignores a leading UTF-8 BOM, which is what you want:
`scripts/deploy-gcpw.ps1` carries one on purpose, so PowerShell 5.1 reads it as
UTF-8.

The husky `pre-commit` hook stamps `$Script:Revision` in each staged `.ps1`
and re-stages it. Keep the `$Script:Revision = "..."` line intact.

## Server monitoring

See `docs/runbooks/server-monitoring.md` and the "Server monitoring" entries in
`bin/copy`. Better Stack token scoping is in mem0 (`app_id=it-admin`, topic
`betterstack-team-scoped-tokens`).
