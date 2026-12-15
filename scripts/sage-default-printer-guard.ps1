# sage-default-printer-guard.ps1
# Puts a Sage user's office printer back as their Windows default after the
# spooler drops it. Runs in the user's own session from the scheduled task
# registered by install-sage-default-printer-guard.ps1. ASCII only.
#
# Why: on the Sage RDS host a default that points at a per-user printer
# connection does not survive a session reconnect. The spooler finds the
# default unusable and falls back to the first local printer, the Sage 100
# Paperless Office driver (PrintService/Admin event 823 with
# DefaultPrinterSelectedBySpooler=1). Guacamole reconnects many times a day,
# so a default set by hand is gone within minutes.
#
# It only acts when the user has exactly ONE printer connection and the
# current default is empty, the Paperless driver, or a Guacamole PDF printer
# this guard set itself as a fallback (see below). A default the user picked
# themselves (Print to PDF, say) is left alone.
#
# Fallback: when the connection still cannot be used after every retry (the
# workstation that shares it is asleep, off, or the user is working from
# home), the session would be left with no usable default at all. Sage 100
# then drops the "Printer" output option and greys out Print and Preview, so
# the user cannot print anything. Instead the guard makes the session's own
# Guacamole PDF printer the default -- printing then downloads a PDF in the
# browser -- and records that it did so. On the next logon or reconnect that
# recorded fallback counts as replaceable, so the office printer comes back
# by itself once it is reachable again. No IT visit either way.
param(
    # Seconds to wait before each check, one after another: checks land 5, 15,
    # 45, 105 and 225 seconds in. Asking for the default is what makes the
    # spooler notice a broken one, and after a reconnect the connection is not
    # usable straight away: the set fails with win32 1801 (invalid printer
    # name), usually for a few seconds, once seen for over a minute. The later
    # checks are the retry. Keep the total under the task's 10-minute limit.
    [int[]]$CheckAfterSeconds = @(5, 10, 30, 60, 120),
    [switch]$WhatIfOnly
)
$ErrorActionPreference = 'Stop'
$Script:Revision = 'dev'

$fallbackPattern = 'Sage 100 Paperless Office Driver*'
$guacPattern     = 'Guacamole PDF (redirected *)'
$logDir     = Join-Path $env:LOCALAPPDATA 'ag-admin'
$logFile    = Join-Path $logDir 'default-printer-guard.log'
# Holds the name of the Guacamole PDF printer the guard last set as a
# fallback, so a later run can tell its own fallback from a user's choice.
$markerFile = Join-Path $logDir 'default-printer-guard.fallback'

function Write-Log([string]$Message) {
    try {
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force $logDir | Out-Null }
        if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 200KB) {
            Set-Content -Path $logFile -Value (Get-Content $logFile -Tail 500) -Encoding ASCII
        }
        Add-Content -Path $logFile -Encoding ASCII `
            -Value ("{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $PID, $Message)
    } catch { }
}

# The user's printer connections, as \\server\printer names. The registry key
# names use commas where the UNC path has backslashes.
function Get-ConnectionPrinter {
    $key = 'HKCU:\Printers\Connections'
    if (-not (Test-Path $key)) { return @() }
    @(Get-ChildItem $key | ForEach-Object { $_.PSChildName -replace ',', '\' })
}

# True when the guard may replace the current default: there is none, it is
# the Paperless driver the spooler falls back to, or it is the Guacamole PDF
# printer the guard itself set as a fallback. Anything else the user chose.
function Test-ReplaceableDefault([string]$Current, [string]$GuardFallback) {
    if (-not $Current) { return $true }
    if ($Current -like $fallbackPattern) { return $true }
    if ($GuardFallback -and $Current -eq $GuardFallback) { return $true }
    return $false
}

# Picks this session's Guacamole PDF printer from the printer names the user
# can see. Guacamole names it after the RDS session id, and on a shared host a
# user may briefly see another session's too, so prefer the exact id. Returns
# '' when there is none (printer redirection off, or not a Guacamole session).
function Select-GuacamolePrinter([string[]]$Names, [int]$SessionId) {
    $guac = @($Names | Where-Object { $_ -like $guacPattern })
    if ($guac.Count -eq 0) { return '' }
    $own = @($guac | Where-Object { $_ -eq "Guacamole PDF (redirected $SessionId)" })
    if ($own.Count -gt 0) { return $own[0] }
    return $guac[0]
}

function Get-GuardFallback {
    if (Test-Path $markerFile) { return (Get-Content $markerFile -TotalCount 1) }
    return ''
}

# The spooler's own calls, not WScript.Network or System.Drawing: WScript
# writes the registry value itself in a driver,port form the spooler never
# uses and logs no event 823, and System.Drawing's PrinterSettings reports no
# default as the text "Default printer is not set." with IsDefaultPrinter
# true, which reads as a printer the user chose.
if (-not ('AgAdmin.Spooler' -as [type])) {
    Add-Type -Namespace AgAdmin -Name Spooler -MemberDefinition @'
[DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool SetDefaultPrinter(string name);
[DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool GetDefaultPrinter(System.Text.StringBuilder buffer, ref int size);
'@
}

# Asks the spooler, not the registry: this is the call that makes the spooler
# validate the default and fall back if it cannot use it. Returns '' when
# there is no default (ERROR_FILE_NOT_FOUND).
function Get-DefaultPrinterName {
    $size = 0
    [void][AgAdmin.Spooler]::GetDefaultPrinter($null, [ref]$size)
    if ($size -eq 0) { return '' }
    $buffer = New-Object System.Text.StringBuilder $size
    if ([AgAdmin.Spooler]::GetDefaultPrinter($buffer, [ref]$size)) { return $buffer.ToString() }
    return ''
}

# Dot-sourcing (the Pester suite) loads the functions without running.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    # @() here, not only inside the function: PowerShell unrolls a one-element
    # array on return, and indexing the resulting string yields its first char.
    $connections = @(Get-ConnectionPrinter)
    # Most Sage users have no office printer; say nothing and leave no log.
    if ($connections.Count -eq 0) { return }
    if ($connections.Count -ne 1) {
        Write-Log ("skip: {0} printer connections, need exactly 1" -f $connections.Count)
        return
    }
    $wanted        = $connections[0]
    $guardFallback = Get-GuardFallback
    $current       = ''

    foreach ($delay in $CheckAfterSeconds) {
        Start-Sleep -Seconds $delay
        $current = Get-DefaultPrinterName
        # Done. A later fallback logs event 823, which starts a fresh run.
        if ($current -eq $wanted) {
            if ($guardFallback) { Remove-Item $markerFile -ErrorAction SilentlyContinue }
            return
        }
        if (-not (Test-ReplaceableDefault $current $guardFallback)) {
            Write-Log "leave: default is '$current', chosen by the user"
            return
        }
        if ($WhatIfOnly) {
            Write-Log "whatif: would change default from '$current' to '$wanted'"
            continue
        }
        $ok  = [AgAdmin.Spooler]::SetDefaultPrinter($wanted)
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $now = Get-DefaultPrinterName
        Write-Log ("set: '{0}' -> '{1}', ok={2} win32={3}, now '{4}'" -f `
            $current, $wanted, $ok, $err, $now)
        if ($now -eq $wanted) {
            if ($guardFallback) { Remove-Item $markerFile -ErrorAction SilentlyContinue }
            return
        }
        $current = $now
    }

    # Every retry failed: the connection cannot be reached from here. Leave
    # the session printing to a PDF rather than to nothing.
    $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    $names     = @(Get-CimInstance Win32_Printer | ForEach-Object Name)
    $guac      = Select-GuacamolePrinter $names $sessionId
    if (-not $guac) {
        Write-Log "unreachable: '$wanted' not usable and no Guacamole PDF printer in session $sessionId"
        return
    }
    if ($current -eq $guac) { return }
    if ($WhatIfOnly) {
        Write-Log "whatif: would fall back from '$current' to '$guac'"
        return
    }
    $ok  = [AgAdmin.Spooler]::SetDefaultPrinter($guac)
    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($ok) { Set-Content -Path $markerFile -Value $guac -Encoding ASCII }
    Write-Log ("fallback: '{0}' unreachable, '{1}' -> '{2}', ok={3} win32={4}" -f `
        $wanted, $current, $guac, $ok, $err)
} catch {
    Write-Log ("error: {0}" -f $_.Exception.Message)
}
