#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Remove classic Microsoft Teams (1.x) from every user profile on a machine.

.DESCRIPTION
    Classic Teams was retired by Microsoft and no longer runs, but its per-user
    Squirrel install (%LOCALAPPDATA%\Microsoft\Teams) stays on disk and is
    flagged by vulnerability scanners. It is installed per user, so a normal
    machine-wide uninstall (Action1 "Uninstall Software", msiexec) never
    reaches it.

    Designed to run as SYSTEM (Action1). For each real user profile:
      1. Stops classic Teams.exe processes running from that profile.
      2. Runs the profile's Update.exe --uninstall -s (silent), with a timeout.
      3. Deletes the leftover install folder.
      4. Removes the per-user Uninstall\Teams registry key and the
         com.squirrel.Teams.Teams Run value, loading NTUSER.DAT into a
         temporary hive when the user is not signed in.
    It also removes the "Teams Machine-Wide Installer" MSI if still present,
    because that MSI reinstalls classic Teams for every user at logon.

    New Teams (MSIX package MSTeams, process ms-teams.exe) lives under
    %LOCALAPPDATA%\Packages and is never touched.

    Idempotent. Never reboots. Prints one verdict line per profile.
    Exit 0 = clean (or -WhatIf preview), exit 1 = leftovers remain.

.PARAMETER WhatIf
    Report what would be removed without changing anything.

.EXAMPLE
    .\remove-teams-classic-peruser.ps1 -WhatIf

.EXAMPLE
    .\remove-teams-classic-peruser.ps1

.NOTES
    ASCII only -- Windows PowerShell 5.1 parses scripts as ANSI.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param()

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$Script:Revision = "48ddb9e"

Write-Host "remove-teams-classic-peruser.ps1 rev $Script:Revision" -ForegroundColor DarkGray

# Check if this is the latest version. Only prompt when someone is at the
# console: under Action1 (SYSTEM, no desktop) Read-Host would hang the job.
try {
    $commits = Invoke-RestMethod -Uri "https://api.github.com/repos/ameriglide/it-admin/commits?path=scripts/remove-teams-classic-peruser.ps1&per_page=2" -ErrorAction Stop
    $knownRevs = $commits | ForEach-Object { $_.sha.Substring(0, 7) }
    if ($Script:Revision -ne "dev" -and $Script:Revision -notin $knownRevs) {
        Write-Host ""
        Write-Host "  WARNING: You are running rev $Script:Revision but the latest is $($knownRevs[0])" -ForegroundColor Red
        Write-Host "  Re-download the script to get the latest version." -ForegroundColor Red
        Write-Host ""
        if ([Environment]::UserInteractive -and $env:USERNAME -ne "$env:COMPUTERNAME`$") {
            $continue = Read-Host "  Press Enter to continue anyway, or Ctrl+C to abort"
        }
    }
} catch {}

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  Remove classic Teams (per user)" -ForegroundColor Cyan
if ($WhatIfPreference) {
    Write-Host "  PREVIEW (-WhatIf): nothing will change" -ForegroundColor Cyan
}
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

$UninstallRel = "Software\Microsoft\Windows\CurrentVersion\Uninstall\Teams"
$RunRel       = "Software\Microsoft\Windows\CurrentVersion\Run"
$RunValue     = "com.squirrel.Teams.Teams"
$TimeoutSec   = 120
$leftovers    = 0

# --- [1/3] Teams Machine-Wide Installer -------------------------------------
Write-Host "[1/3] Teams Machine-Wide Installer..." -ForegroundColor Yellow
$mwi = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
) | ForEach-Object { Get-ItemProperty -Path $_ -ErrorAction SilentlyContinue } |
    Where-Object { $_.DisplayName -eq "Teams Machine-Wide Installer" }

if (-not $mwi) {
    Write-Host "  not installed" -ForegroundColor Green
} else {
    foreach ($m in $mwi) {
        $code = $m.PSChildName
        if ($PSCmdlet.ShouldProcess("Teams Machine-Wide Installer $($m.DisplayVersion) $code", "msiexec /x")) {
            $p = Start-Process -FilePath "msiexec.exe" -ArgumentList "/x $code /qn /norestart" -Wait -PassThru
            if ($p.ExitCode -in 0, 1605, 3010) {
                Write-Host "  removed $($m.DisplayVersion) (msiexec exit $($p.ExitCode))" -ForegroundColor Green
            } else {
                Write-Warning "  msiexec exit $($p.ExitCode) removing $code"
                $leftovers++
            }
        }
    }
}

# --- [2/3] Per-user classic Teams --------------------------------------------
Write-Host ""
Write-Host "[2/3] Per-user classic Teams..." -ForegroundColor Yellow

# Run reg.exe without letting its stderr become a terminating error: on
# Windows PowerShell 5.1, "2>&1" under ErrorActionPreference=Stop throws on the
# first stderr line. Returns the exit code.
function Invoke-Reg {
    param([string[]]$RegArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & reg.exe @RegArgs 2>&1 | Out-Null
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
}

# Local/domain users are S-1-5-21-*, Entra ID users are S-1-12-1-*. The exact
# match also drops the "<sid>.bak" entries Windows leaves after a temp-profile
# event, and duplicate paths are processed once.
$profiles = Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" |
    Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' } |
    ForEach-Object {
        [pscustomobject]@{
            Sid  = $_.PSChildName
            Path = (Get-ItemProperty -Path $_.PSPath).ProfileImagePath
        }
    } |
    Where-Object { $_.Path -and (Test-Path -LiteralPath $_.Path) } |
    Sort-Object -Property Path -Unique

$verdicts = @()

foreach ($prof in $profiles) {
    $user     = Split-Path -Leaf $prof.Path
    $teamsDir = Join-Path $prof.Path "AppData\Local\Microsoft\Teams"
    $updExe   = Join-Path $teamsDir "Update.exe"
    $actions  = @()
    $hiveRoot = $null
    $tempHive = $null
    $regUnchecked = $false

    try {
        # Registry hive: use the loaded one, or load NTUSER.DAT temporarily.
        if (Test-Path -LiteralPath "Registry::HKEY_USERS\$($prof.Sid)") {
            $hiveRoot = "Registry::HKEY_USERS\$($prof.Sid)"
        } else {
            $ntuser = Join-Path $prof.Path "NTUSER.DAT"
            if (Test-Path -LiteralPath $ntuser) {
                $hiveName = "AG_TeamsCleanup_$($prof.Sid -replace '[^0-9]', '')"
                if ((Invoke-Reg @("load", "HKU\$hiveName", $ntuser)) -eq 0) {
                    $tempHive = $hiveName
                    $hiveRoot = "Registry::HKEY_USERS\$tempHive"
                } else {
                    $regUnchecked = $true
                    Write-Warning "  ${user}: could not load NTUSER.DAT (in use?); registry not checked"
                }
            }
        }

        $uninstKey = if ($hiveRoot) { Join-Path $hiveRoot $UninstallRel } else { $null }
        $runKey    = if ($hiveRoot) { Join-Path $hiveRoot $RunRel } else { $null }
        $hasDir    = Test-Path -LiteralPath $teamsDir
        $hasKey    = $uninstKey -and (Test-Path -LiteralPath $uninstKey)
        $hasRun    = $runKey -and (Test-Path -LiteralPath $runKey) -and
                     ($null -ne (Get-ItemProperty -LiteralPath $runKey -Name $RunValue -ErrorAction SilentlyContinue))

        if (-not ($hasDir -or $hasKey -or $hasRun)) {
            if ($regUnchecked) {
                if (-not $WhatIfPreference) { $leftovers++ }
                $verdicts += [pscustomobject]@{ User = $user; Verdict = "LEFTOVER: no folder, registry not checked (hive locked)" }
            } else {
                $verdicts += [pscustomobject]@{ User = $user; Verdict = "clean" }
            }
            continue
        }

        if ($hasDir) {
            # Stop classic Teams.exe from this profile only (new Teams is ms-teams.exe).
            Get-Process -Name "Teams" -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -and $_.Path.StartsWith($teamsDir, [StringComparison]::OrdinalIgnoreCase) } |
                ForEach-Object {
                    if ($PSCmdlet.ShouldProcess("$user Teams.exe pid $($_.Id)", "Stop-Process")) {
                        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
                    }
                }

            if (Test-Path -LiteralPath $updExe) {
                if ($PSCmdlet.ShouldProcess("$user $updExe", "Update.exe --uninstall -s")) {
                    $p = Start-Process -FilePath $updExe -ArgumentList "--uninstall -s" -PassThru
                    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
                        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                        Write-Warning "  ${user}: Update.exe timed out after ${TimeoutSec}s; deleting folder instead"
                    }
                    $actions += "uninstalled"
                }
            }

            if ($PSCmdlet.ShouldProcess("$user $teamsDir", "Remove folder")) {
                Start-Sleep -Seconds 2
                Remove-Item -LiteralPath $teamsDir -Recurse -Force -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $teamsDir) {
                    Write-Warning "  ${user}: could not fully delete $teamsDir (files in use?)"
                } else {
                    $actions += "folder removed"
                }
            } else {
                $actions += "would remove folder"
            }
        }

        if ($hasKey -and $PSCmdlet.ShouldProcess("$user $UninstallRel", "Remove registry key")) {
            Remove-Item -LiteralPath $uninstKey -Recurse -Force
            $actions += "uninstall key removed"
        } elseif ($hasKey) {
            $actions += "would remove uninstall key"
        }

        if ($hasRun -and $PSCmdlet.ShouldProcess("$user Run\$RunValue", "Remove registry value")) {
            Remove-ItemProperty -LiteralPath $runKey -Name $RunValue -Force
            $actions += "autostart removed"
        } elseif ($hasRun) {
            $actions += "would remove autostart"
        }

        # Re-check.
        $still = @()
        if (Test-Path -LiteralPath $teamsDir) { $still += "folder" }
        if ($uninstKey -and (Test-Path -LiteralPath $uninstKey)) { $still += "uninstall key" }
        if ($regUnchecked) { $still += "registry not checked (hive locked)" }

        if ($WhatIfPreference) {
            $verdicts += [pscustomobject]@{ User = $user; Verdict = "FOUND: " + ($actions -join ", ") }
        } elseif ($still.Count -gt 0) {
            $leftovers++
            $verdicts += [pscustomobject]@{ User = $user; Verdict = "LEFTOVER: " + ($still -join ", ") }
        } else {
            $verdicts += [pscustomobject]@{ User = $user; Verdict = "removed (" + ($actions -join ", ") + ")" }
        }
    } catch {
        $leftovers++
        $verdicts += [pscustomobject]@{ User = $user; Verdict = "ERROR: $($_.Exception.Message)" }
    } finally {
        if ($tempHive) {
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
            if ((Invoke-Reg @("unload", "HKU\$tempHive")) -ne 0) {
                Write-Warning "  ${user}: could not unload temporary hive HKU\$tempHive"
            }
        }
    }
}

foreach ($v in $verdicts) {
    $color = if ($v.Verdict -like "LEFTOVER*" -or $v.Verdict -like "ERROR*") { "Red" }
             elseif ($v.Verdict -like "FOUND*") { "Yellow" }
             else { "Green" }
    Write-Host ("  {0,-28} {1}" -f $v.User, $v.Verdict) -ForegroundColor $color
}

# --- [3/3] Verdict ------------------------------------------------------------
Write-Host ""
Write-Host "[3/3] Verdict..." -ForegroundColor Yellow
if ($WhatIfPreference) {
    Write-Host "  PREVIEW complete; re-run without -WhatIf to remove." -ForegroundColor Green
    exit 0
} elseif ($leftovers -gt 0) {
    Write-Host "  $leftovers item(s) left behind; see above. No reboot performed." -ForegroundColor Red
    exit 1
} else {
    Write-Host "  Classic Teams is gone from this machine. No reboot performed." -ForegroundColor Green
    exit 0
}
