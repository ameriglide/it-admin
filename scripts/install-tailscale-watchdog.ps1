# install-tailscale-watchdog.ps1
# Server-only installer: provision/reuse a Better Stack heartbeat, write config,
# copy the watchdog, register the task, and (when -VectorSourceToken and
# -VectorIngestHost are given and -SkipVector is not) install Vector
# host_metrics. Run once per server. ASCII only.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Server,
    [Parameter(Mandatory)][string[]]$Anchors,
    [string]$BetterStackApiToken = $env:BETTERSTACK_UPTIME_TOKEN,
    [int]$PolicyId = 114897,
    [string]$VectorSourceToken,
    [string]$VectorIngestHost,
    [switch]$SkipVector
)
$ErrorActionPreference = 'Stop'
$Script:Revision = "daf0205"

if (-not $BetterStackApiToken) { throw "BetterStack API token required (-BetterStackApiToken or BETTERSTACK_UPTIME_TOKEN)." }

$BaseDir = Join-Path $env:ProgramData 'ag-admin'
New-Item -ItemType Directory -Path $BaseDir -Force | Out-Null

# When run standalone (irm | run from $env:TEMP), only this script is present in
# $PSScriptRoot; fetch the sibling scripts it needs from the public repo. When
# run from a cloned scripts/ dir, the local copies are used as-is.
$RawBase = 'https://raw.githubusercontent.com/ameriglide/it-admin/main/scripts'
function Get-RepoScript {
    param([Parameter(Mandatory)][string]$Name)
    $local = Join-Path $PSScriptRoot $Name
    if (Test-Path $local) { return $local }
    $dest = Join-Path $env:TEMP $Name
    Invoke-WebRequest -Uri "$RawBase/$Name" -OutFile $dest -UseBasicParsing
    return $dest
}

# 1. Provision or reuse the heartbeat.
$headers = @{ Authorization = "Bearer $BetterStackApiToken" }
$hbName  = "tailnet-$Server"
$list    = Invoke-RestMethod -Uri 'https://uptime.betterstack.com/api/v2/heartbeats' -Headers $headers
$existing = $list.data | Where-Object { $_.attributes.name -eq $hbName } | Select-Object -First 1
if ($existing) {
    $hbUrl = $existing.attributes.url
    # Ensure the reused heartbeat routes through the escalation policy (idempotent).
    # Non-fatal: a policy-patch hiccup must not abort the install.
    try {
        $patch = @{ policy_id = $PolicyId } | ConvertTo-Json
        Invoke-RestMethod -Uri "https://uptime.betterstack.com/api/v2/heartbeats/$($existing.id)" -Headers $headers -Method Patch -Body $patch -ContentType 'application/json' | Out-Null
        Write-Host "Reusing heartbeat '$hbName' (policy $PolicyId ensured)." -ForegroundColor Green
    } catch {
        Write-Warning "Reusing heartbeat '$hbName', but failed to set policy $PolicyId : $($_.Exception.Message)"
    }
} else {
    # Token is team-scoped, so do NOT pass a team id (the API rejects it).
    # policy_id routes the heartbeat through the AmeriGlide escalation policy,
    # matching the zombie detector (AG-25).
    $body = @{ name = $hbName; period = 300; grace = 900; policy_id = $PolicyId } | ConvertTo-Json
    $created = Invoke-RestMethod -Uri 'https://uptime.betterstack.com/api/v2/heartbeats' -Headers $headers -Method Post -Body $body -ContentType 'application/json'
    $hbUrl = $created.data.attributes.url
    Write-Host "Created heartbeat '$hbName' (policy $PolicyId)." -ForegroundColor Green
}

# 2. Write config.
$config = [ordered]@{
    heartbeatUrl                     = $hbUrl
    anchors                          = $Anchors
    intervalMinutes                  = 5
    minRestartGapMinutes             = 10
    maxRestartsPerHour               = 3
    consecutiveFailuresBeforeRestart = 2
}
$config | ConvertTo-Json | Set-Content -Path (Join-Path $BaseDir 'tailscale-watchdog.config.json')

# 3. Copy scripts.
Copy-Item -Path (Get-RepoScript 'watchdog-core.ps1')                 -Destination $BaseDir -Force
Copy-Item -Path (Get-RepoScript 'tailscale-watchdog.ps1')            -Destination $BaseDir -Force
Copy-Item -Path (Get-RepoScript 'repair-tailscale-service-deps.ps1') -Destination $BaseDir -Force

# 4. Register the scheduled task.
& (Get-RepoScript 'register-watchdog-task.ps1')

# 5. Provision or reuse the memory heartbeat, then install the memory watchdog.
# This beats "memory-<server>" only while commit/memory is healthy and withholds
# the beat when commit is exhausted, so a box that is still "up" and answering
# pings but out of commit (allocations failing, DWM crashing, RDP sessions
# logging off) still pages. The liveness heartbeat above cannot see that state.
# Same escalation policy as tailnet-<server>.
$memHbName   = "memory-$Server"
$memList     = Invoke-RestMethod -Uri 'https://uptime.betterstack.com/api/v2/heartbeats' -Headers $headers
$memExisting = $memList.data | Where-Object { $_.attributes.name -eq $memHbName } | Select-Object -First 1
if ($memExisting) {
    $memHbUrl = $memExisting.attributes.url
    try {
        $patch = @{ policy_id = $PolicyId } | ConvertTo-Json
        Invoke-RestMethod -Uri "https://uptime.betterstack.com/api/v2/heartbeats/$($memExisting.id)" -Headers $headers -Method Patch -Body $patch -ContentType 'application/json' | Out-Null
        Write-Host "Reusing heartbeat '$memHbName' (policy $PolicyId ensured)." -ForegroundColor Green
    } catch {
        Write-Warning "Reusing heartbeat '$memHbName', but failed to set policy $PolicyId : $($_.Exception.Message)"
    }
} else {
    $memBody    = @{ name = $memHbName; period = 300; grace = 600; policy_id = $PolicyId } | ConvertTo-Json
    $memCreated = Invoke-RestMethod -Uri 'https://uptime.betterstack.com/api/v2/heartbeats' -Headers $headers -Method Post -Body $memBody -ContentType 'application/json'
    $memHbUrl   = $memCreated.data.attributes.url
    Write-Host "Created heartbeat '$memHbName' (policy $PolicyId)." -ForegroundColor Green
}
$memConfig = [ordered]@{
    heartbeatUrl = $memHbUrl
    commitPctMax = 90    # withhold the beat at/above this % committed
    availMbMin   = 512   # ...or below this many MB physical free
}
$memConfig | ConvertTo-Json | Set-Content -Path (Join-Path $BaseDir 'memory-watchdog.config.json')
Copy-Item -Path (Get-RepoScript 'memory-watchdog.ps1') -Destination $BaseDir -Force
& (Get-RepoScript 'register-memory-heartbeat-task.ps1')

# 6. Disable WPAD proxy auto-detect (AG-48). tailscaled runs as SYSTEM and these
# servers use no proxy; leaving WPAD on lets a brief outbound hiccup wedge
# tailscaled for hours via a hung WinHTTP GetProxyForURL. Idempotent.
& (Get-RepoScript 'disable-wpad-proxy.ps1')

# 7. Sever the spurious WinHttpAutoProxySvc dependency so a reboot -- or a GPO/
# baseline re-push -- can never wedge iphlpsvc + Tailscale (AG-46 follow-up).
# Idempotent; the watchdog also re-applies this before any restart.
& (Get-RepoScript 'repair-tailscale-service-deps.ps1')

# 8. Install Vector host_metrics when -VectorSourceToken and -VectorIngestHost
# are given and -SkipVector is not (AMG-403). A token without an ingest host
# warns and skips rather than installing a config that silently ingests
# nothing. install-vector-host-metrics.ps1 is idempotent (skips the binary if
# already present), so re-running against an already-onboarded box is safe.
if (-not $SkipVector -and $VectorSourceToken) {
    if ($VectorIngestHost) {
        & (Get-RepoScript 'install-vector-host-metrics.ps1') -SourceToken $VectorSourceToken -IngestHost $VectorIngestHost -HostName $Server
    } else {
        Write-Warning "Skipping Vector: -VectorIngestHost not supplied (per-source ingesting host, e.g. s<id>.us-east-9.betterstackdata.com)."
    }
}

Write-Host "Watchdog installed on $Server." -ForegroundColor Green
