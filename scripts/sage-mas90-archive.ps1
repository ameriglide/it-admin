# sage-mas90-archive.ps1
# Monthly encrypted archive of the LIVE Sage 100 MAS90 tree to S3 (AG-1602).
# Replaces the SageArchive task that ran on the decommissioned TierPoint
# sage-server. Runs as SYSTEM from the 'AG Sage MAS90 Archive' scheduled task
# that install-sage-mas90-archive.ps1 registers. ASCII only.
#
# Steps:
#   1. VSS snapshot of the source volume, so the archive is one consistent
#      point in time even with users and the sage-gql sync writing.
#   2. 7-Zip the MAS90 tree out of the snapshot, then `7z t` it.
#   3. gpg --symmetric AES256 with the passphrase file (no trailing newline;
#      see the 1Password item notes for the old CR quirk), then decrypt the
#      result to a hash and compare it with the .7z: a roundtrip check.
#   4. Delete the plaintext .7z, upload the .gpg to S3 (GLACIER_IR), check
#      the uploaded size and sha256 metadata with head-object. The metadata
#      check proves only what was stored; content integrity rests on the size
#      check and the AWS CLI's own transfer checksums.
#   5. Beat the Better Stack heartbeat; on a failure after config.json has
#      loaded, POST <url>/fail. config.json loads before the leftover sweep,
#      so a sweep failure is reported too. These cannot reach Better Stack
#      and show up only as a missed heartbeat:
#        - the lib missing, or the folders failing to create;
#        - another run holding the mutex;
#        - config.json missing or unreadable;
#        - a config.json with no heartbeatUrl (the run throws, but there is
#          no URL to POST to);
#        - a failed /fail POST, which is only logged;
#        - a run killed by the task's time limit or a reboot;
#        - a failed success ping, which is only logged.
#
# The S3 region is fixed at us-east-1 (the --region on the aws calls below).
#
#   .\sage-mas90-archive.ps1                       # the scheduled run
#   .\sage-mas90-archive.ps1 -NoUpload -KeepLocal  # local test, no S3, no heartbeat,
#                                                  # and older .gpg files in work\ kept
#
# Config (config.json next to this script, written by the installer):
#   { "heartbeatUrl": "...", "bucket": "...", "prefix": "sage/",
#     "source": "C:\\Sage\\Sage 100\\MAS90", "awsProfile": "" }
# Secrets: passphrase.dat next to this script (ACL: SYSTEM + Administrators).
param(
    [string]$ConfigPath,
    # Skip the S3 upload. Implies -NoHeartbeat.
    [switch]$NoUpload,
    # Don't ping Better Stack (success or failure).
    [switch]$NoHeartbeat,
    # Keep this run's .gpg in work\ after a successful upload, and skip the
    # startup sweep of older .gpg files in work\. -NoUpload alone already
    # keeps this run's .gpg. The next scheduled run (no -KeepLocal) deletes it.
    [switch]$KeepLocal,
    # Minimum free space on the work volume before starting.
    [int]$MinFreeGB = 40
)
$ErrorActionPreference = 'Stop'
# PS 5.1 can default to Ssl3/Tls only; Better Stack needs TLS 1.2.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$Script:Revision = "10d2098"

. (Join-Path $PSScriptRoot 'sage-mas90-archive-lib.ps1')

$baseDir = $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $baseDir 'config.json' }
$workDir    = Join-Path $baseDir 'work'
$logDir     = Join-Path $baseDir 'logs'
$gpgHome    = Join-Path $baseDir 'gnupg'
$passFile   = Join-Path $baseDir 'passphrase.dat'
$shadowLink = Join-Path $baseDir 'shadow'
# Holds the ID of the live VSS snapshot, so a run killed before finally (task
# time limit, reboot) has its snapshot removed by the next run.
$shadowIdFile = Join-Path $workDir 'shadow.id'
foreach ($d in $workDir, $logDir, $gpgHome) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force $d | Out-Null }
}

$startedAt = Get-Date
$logPath = Join-Path $logDir ('archive-{0}.log' -f $startedAt.ToString('yyyyMMdd-HHmmss'))
function Write-ArcLog([string]$Message) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    # Never throws: a full disk must not stop the /fail report or cleanup.
    try { Add-Content -Path $logPath -Value $line -Encoding Ascii -ErrorAction Stop }
    catch { Write-Host "(log write failed: $($_.Exception.Message))" }
    Write-Host $line
}

function Find-Exe([string[]]$Candidates, [string]$Name) {
    foreach ($c in $Candidates) { if ($c -and (Test-Path $c)) { return $c } }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "$Name not found."
}

function Invoke-Tool {
    # Runs an exe at below-normal priority. The last 40 non-blank lines of its
    # stdout and of its stderr go to the log; the rest is discarded.
    param([string]$Exe, [string]$Arguments, [string]$WorkingDirectory = $baseDir, [string]$What)
    $out = Join-Path $workDir 'tool.out'
    $err = Join-Path $workDir 'tool.err'
    $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -WorkingDirectory $WorkingDirectory `
        -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $p.Handle   # makes ExitCode readable after exit
    try { $p.PriorityClass = 'BelowNormal' }
    catch { Write-ArcLog "Could not set BelowNormal priority for ${What}: $($_.Exception.Message)" }
    $p.WaitForExit()
    foreach ($f in $out, $err) {
        if (Test-Path $f) {
            Get-Content $f | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 40 |
                ForEach-Object { Write-ArcLog "    $_" }
            Remove-Item $f -Force
        }
    }
    if ($p.ExitCode -ne 0) { throw "$What failed with exit code $($p.ExitCode)." }
}

function Get-DecryptedSha256 {
    # Decrypts the .gpg to a stream and hashes it, never writing plaintext.
    param([string]$Gpg, [string]$GpgFile)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Gpg
    $psi.Arguments = ('--homedir "{0}" --batch --quiet --pinentry-mode loopback --passphrase-file "{1}" --decrypt "{2}"' -f $gpgHome, $passFile, $GpgFile)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($p.StandardOutput.BaseStream)) -replace '-', '' }
    finally { $sha.Dispose() }
    $p.WaitForExit()
    $errText = $errTask.Result
    if ($p.ExitCode -ne 0) { throw "gpg decrypt check failed (exit $($p.ExitCode)): $errText" }
    return $hash.ToLowerInvariant()
}

function Invoke-Cmd {
    # Runs a cmd.exe builtin (mklink, rmdir) and throws with its output on a
    # non-zero exit. EAP is relaxed locally so PS 5.1 does not turn the native
    # stderr captured by 2>&1 into a terminating error.
    param([string]$What, [string[]]$CmdArgs)
    $ErrorActionPreference = 'Continue'
    $out = & cmd.exe /c @CmdArgs 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $text = (@($out) | ForEach-Object { "$_" }) -join ' '
        throw "$What failed (exit $code): $text"
    }
}

function Get-S3ObjectHead {
    # Runs aws s3api head-object and returns its JSON as an object. EAP is
    # relaxed locally, as in Invoke-Cmd, so aws's stderr captured by 2>&1
    # reaches the thrown message instead of being lost.
    param([string]$Aws, [string]$Bucket, [string]$Key, [string]$AwsProfile)
    $ErrorActionPreference = 'Continue'
    $awsArgs = @('s3api', 'head-object', '--bucket', $Bucket, '--key', $Key, '--output', 'json', '--region', 'us-east-1')
    if ($AwsProfile) { $awsArgs += @('--profile', $AwsProfile) }
    $out = & $Aws @awsArgs 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $text = (@($out) | ForEach-Object { "$_" }) -join ' '
        throw "aws s3api head-object failed after upload (exit $code): $text"
    }
    $ErrorActionPreference = 'Stop'
    # String lines only: any ErrorRecord (stderr noise on success) is not JSON.
    $json = (@($out) | Where-Object { $_ -is [string] }) -join "`n"
    return ($json | ConvertFrom-Json)
}

function Remove-ShadowLink {
    # Get-Item, not Test-Path: Test-Path is false for a dangling link, which is
    # exactly what a crashed run leaves once its snapshot is gone.
    $item = Get-Item -LiteralPath $shadowLink -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "$shadowLink exists but is not a link; refusing to remove it."
    }
    Invoke-Cmd -What 'rmdir shadow link' -CmdArgs @('rmdir', $shadowLink)   # removes the link only
}

function Remove-LeftoverShadow {
    # Removes the snapshot a killed run recorded in shadow.id, if it is still there.
    if (-not (Test-Path -LiteralPath $shadowIdFile)) { return }
    $oldId = ([string](Get-Content -LiteralPath $shadowIdFile -Raw)).Trim()
    if ($oldId) {
        $old = Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $oldId }
        if ($old) {
            $old | Remove-CimInstance
            Write-ArcLog "Removed leftover VSS snapshot $oldId"
        } else {
            Write-ArcLog "Leftover shadow.id names $oldId, which is already gone"
        }
    }
    Remove-Item -LiteralPath $shadowIdFile -Force
}

$cfg = $null
$shadowId = $null
$plain = $null
$gpg = $null
$mutex = New-Object Threading.Mutex($false, 'Global\AgSageMas90Archive')
$haveMutex = $false
try {
    $haveMutex = $mutex.WaitOne(0)
    if (-not $haveMutex) { throw 'Another archive run is in progress.' }

    Write-ArcLog "sage-mas90-archive revision $Script:Revision starting (NoUpload=$NoUpload KeepLocal=$KeepLocal)"

    # Config first, so a failure in the leftover sweep below can still POST
    # /fail. Its contents are validated after the sweep.
    if (-not (Test-Path $ConfigPath)) { throw "Config not found: $ConfigPath" }
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json

    # Leftovers from a crashed or killed run: the shadow link, then the
    # snapshot, then the work files.
    Remove-ShadowLink
    Remove-LeftoverShadow
    Get-ChildItem $workDir -File -ErrorAction Stop |
        Where-Object { $_.Name -notlike 'verify-*' -and ($_.Name -like '*.7z' -or $_.Name -like '*.7z.tmp' -or ($_.Name -like '*.gpg' -and -not $KeepLocal)) } |
        ForEach-Object { Write-ArcLog "Removing leftover $($_.Name)"; Remove-Item $_.FullName -Force }
    # A verify run killed mid-way (SSH drop) leaves verify-<tag>.pass (the
    # plaintext passphrase), .7z, the extract folder and the .gnupg folder.
    # Only items older than a day, so a verify running right now is untouched.
    $verifyCutoff = (Get-Date).AddDays(-1)
    Get-ChildItem $workDir -Filter 'verify-*' -Force -ErrorAction Stop |
        Where-Object { $_.LastWriteTime -lt $verifyCutoff } |
        ForEach-Object { Write-ArcLog "Removing leftover $($_.Name)"; Remove-Item -LiteralPath $_.FullName -Recurse -Force }

    $source = if ($cfg.source) { [string]$cfg.source } else { 'C:\Sage\Sage 100\MAS90' }
    $bucket = [string]$cfg.bucket
    $prefix = if ($null -ne $cfg.prefix) { [string]$cfg.prefix } else { 'sage/' }
    Assert-SageArchiveSource -Path $source
    if (-not (Test-Path $source)) { throw "Source not found: $source" }
    if (-not $NoUpload -and -not $bucket) { throw 'config.json has no bucket.' }
    if (-not $NoUpload -and -not $NoHeartbeat -and -not $cfg.heartbeatUrl) { throw 'config.json has no heartbeatUrl.' }
    if (-not (Test-Path $passFile)) { throw "Passphrase file missing: $passFile" }
    if ((Get-Item $passFile).Length -lt 16) { throw 'Passphrase file is shorter than 16 bytes.' }
    # The roundtrip check decrypts with this same file, so a CR or LF in it
    # would still pass; reject it here. The bytes never reach the log.
    $passBytes = [IO.File]::ReadAllBytes($passFile)
    $badPass = $false
    foreach ($b in $passBytes) { if ($b -lt 0x20 -or $b -gt 0x7E) { $badPass = $true; break } }
    [Array]::Clear($passBytes, 0, $passBytes.Length)
    $passBytes = $null
    if ($badPass) { throw 'passphrase.dat contains CR, LF or non-printable bytes; re-store it with the installer' }

    $sevenZip = Find-Exe @("$env:ProgramFiles\7-Zip\7z.exe") '7z.exe'
    $gpg      = Find-Exe @("${env:ProgramFiles(x86)}\GnuPG\bin\gpg.exe", "$env:ProgramFiles\GnuPG\bin\gpg.exe") 'gpg.exe'
    $aws      = if ($NoUpload) { $null } else { Find-Exe @("$env:ProgramFiles\Amazon\AWSCLIV2\aws.exe") 'aws.exe' }

    $workDrive = (Get-Item $workDir).PSDrive
    $freeGB = [math]::Round($workDrive.Free / 1GB, 1)
    if ($freeGB -lt $MinFreeGB) { throw "Only $freeGB GB free on $($workDrive.Name):, need $MinFreeGB." }
    Write-ArcLog "Free on $($workDrive.Name): $freeGB GB"

    # 1. Snapshot.
    $volume = Get-SageArchiveVolume -Source $source
    $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $volume; Context = 'ClientAccessible' }
    if ($r.ReturnValue -ne 0) { throw "VSS snapshot of $volume failed (Win32_ShadowCopy.Create returned $($r.ReturnValue))." }
    $shadowId = $r.ShadowID
    Set-Content -LiteralPath $shadowIdFile -Value $shadowId -Encoding Ascii
    $shadow = Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId }
    # A missing snapshot would make the link target "\", the live drive root.
    $device = if ($shadow) { [string]$shadow.DeviceObject } else { '' }
    if ($device -notlike '\\?\GLOBALROOT\Device\HarddiskVolumeShadowCopy*') {
        throw "VSS snapshot $shadowId not found or has an unexpected DeviceObject '$device'."
    }
    Invoke-Cmd -What 'mklink' -CmdArgs @('mklink', '/d', $shadowLink, ($device + '\'))
    $snapSource = Get-ShadowSourcePath -Source $source -ShadowRoot $shadowLink
    if (-not (Test-Path $snapSource)) { throw "Snapshot path not visible: $snapSource" }
    Write-ArcLog "VSS snapshot $shadowId of $volume mounted"

    $files = Get-ChildItem $snapSource -Recurse -File -Force -ErrorAction Stop | Measure-Object Length -Sum
    Write-ArcLog ("Source: {0} files, {1:N2} GB" -f $files.Count, ($files.Sum / 1GB))
    if ($files.Count -lt 1000) { throw "Only $($files.Count) files under $source; refusing to archive a near-empty tree." }

    # 2. Compress, from the snapshot's parent so entries are MAS90\...
    $name   = New-SageArchiveName -When $startedAt
    $cipher = Join-Path $workDir $name
    $plain  = $cipher -replace '\.gpg$', ''
    $parent = Split-Path $snapSource -Parent
    $leaf   = Split-Path $snapSource -Leaf
    Write-ArcLog "7z a $name"
    Invoke-Tool -Exe $sevenZip -Arguments ('a -t7z -mx=5 -mmt=4 -bd -bb0 "{0}" "{1}"' -f $plain, $leaf) -WorkingDirectory $parent -What '7z a'

    # Done with the snapshot.
    Remove-ShadowLink
    Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId } | Remove-CimInstance
    Write-ArcLog "VSS snapshot $shadowId removed"
    $shadowId = $null
    Remove-Item -LiteralPath $shadowIdFile -Force -ErrorAction SilentlyContinue

    Write-ArcLog '7z t'
    Invoke-Tool -Exe $sevenZip -Arguments ('t -bd -bb0 "{0}"' -f $plain) -What '7z t'
    $plainHash = (Get-FileHash $plain -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-ArcLog ("7z size {0:N0} bytes, sha256 {1}" -f (Get-Item $plain).Length, $plainHash)

    # 3. Encrypt, then prove it decrypts back to the same bytes.
    Write-ArcLog 'gpg --symmetric AES256'
    Invoke-Tool -Exe $gpg -What 'gpg encrypt' -Arguments ('--homedir "{0}" --batch --yes --pinentry-mode loopback --passphrase-file "{1}" --symmetric --cipher-algo AES256 --compress-algo none --output "{2}" "{3}"' -f $gpgHome, $passFile, $cipher, $plain)
    $roundtrip = Get-DecryptedSha256 -Gpg $gpg -GpgFile $cipher
    if ($roundtrip -ne $plainHash) { throw "gpg roundtrip hash mismatch ($roundtrip vs $plainHash)." }
    Write-ArcLog 'gpg roundtrip OK'
    Remove-Item $plain -Force
    $plain = $null

    $size = (Get-Item $cipher).Length
    $cipherHash = (Get-FileHash $cipher -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-ArcLog ("Encrypted {0:N0} bytes, sha256 {1}" -f $size, $cipherHash)

    # 4. Upload.
    if ($NoUpload) {
        Write-ArcLog "NoUpload: kept $cipher"
    } else {
        $key = Join-S3Key -Prefix $prefix -Name $name
        $profileArgs = if ($cfg.awsProfile) { ' --profile "{0}"' -f $cfg.awsProfile } else { '' }
        Write-ArcLog "Uploading s3://$bucket/$key"
        Invoke-Tool -Exe $aws -What 'aws s3 cp' -Arguments ('s3 cp "{0}" "s3://{1}/{2}" --storage-class GLACIER_IR --sse AES256 --only-show-errors --no-progress --metadata "sha256={3},files={4},plain-sha256={5}" --region us-east-1{6}' -f $cipher, $bucket, $key, $cipherHash, $files.Count, $plainHash, $profileArgs)
        $head = Get-S3ObjectHead -Aws $aws -Bucket $bucket -Key $key -AwsProfile ([string]$cfg.awsProfile)
        $remote = [int64]$head.ContentLength
        if ($remote -ne $size) { throw "Uploaded size $remote does not match local $size." }
        $remoteSha = ''
        if ($head.Metadata -and $head.Metadata.sha256) { $remoteSha = ([string]$head.Metadata.sha256).ToLowerInvariant() }
        # Checks the stored metadata echoes what we sent, not the object bytes.
        if ($remoteSha -ne $cipherHash) { throw "Uploaded sha256 metadata '$remoteSha' does not match local $cipherHash." }
        Write-ArcLog "Uploaded and checked (size, sha256 metadata): s3://$bucket/$key ($size bytes)"
        if (-not $KeepLocal) { Remove-Item $cipher -Force; Write-ArcLog 'Removed local .gpg' }
    }

    # 5. Heartbeat.
    if (-not $NoUpload -and -not $NoHeartbeat -and $cfg.heartbeatUrl) {
        try { Invoke-RestMethod -Uri $cfg.heartbeatUrl -TimeoutSec 30 | Out-Null; Write-ArcLog 'Heartbeat sent' }
        catch { Write-ArcLog "WARNING: Heartbeat ping failed: $($_.Exception.Message)" }
    }
    Write-ArcLog ('Done in {0:N0} min' -f ((Get-Date) - $startedAt).TotalMinutes)
}
catch {
    $failure = $_
    $msg = $failure.Exception.Message
    if (-not $msg) { $msg = $failure.Exception.GetType().FullName }
    # Report first: nothing below may stop /fail from going out.
    $hbNote = $null
    if (-not $NoUpload -and -not $NoHeartbeat -and $cfg -and $cfg.heartbeatUrl) {
        try {
            Invoke-RestMethod -Uri ($cfg.heartbeatUrl.TrimEnd('/') + '/fail') -Method Post -TimeoutSec 30 `
                -Body (Format-HeartbeatFailBody -Message $msg) -ContentType 'text/plain' | Out-Null
            $hbNote = 'Failure reported to heartbeat'
        } catch { $hbNote = "WARNING: Heartbeat fail ping failed: $($_.Exception.Message)" }
    }
    Write-ArcLog "FAILED: $msg"
    Write-ArcLog "  at: $($failure.ScriptStackTrace)"
    if ($hbNote) { Write-ArcLog $hbNote }
    exit 1
}
finally {
    # Only the run holding the mutex owns the link and the snapshot; a run that
    # lost the race must not tear down the one in progress.
    if ($haveMutex) {
        try { Remove-ShadowLink }
        catch { Write-ArcLog "WARNING: cleanup failed: shadow link ${shadowLink}: $($_.Exception.Message)" }
    }
    if ($shadowId) {
        try {
            Get-CimInstance Win32_ShadowCopy | Where-Object { $_.ID -eq $shadowId } | Remove-CimInstance -ErrorAction Stop
            Remove-Item -LiteralPath $shadowIdFile -Force -ErrorAction Stop
        } catch { Write-ArcLog "WARNING: cleanup failed: VSS snapshot ${shadowId}: $($_.Exception.Message)" }
    }
    # Stop the gpg-agent this run started for its homedir.
    if ($gpg) {
        $gpgconf = Join-Path (Split-Path $gpg -Parent) 'gpgconf.exe'
        if (Test-Path $gpgconf) {
            try { & { $ErrorActionPreference = 'Continue'; & $gpgconf --homedir $gpgHome --kill gpg-agent 2>&1 | Out-Null } }
            catch { Write-ArcLog "WARNING: cleanup failed: gpg-agent: $($_.Exception.Message)" }
        }
    }
    if ($plain -and (Test-Path $plain)) {
        try { Remove-Item $plain -Force -ErrorAction Stop }
        catch { Write-ArcLog "WARNING: cleanup failed: plaintext archive ${plain}: $($_.Exception.Message)" }
    }
    $stale = Get-StaleLogs -Files @(Get-ChildItem $logDir -Filter 'archive-*.log' -ErrorAction SilentlyContinue) -Keep 24
    $stale | ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
    if ($haveMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
