# Sage 100: monthly MAS90 archive

_last verified: 2026-12-03 (AG-1602)_

The Sage server writes a monthly, gpg-encrypted 7-Zip archive of the **live**
MAS90 tree (`C:\Sage\Sage 100\MAS90`, about 63 GB, 68k files as of Dec 2026)
to the archival S3 bucket under `sage/`. When it succeeds it beats the
Better Stack heartbeat "Sage MAS90 archival". If any step fails it POSTs the
heartbeat's `/fail` URL with the error. The bucket name, heartbeat URL and
host details are in mem0 (`app_id=it-admin`), not here.

This replaces the `SageArchive` task on the TierPoint sage-server. After the
Aug 29, 2026 cutover that task kept archiving sage-server's frozen copy, so
the Sep, Oct and Nov 2026 objects are the old server's data, not live data.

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
   (the source file count). The script then checks the uploaded size.
5. The heartbeat.

It refuses any source under `C:\sage-migrate` (the Aug 28 migration copy has
the same folder layout) and any tree with fewer than 1,000 files.

## Prerequisite: S3 write access

The instance role (`sage-ssm-role`) has only `AmazonSSMManagedInstanceCore`,
so **the box cannot upload until it is given write access.** sage-portal
uses the same role, so don't add S3 rights to that role. The options, best
first:

1. **A dedicated instance profile for the Sage server.** It gets
   `AmazonSSMManagedInstanceCore`, plus `s3:PutObject` and `s3:GetObject` on
   `arn:aws:s3:::<bucket>/sage/*` only. Swap the instance onto it, which
   takes no reboot. No long-lived key sits on the box, and sage-portal is
   left unchanged.
2. A dedicated IAM user with the same two actions. Its key goes in a named
   AWS CLI profile for SYSTEM; pass it with `-AwsProfile`. This leaves a
   long-lived key on a multi-user RDS host.
3. Not this: the `sage-migration` user's key, which is what sage-server
   used. That user also has IAMFullAccess, EC2FullAccess and SSMFullAccess.

The bucket has Object Lock (GOVERNANCE, 1 year) and versioning, so the
uploader cannot destroy past archives even if its credential leaks.

## Install or update

Copy the four scripts over (`scp -O`; see mem0 on Windows scp). Then run
them from an elevated session on the server:

```powershell
cd C:\Temp
.\install-sage-mas90-archive.ps1 -HeartbeatUrl <url> -Bucket <bucket>
```

Store the passphrase straight from 1Password, from a Mac:

```bash
op read "op://IT/Sage archive passphrase sage-server/password" --no-newline |
  ssh <sage-host> 'powershell -NoProfile -File C:\Temp\install-sage-mas90-archive.ps1 -PassphraseFromStdin'
```

The installer reports only the byte count (48). If you re-run it without
parameters, it keeps the existing config and passphrase. `-Uninstall`
removes the task and the scripts but leaves the config, passphrase and logs.

## Run it by hand

The task's load is mostly 4 of 8 cores for 2 to 3 hours, at below-normal
priority. Run it after hours.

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

```bash
op read "op://IT/Sage archive passphrase sage-server/password" --no-newline |
  ssh <sage-host> 'powershell -NoProfile -File C:\ProgramData\ag-admin\sage-archive\sage-mas90-archive-verify.ps1 -ArchivePath <path.7z.gpg> -PassphraseFromStdin -ExpectedFiles <files metadata>'
```

To restore by hand anywhere: download the object (Glacier IR reads are
immediate). Then `gpg --decrypt` it with the passphrase and `7z x` it. Objects
from before 2026-06-16 need the passphrase plus a trailing CR (see the
1Password item's notes); use `-AppendCR` with the verify script.

## Recommendation: EBS snapshots (not set up)

The monthly archive is the long-term copy. It gives a restore point at most
31 days old and does nothing for the rest of the box (Sage install, the
sage-gql stack, user profiles). As of 2026-12-03, the server has no AWS
Backup plan and no DLM policy. Its only snapshots are two AMIs, from
2026-09-04 and 2026-09-21.

Recommended: an **AWS Backup plan** for the Sage server's instance, with
**Windows VSS enabled** so the snapshots are application-consistent:

- Daily at 02:00 Eastern, kept 14 days. Monthly, kept 12 months.
- A dedicated backup vault with a Vault Lock (governance), matching the
  archive bucket's Object Lock posture.
- VSS needs the `AwsVssComponents` package on the instance (installable
  through SSM `AWS-ConfigureAWSPackage`). It also needs the instance role
  to allow the VSS snapshot actions (`AWSEC2VssSnapshotPolicy`).
- Cost: the volume is 400 GB gp3 with about 230 GB used. The first
  snapshot is about 230 GB at $0.05/GB-month, about $11.50. Daily
  incrementals for a Sage server of this size should add a few dollars a
  month.

A DLM policy with VSS pre/post scripts would work too. AWS Backup is
preferred because one console covers restore testing, vault lock and
reporting.
