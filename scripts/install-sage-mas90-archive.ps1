# install-sage-mas90-archive.ps1
# Installs (idempotently) the monthly Sage MAS90 archive (AG-1602) on the Sage
# server: copies the archive scripts to ProgramData\ag-admin\sage-archive
# (locked to SYSTEM + Administrators), writes config.json, optionally stores
# the gpg passphrase, and registers the 'AG Sage MAS90 Archive' task (SYSTEM,
# monthly). Run elevated; the three archive scripts must sit in the same
# folder as this installer (sources resolve from $PSScriptRoot). ASCII only.
#
#   .\install-sage-mas90-archive.ps1 -HeartbeatUrl <url> -Bucket <bucket>
#   .\install-sage-mas90-archive.ps1 -Uninstall      # keeps logs, config and passphrase
#
# Store/replace the passphrase (from an external shell, e.g. the Mac):
#   op read "op://<vault>/<item>/password" | ssh <host> 'powershell -NoProfile -File C:\Temp\install-sage-mas90-archive.ps1 -PassphraseFromStdin'
# The passphrase must arrive on the process's real stdin (powershell -File run
# from an external shell or ssh). Piping into the script from inside a
# PowerShell session fills $input, not stdin, so ReadLine would wait on the
# keyboard and echo what is typed.
#
# Config parameters (-HeartbeatUrl, -Bucket, -Prefix, -Source, -AwsProfile)
# left out keep their value from an existing config.json. -Day and -At are not
# stored: every run re-registers the task with the values given, or the
# defaults (15th at 20:00) when they are left out.
param(
    [string]$HeartbeatUrl,
    [string]$Bucket,
    [string]$Prefix,
    [string]$Source,
    # Named AWS CLI profile for the upload. Empty = default chain (instance role).
    [string]$AwsProfile,
    [switch]$PassphraseFromStdin,
    # Day of month and local time of the run. The server is on Eastern time.
    [ValidateRange(1, 28)][int]$Day = 15,
    [string]$At = '20:00',
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$Script:Revision = "13c8779"

$taskName = 'AG Sage MAS90 Archive'
$destDir  = Join-Path $env:ProgramData 'ag-admin\sage-archive'
$cfgPath  = Join-Path $destDir 'config.json'
$passFile = Join-Path $destDir 'passphrase.dat'
$scripts  = 'sage-mas90-archive.ps1', 'sage-mas90-archive-lib.ps1', 'sage-mas90-archive-verify.ps1'

if ($Uninstall) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "  Removed task '$taskName'." -ForegroundColor Green
    } else {
        Write-Host "  Task '$taskName' was not registered." -ForegroundColor Yellow
    }
    $removed = 0
    $failed  = 0
    foreach ($s in $scripts) {
        $p = Join-Path $destDir $s
        if (Test-Path $p) {
            try {
                Remove-Item $p -Force -ErrorAction Stop
                Write-Host "  Removed $p." -ForegroundColor Green
                $removed++
            } catch {
                Write-Warning "Could not remove ${p}: $($_.Exception.Message)"
                $failed++
            }
        }
    }
    if ($failed -gt 0) {
        Write-Warning "$failed script(s) could not be removed; see the warnings above."
    } elseif ($removed -eq 0) {
        Write-Host "  No scripts were present in $destDir."
    }
    Write-Host "  Logs, config and passphrase left in $destDir."
    return
}

# 1. Folder, locked down: the passphrase and heartbeat URL live here.
if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Force $destDir | Out-Null }
& icacls.exe $destDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls on $destDir failed." }

# 2. Scripts.
foreach ($s in $scripts) {
    $src = Join-Path $PSScriptRoot $s
    if (-not (Test-Path $src)) { throw "$s not found next to this script." }
    $dst = Join-Path $destDir $s
    if ((Resolve-Path $src).Path -ne $dst) { Copy-Item $src $dst -Force }
}

# 3. Config, merged with what is there.
$cfg = [ordered]@{ heartbeatUrl = ''; bucket = ''; prefix = 'sage/'; source = 'C:\Sage\Sage 100\MAS90'; awsProfile = '' }
if (Test-Path $cfgPath) {
    $old = Get-Content $cfgPath -Raw | ConvertFrom-Json
    foreach ($k in @($cfg.Keys)) { if ($null -ne $old.$k) { $cfg[$k] = [string]$old.$k } }
}
if ($PSBoundParameters.ContainsKey('HeartbeatUrl')) { $cfg.heartbeatUrl = $HeartbeatUrl }
if ($PSBoundParameters.ContainsKey('Bucket'))       { $cfg.bucket = $Bucket }
if ($PSBoundParameters.ContainsKey('Prefix'))       { $cfg.prefix = $Prefix }
if ($PSBoundParameters.ContainsKey('Source'))       { $cfg.source = $Source }
if ($PSBoundParameters.ContainsKey('AwsProfile'))   { $cfg.awsProfile = $AwsProfile }
[IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json), [Text.Encoding]::ASCII)
Write-Host "  Config: bucket=$($cfg.bucket) prefix=$($cfg.prefix) source=$($cfg.source) heartbeat=$(if ($cfg.heartbeatUrl) { 'set' } else { 'NOT SET' }) awsProfile=$(if ($cfg.awsProfile) { $cfg.awsProfile } else { '(default chain)' })"
if (-not $cfg.heartbeatUrl) {
    Write-Warning "No heartbeatUrl in config; the archive runner will refuse to run without one unless it is run with -NoUpload or -NoHeartbeat. Re-run with -HeartbeatUrl <url>."
}

# 4. Passphrase: this installer writes it with no trailing newline. The old
#    sage-server setup wrote a trailing CR until 2026-06-16, so objects from
#    before then need the passphrase plus a CR to decrypt (verify -AppendCR).
if ($PassphraseFromStdin) {
    # ReadLine, not ReadToEnd: Windows OpenSSH never delivers EOF to the
    # PowerShell child, so ReadToEnd hangs. Pipe the value WITH a newline.
    $pass = [Console]::In.ReadLine()
    if ($null -eq $pass) { throw 'No passphrase on stdin.' }
    $pass = $pass.TrimEnd("`r", "`n")
    # Written as ASCII below, which would silently turn other characters into '?'.
    if ($pass -match '[^\x20-\x7E]') { throw 'Passphrase from stdin contains non-printable or non-ASCII characters.' }
    if ($pass.Length -lt 16) { throw "Passphrase from stdin is only $($pass.Length) characters." }
    [IO.File]::WriteAllText($passFile, $pass, [Text.Encoding]::ASCII)
    $pass = $null
    Write-Host "  Passphrase stored ($((Get-Item $passFile).Length) bytes, value not shown)."
} elseif (-not (Test-Path $passFile)) {
    Write-Warning "No passphrase at $passFile yet; the archive run will fail until one is stored (-PassphraseFromStdin)."
}

# 5. Task. StartBoundary has no offset, so it is local (Eastern) time.
$hhmm = [datetime]::ParseExact($At, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)
$start = (Get-Date -Year 2026 -Month 1 -Day $Day -Hour $hhmm.Hour -Minute $hhmm.Minute -Second 0).ToString('yyyy-MM-ddTHH:mm:ss')
$months = 'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December' |
    ForEach-Object { "<$_ />" }
$runner = Join-Path $destDir 'sage-mas90-archive.ps1'
$xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Monthly encrypted archive of the live Sage 100 MAS90 tree to S3, with a Better Stack heartbeat. See docs/runbooks/sage-mas90-archive.md in it-admin (AG-1602).</Description>
  </RegistrationInfo>
  <Triggers>
    <CalendarTrigger>
      <StartBoundary>$start</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByMonth>
        <DaysOfMonth><Day>$Day</Day></DaysOfMonth>
        <Months>$($months -join '')</Months>
      </ScheduleByMonth>
    </CalendarTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT12H</ExecutionTimeLimit>
    <Priority>7</Priority>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>powershell.exe</Command>
      <Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$runner"</Arguments>
    </Exec>
  </Actions>
</Task>
"@
# -Force replaces an existing task in place, so a failed registration leaves
# the old task intact rather than no task at all.
Register-ScheduledTask -TaskName $taskName -Xml $xml -Force | Out-Null
$next = (Get-ScheduledTaskInfo -TaskName $taskName).NextRunTime
Write-Host "  Registered '$taskName' (SYSTEM, day $Day at $At local). Next run: $next" -ForegroundColor Green
