# Helpers for sage-mas90-archive.ps1 (AG-1602). Kept pure (no VSS/7z/gpg/aws)
# so Pester can test them off Windows. Dot-source this file. ASCII only.
$Script:Revision = "13c8779"

function New-SageArchiveName {
    # sage-MAS90-<UTC yyyyMMddTHHmmssZ>.7z.gpg, the same shape the TierPoint
    # sage-server task used, so the S3 listing stays one sortable series.
    param([Parameter(Mandatory)][datetime]$When)
    $utc = $When.ToUniversalTime()
    return 'sage-MAS90-{0}.7z.gpg' -f $utc.ToString('yyyyMMdd\THHmmss\Z', [Globalization.CultureInfo]::InvariantCulture)
}

function Join-S3Key {
    # An empty prefix (or just '/') means the bucket root: returns $Name alone.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Prefix, [Parameter(Mandatory)][string]$Name)
    $p = $Prefix.Trim('/')
    if ($p) { return "$p/$Name" } else { return $Name }
}

function Assert-SageArchiveSource {
    # Refuses a source that is not a live MAS90 root. The Aug 28 migration copy
    # under C:\sage-migrate looks identical (same folder names) and must never
    # be archived as if it were live data.
    param([Parameter(Mandatory)][string]$Path)
    $full = $Path.TrimEnd('\')
    if ($full -match '(?i)\\sage-migrate(\\|$)') {
        throw "Refusing to archive '$Path': that is the frozen migration copy, not live MAS90."
    }
    if ($full -notmatch '(?i)\\MAS90$') {
        throw "Refusing to archive '$Path': expected a path ending in \MAS90."
    }
    if ($full -notmatch '^[A-Za-z]:\\') {
        throw "Refusing to archive '$Path': expected an absolute local path (X:\...)."
    }
}

function Get-ShadowSourcePath {
    # Maps a live path onto the same path inside a mounted VSS snapshot.
    #   Get-ShadowSourcePath 'C:\Sage\Sage 100\MAS90' 'C:\ProgramData\x\shadow'
    #   -> 'C:\ProgramData\x\shadow\Sage\Sage 100\MAS90'
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$ShadowRoot)
    $rel = $Source.TrimEnd('\') -replace '^[A-Za-z]:\\?', ''
    # String concat, not Join-Path: Join-Path needs the drive to exist, which
    # breaks Pester off Windows.
    return ($ShadowRoot.TrimEnd('\') + '\' + $rel)
}

function Get-SageArchiveVolume {
    # 'C:\Sage\Sage 100\MAS90' -> 'C:\' (the form Win32_ShadowCopy.Create wants)
    param([Parameter(Mandatory)][string]$Source)
    if ($Source -notmatch '^([A-Za-z]):') { throw "No drive letter in '$Source'." }
    return ($Matches[1].ToUpperInvariant() + ':\')
}

function Get-StaleLogs {
    # Log files beyond the newest $Keep, newest first. Input: FileInfo-like
    # objects with Name and LastWriteTime.
    param([object[]]$Files = @(), [int]$Keep = 24)
    $sorted = @($Files | Sort-Object LastWriteTime -Descending)
    if ($sorted.Count -le $Keep) { return @() }
    return @($sorted[$Keep..($sorted.Count - 1)])
}

function Format-HeartbeatFailBody {
    # Better Stack shows the /fail body on the incident; keep it short.
    # An exception can carry an empty message; that must not make the /fail
    # POST itself fail, so empty input is allowed and reported as such.
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Computer = $env:COMPUTERNAME
    )
    $m = ($Message -replace '\s+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($m)) { $m = '(no message)' }
    if ($m.Length -gt 900) { $m = $m.Substring(0, 900) + ' [truncated]' }
    return "sage-mas90-archive on ${Computer}: $m"
}
