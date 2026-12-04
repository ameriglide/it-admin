# sage-mas90-archive-verify.ps1
# Restore check for one sage-MAS90-*.7z.gpg archive (AG-1602): decrypts it
# with a passphrase you supply (normally piped straight from 1Password, so the
# check proves the 1Password copy opens it, not just the copy on the host),
# runs a full `7z t` (every file decompressed and CRC-checked), compares the
# 7z "Files:" count (files only, not folders) with -ExpectedFiles when that is
# given, and extracts one sample file. Deletes all plaintext afterwards.
# Run elevated. ASCII only.
#
#   op read "op://<vault>/<item>/password" |
#     ssh <host> 'powershell -NoProfile -File C:\ProgramData\ag-admin\sage-archive\sage-mas90-archive-verify.ps1 -ArchivePath <file.7z.gpg> -PassphraseFromStdin -ExpectedFiles 67640'
#
# Archives written before 2026-06-16 need -AppendCR (old passphrase-file bug).
param(
    [Parameter(Mandatory)][string]$ArchivePath,
    [switch]$PassphraseFromStdin,
    [string]$PassphraseFile,
    [switch]$AppendCR,
    [int]$ExpectedFiles = 0,
    [string]$Sample = 'MAS90\MAS_System\SY_Company.M4T',
    [string]$WorkDir = (Join-Path $env:ProgramData 'ag-admin\sage-archive\work')
)
$ErrorActionPreference = 'Stop'
$Script:Revision = "10d2098"

# Everything finally touches is a plain path string, set before the try, so
# finally never trips over an undefined variable.
$sevenZip = "$env:ProgramFiles\7-Zip\7z.exe"
$gpg = "${env:ProgramFiles(x86)}\GnuPG\bin\gpg.exe"
$tag      = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$passTmp  = Join-Path $WorkDir "verify-$tag.pass"
$plain    = Join-Path $WorkDir "verify-$tag.7z"
$extract  = Join-Path $WorkDir "verify-$tag"
$gpgHome  = Join-Path $WorkDir "verify-$tag.gnupg"
try {
    if (-not (Test-Path $ArchivePath)) { throw "Archive not found: $ArchivePath" }
    if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Force $WorkDir | Out-Null }
    if (-not (Test-Path $sevenZip)) { throw "7-Zip not found at $sevenZip" }
    if (-not (Test-Path $gpg)) {
        $cmd = Get-Command gpg.exe -ErrorAction SilentlyContinue
        if (-not $cmd) { throw "gpg.exe not found at $gpg or on PATH" }
        $gpg = $cmd.Source
    }

    if ($PassphraseFromStdin) {
        # ReadLine, not ReadToEnd: Windows OpenSSH never delivers EOF to the
        # PowerShell child. Pipe the value WITH a trailing newline.
        $pass = [Console]::In.ReadLine()
        if ($null -eq $pass) { throw 'No passphrase on stdin.' }
    } elseif ($PassphraseFile) {
        $pass = [IO.File]::ReadAllText($PassphraseFile)
    } else { throw 'Give -PassphraseFromStdin or -PassphraseFile.' }
    $pass = $pass.TrimEnd("`r", "`n")
    if ($pass.Length -lt 16) { throw "Passphrase is only $($pass.Length) characters." }
    # The file is written as ASCII, which would silently turn any other
    # character into '?'. Refuse rather than test against a changed value.
    if ($pass -match '[^\x20-\x7E]') { throw 'Passphrase contains non-printable or non-ASCII characters (value not shown).' }
    if ($AppendCR) { $pass += "`r" }
    [IO.File]::WriteAllText($passTmp, $pass, [Text.Encoding]::ASCII)
    $pass = $null
    Write-Host "Passphrase read ($((Get-Item $passTmp).Length) bytes, value not shown)."
    New-Item -ItemType Directory -Force $gpgHome | Out-Null

    $t0 = Get-Date
    # Native calls run with EAP relaxed locally: under PS 5.1 a redirected
    # stderr line becomes a terminating NativeCommandError when EAP is Stop,
    # so a harmless warning would turn a good archive into FAIL. Success is
    # judged by $LASTEXITCODE only.
    & { $ErrorActionPreference = 'Continue'; & $gpg --homedir $gpgHome --batch --yes --quiet --pinentry-mode loopback --passphrase-file $passTmp --output $plain --decrypt $ArchivePath 2>&1 } |
        ForEach-Object { Write-Host "  gpg: $_" }
    if ($LASTEXITCODE -ne 0) { throw "gpg decrypt FAILED (exit $LASTEXITCODE)." }
    Remove-Item $passTmp -Force
    Write-Host ("Decrypt OK: {0:N0} bytes in {1:N0}s" -f (Get-Item $plain).Length, ((Get-Date) - $t0).TotalSeconds)

    $t0 = Get-Date
    # Stringify so stderr ErrorRecords parse like ordinary lines.
    $test = @(& { $ErrorActionPreference = 'Continue'; & $sevenZip t -bd $plain 2>&1 } | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $test | Select-Object -Last 20 | Write-Host; throw "7z t FAILED (exit $LASTEXITCODE)." }
    $test | Where-Object { $_ -match '^(Everything is Ok|Folders:|Files:|Size:|Compressed:)' } | ForEach-Object { Write-Host "  $_" }
    Write-Host ("7z t OK in {0:N0}s" -f ((Get-Date) - $t0).TotalSeconds)

    $filesLine = $test | Where-Object { $_ -match '^Files:\s+(\d+)' } | Select-Object -First 1
    $countChecked = $ExpectedFiles -gt 0
    if ($countChecked) {
        $n = if ($filesLine -match '(\d+)') { [int]$Matches[1] } else { -1 }
        if ($n -ne $ExpectedFiles) { throw "Archive holds $n files, expected $ExpectedFiles." }
        Write-Host "File count matches: $n"
    } else {
        Write-Host "File count NOT checked (give -ExpectedFiles, from the object's files metadata)" -ForegroundColor Yellow
    }

    $xOut = @(& { $ErrorActionPreference = 'Continue'; & $sevenZip x -bd -y "-o$extract" $plain $Sample 2>&1 } | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $xOut | Select-Object -Last 20 | Write-Host; throw "Extracting $Sample FAILED (exit $LASTEXITCODE)." }
    $got = Get-Item (Join-Path $extract $Sample)
    Write-Host ("Sample restored: {0} ({1:N0} bytes, modified {2:u}, sha256 {3})" -f $Sample, $got.Length, $got.LastWriteTime, (Get-FileHash $got.FullName -Algorithm SHA256).Hash.ToLowerInvariant())
    if ($countChecked) { Write-Host 'VERIFY RESULT: PASS' -ForegroundColor Green }
    else { Write-Host 'VERIFY RESULT: PASS (file count not checked)' -ForegroundColor Green }
}
catch {
    Write-Host "VERIFY RESULT: FAIL - $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    $cleanupFailed = $false
    foreach ($p in $passTmp, $plain) {
        if (Test-Path $p) {
            try { Remove-Item $p -Force -ErrorAction Stop }
            catch { Write-Host "CLEANUP FAILED: ${p}: $($_.Exception.Message)" -ForegroundColor Red; $cleanupFailed = $true }
        }
    }
    # gpg 2.x starts a gpg-agent for the temp homedir; stop it so the folder
    # can be removed. A failure here is reported but not fatal by itself; the
    # removal below decides.
    if (Test-Path $gpgHome) {
        $gpgconf = Join-Path (Split-Path $gpg -Parent) 'gpgconf.exe'
        if (Test-Path $gpgconf) {
            try {
                & { $ErrorActionPreference = 'Continue'; & $gpgconf --homedir $gpgHome --kill gpg-agent 2>&1 } | Out-Null
                if ($LASTEXITCODE -ne 0) { Write-Host "gpgconf --kill gpg-agent exited $LASTEXITCODE" -ForegroundColor Yellow }
            }
            catch { Write-Host "gpgconf --kill gpg-agent failed: $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
    foreach ($d in $extract, $gpgHome) {
        if (Test-Path $d) {
            try { Remove-Item $d -Recurse -Force -ErrorAction Stop }
            catch { Write-Host "CLEANUP FAILED: ${d}: $($_.Exception.Message)" -ForegroundColor Red; $cleanupFailed = $true }
        }
    }
    # Final sweep, so nothing slips through even if a removal reported success.
    $left = @($passTmp, $plain, $extract, $gpgHome | Where-Object { Test-Path $_ })
    foreach ($p in $left) { Write-Host "CLEANUP FAILED: $p (still present)" -ForegroundColor Red; $cleanupFailed = $true }
    if ($cleanupFailed) { exit 1 }
}
