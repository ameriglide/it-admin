# Sage 100: monthly MAS90 archive

_last verified: 2026-12-03 (AG-1602)_

The Sage server writes a monthly, gpg-encrypted 7-Zip archive of the **live**
MAS90 tree (`C:\Sage\Sage 100\MAS90`, about 63 GB, 68k files as of Dec 2026)
to the archival S3 bucket under `sage/`. When it succeeds it beats the
Better Stack heartbeat "Sage MAS90 archival". These failures send nothing
and show up only as a missed heartbeat:

- the scripts are missing, or the folders under the script directory can't
  be created;
- another run holds the lock;
- `config.json` is missing or unreadable;
- `config.json` has no `heartbeatUrl`, so there is nowhere to report to;
- a run is killed by the 12h limit or a reboot;
- the success ping itself fails, which is only logged;
- the `/fail` POST itself fails, which is only logged.

Every other failure tries to POST the heartbeat's `/fail` URL with the error. That
includes the leftover sweep at the start of a run and a bad
`passphrase.dat`. The bucket name, heartbeat URL and host details are in
mem0 (`app_id=it-admin`), not here.

This replaces the `SageArchive` task on the TierPoint sage-server. After the
Aug 29, 2026 cutover that task kept archiving sage-server's frozen copy, so
the Sep, Oct and Nov 2026 objects are the old server's data, not live data.
sage-server was decommissioned on 2026-12-02, so its task no longer runs or
writes to `sage/`.

## What runs

| Piece | Where |
| --- | --- |
| Task `AG Sage MAS90 Archive` | SYSTEM, 15th of each month, 20:00 local (Eastern), below-normal priority, 12h limit, runs late if missed |
| Scripts | `C:\ProgramData\ag-admin\sage-archive\` (`sage-mas90-archive.ps1`, `-lib`, `-verify`) |
| Config | `config.json` there (bucket, prefix, source, heartbeat URL, optional AWS profile) |
| Passphrase | `passphrase.dat` there, with no trailing newline. The folder is locked to SYSTEM and Administrators |
| Logs | `logs\archive-<local time>.log`, newest 24 kept |
| Tools | 7-Zip (`C:\Program Files\7-Zip`), Gpg4win's gpg, AWS CLI v2. All were already installed |

The run, in order:

1. It creates a VSS snapshot of `C:` and archives from the snapshot. That
   gives one point in time even with users and the sage-gql sync writing.
2. `7z a` (LZMA2, `-mx=5`, 4 threads), then `7z t`.
3. `gpg --symmetric --cipher-algo AES256`. It then decrypts the result to
   a stream and compares the hash with the `.7z`. The plaintext `.7z` is
   deleted straight after.
4. `aws s3 cp` with `GLACIER_IR` storage. The object's metadata records
   `sha256` (of the `.gpg`), `plain-sha256` (of the `.7z`) and `files`
   (the source file count). The script then runs `head-object` and checks
   the uploaded size and the `sha256` metadata. The metadata check only
   proves the metadata was stored; it is not a hash of the stored bytes.
   Content integrity comes from the size check and the AWS CLI's transfer
   checksums.
5. The heartbeat.

It refuses any source under `C:\sage-migrate` (the Aug 28 migration copy has
the same folder layout) and any tree with fewer than 1,000 files.

## S3 write access

The Sage server has its own instance profile, `sage-host-role` (since
2026-12-03). Before that it shared `sage-ssm-role` with sage-portal. The
role holds:

- `AmazonSSMManagedInstanceCore`
- `AWSEC2VssSnapshotPolicy`, for the VSS-consistent AWS Backup snapshots below
- the inline policy `sage-archive-write`: `s3:PutObject` and `s3:GetObject`
  on `arn:aws:s3:::<bucket>/sage/*` only

The script uses the default credential chain, so no key sits on the box.
Don't add S3 rights to `sage-ssm-role`, which sage-portal still uses. Don't
use the old migration IAM user's access key, which is what sage-server used:
it is over-privileged. The details are in mem0 (`app_id=it-admin`).

The bucket has Object Lock (GOVERNANCE, 1 year) and versioning, so the
uploader cannot destroy past archives even if its credential leaks.

## Install or update

Copy the four scripts over (`scp -O`; see mem0 on Windows scp). Then run
the installer from an elevated session on the server:

```powershell
cd C:\Temp
.\install-sage-mas90-archive.ps1 -HeartbeatUrl <url> -Bucket <bucket>
```

Store the passphrase straight from 1Password, from a Mac:

```bash
op read "op://IT/Sage archive passphrase sage-server/password" |
  ssh <sage-host> 'powershell -NoProfile -File C:\Temp\install-sage-mas90-archive.ps1 -PassphraseFromStdin'
```

This runs the installer from `C:\Temp`, and the installer copies the three
archive scripts before it stores the passphrase. So the three scripts must
still be beside it in `C:\Temp`; if they are gone, the run fails before the
passphrase is written. Copy them back first. The runner refuses a
`passphrase.dat` that contains CR, LF or any other non-printable byte.

The installer reports only the byte count, which you can compare with the
length of the 1Password item. That does not prove the content matches. The
runner's own decrypt check uses the passphrase stored on the box, so it can't
catch a wrong one either. After storing or replacing the passphrase, do a
manual run (below), then verify the result with the passphrase from 1Password
(see "Restore and verify"). That is the only check that the box's copy
matches 1Password.

If you re-run it without parameters, it keeps
the existing config and passphrase. `-Day` and `-At` are not stored, though:
each run re-registers the task at the schedule you pass, or the default (the
15th at 20:00) if you pass none. `-Uninstall` removes the task and the
scripts but leaves the config, passphrase and logs.

## Run it by hand

The task's load is mostly 4 of 8 cores for 2 to 3 hours, at below-normal
priority. Run it after hours. The local test below needs an elevated
session, both for VSS and because the folder is limited to SYSTEM and
Administrators.

```powershell
Start-ScheduledTask 'AG Sage MAS90 Archive'                # full run as SYSTEM
# or a local test: no upload, no heartbeat, keeps the .gpg in work\
powershell -File C:\ProgramData\ag-admin\sage-archive\sage-mas90-archive.ps1 -NoUpload -KeepLocal
```

## Restore and verify

`sage-mas90-archive-verify.ps1` decrypts one archive with a passphrase you
give it and runs a full `7z t`, which decompresses and CRC-checks every
file. It also compares the file count and extracts one sample file, then
deletes all plaintext. Pipe the passphrase from 1Password. That proves the
1Password copy opens the archive, not only the copy on the box.

First download the object on the server. The host role has `s3:GetObject` on
`sage/`. Use a folder outside `work\`: each run starts by deleting leftover
`.7z` and `.gpg` files in `work\`, and `verify-*` items there older than a
day. Read `-ExpectedFiles` from the
object's `files` metadata; without it the script prints "File count NOT
checked" and skips that check.

```powershell
aws s3api head-object --bucket <bucket> --key sage/<object> --query Metadata
aws s3 cp s3://<bucket>/sage/<object> C:\Temp\verify\<object>
```

Then run the verify script against the download:

```bash
op read "op://IT/Sage archive passphrase sage-server/password" |
  ssh <sage-host> 'powershell -NoProfile -File C:\ProgramData\ag-admin\sage-archive\sage-mas90-archive-verify.ps1 -ArchivePath C:\Temp\verify\<object> -PassphraseFromStdin -ExpectedFiles <files metadata>'
```

Delete `C:\Temp\verify\<object>` afterwards.

To restore by hand anywhere: download the object (Glacier IR reads are
immediate). Then `gpg --decrypt` it with the passphrase and `7z x` it. Objects
from before 2026-06-16 need the passphrase plus a trailing CR (see the
1Password item's notes); use `-AppendCR` with the verify script.

## EBS snapshots (AWS Backup)

The monthly archive is the long-term copy of the Sage data. It gives a
restore point at most 31 days old and covers nothing else on the box (the
Sage install, the sage-gql stack, user profiles). AWS Backup covers the
whole instance. It was set up 2026-12-03:

| Piece | Value |
| --- | --- |
| Plan | `sage-host`: rule `daily-14d` at 02:00 America/New_York, kept 14 days; rule `monthly-12mo` on the 1st at 02:00, kept 365 days |
| Windows VSS | Enabled in the plan's advanced settings. Needs the `AwsVssComponents` package on the instance (installed via SSM `AWS-ConfigureAWSPackage`) and `AWSEC2VssSnapshotPolicy` on `sage-host-role` |
| Selection | The Sage server instance, by ARN |
| Vault | `sage-host-vault`, Vault Lock in governance mode (min 7, max 400 days) |
| Service role | `sage-backup-service-role` (the `AWSBackupServiceRolePolicyForBackup` and `...ForRestores` managed policies). The account had no AWS Backup default role |

Cost: the volume is 400 GB gp3 with about 230 GB used. The first snapshot
is about 230 GB at $0.05/GB-month, about $11.50. The daily incrementals
should add a few dollars a month.

To restore, open the vault in the AWS Backup console, choose the recovery
point, then Restore. That creates a new instance; the running one is left
alone. Before switching over, attach the `sage-host-role` instance profile
to the new instance and check the Tailscale and Sage licensing state.
