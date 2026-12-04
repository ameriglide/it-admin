BeforeAll {
    . "$PSScriptRoot/../scripts/sage-mas90-archive-lib.ps1"
}

Describe 'New-SageArchiveName' {
    It 'uses the UTC stamp shape of the existing series' {
        $when = [datetime]::new(2026, 12, 16, 1, 0, 5, [DateTimeKind]::Utc)
        New-SageArchiveName -When $when | Should -Be 'sage-MAS90-20261216T010005Z.7z.gpg'
    }
    It 'uses a 24-hour clock for afternoon and evening times' {
        $when = [datetime]::new(2026, 12, 16, 23, 4, 5, [DateTimeKind]::Utc)
        New-SageArchiveName -When $when | Should -Be 'sage-MAS90-20261216T230405Z.7z.gpg'
    }
    It 'converts a local-kind time to UTC' {
        $when = [datetime]::new(2026, 12, 16, 1, 0, 5, [DateTimeKind]::Utc)
        New-SageArchiveName -When $when.ToLocalTime() | Should -Be 'sage-MAS90-20261216T010005Z.7z.gpg'
    }
}

Describe 'Join-S3Key' {
    It 'joins with exactly one slash' {
        Join-S3Key -Prefix 'sage/' -Name 'a.gpg' | Should -Be 'sage/a.gpg'
        Join-S3Key -Prefix '/sage' -Name 'a.gpg' | Should -Be 'sage/a.gpg'
    }
    It 'returns the bare name for an empty prefix' {
        Join-S3Key -Prefix '' -Name 'a.gpg' | Should -Be 'a.gpg'
    }
    It 'returns the bare name for a slash-only prefix' {
        Join-S3Key -Prefix '/' -Name 'a.gpg' | Should -Be 'a.gpg'
    }
}

Describe 'Assert-SageArchiveSource' {
    It 'accepts the live tree' {
        { Assert-SageArchiveSource -Path 'C:\Sage\Sage 100\MAS90' } | Should -Not -Throw
        { Assert-SageArchiveSource -Path 'C:\Sage\Sage 100\MAS90\' } | Should -Not -Throw
    }
    It 'refuses the migration copy' {
        { Assert-SageArchiveSource -Path 'C:\sage-migrate\extract\MAS90' } | Should -Throw '*migration copy*'
    }
    It 'refuses the migration copy on another drive in uppercase' {
        { Assert-SageArchiveSource -Path 'D:\SAGE-MIGRATE\extract\MAS90' } | Should -Throw '*migration copy*'
    }
    It 'refuses a path that is not a MAS90 root' {
        { Assert-SageArchiveSource -Path 'C:\Sage\Sage 100\MAS90\MAS_System' } | Should -Throw '*expected a path ending in \MAS90.*'
    }
    It 'refuses a near-miss folder name ending in MAS90' {
        { Assert-SageArchiveSource -Path 'C:\Sage\XMAS90' } | Should -Throw '*expected a path ending in \MAS90.*'
    }
    It 'refuses a MAS90 folder with a suffix' {
        { Assert-SageArchiveSource -Path 'C:\Sage\MAS90.bak' } | Should -Throw '*expected a path ending in \MAS90.*'
    }
    It 'refuses a UNC path' {
        { Assert-SageArchiveSource -Path '\\srv\share\MAS90' } | Should -Throw '*expected an absolute local path*'
    }
    It 'refuses a relative path' {
        { Assert-SageArchiveSource -Path 'Sage\MAS90' } | Should -Throw '*absolute*'
    }
}

Describe 'Get-ShadowSourcePath' {
    It 'maps the live path under the snapshot link' {
        $p = Get-ShadowSourcePath -Source 'C:\Sage\Sage 100\MAS90' -ShadowRoot 'C:\ProgramData\ag-admin\sage-archive\shadow'
        $p | Should -Be 'C:\ProgramData\ag-admin\sage-archive\shadow\Sage\Sage 100\MAS90'
    }
}

Describe 'Get-SageArchiveVolume' {
    It 'returns the drive root' {
        Get-SageArchiveVolume -Source 'c:\Sage\Sage 100\MAS90' | Should -Be 'C:\'
    }
    It 'throws without a drive letter' {
        { Get-SageArchiveVolume -Source '\\srv\share\MAS90' } | Should -Throw
    }
}

Describe 'Get-StaleLogs' {
    It 'returns nothing when under the limit' {
        $f = 1..3 | ForEach-Object { [pscustomobject]@{ Name = "l$_"; LastWriteTime = (Get-Date).AddDays(-$_) } }
        @(Get-StaleLogs -Files $f -Keep 5).Count | Should -Be 0
    }
    It 'returns the oldest beyond the limit' {
        $f = 1..5 | ForEach-Object { [pscustomobject]@{ Name = "l$_"; LastWriteTime = (Get-Date).AddDays(-$_) } }
        (Get-StaleLogs -Files $f -Keep 3).Name | Should -Be @('l4', 'l5')
    }
    It 'returns the oldest when the input is oldest-first' {
        # Production input is an alphabetical listing of timestamped names,
        # which is oldest-first; the sort must still pick the oldest as stale.
        $f = 5..1 | ForEach-Object { [pscustomobject]@{ Name = "l$_"; LastWriteTime = (Get-Date).AddDays(-$_) } }
        $f[0].Name | Should -Be 'l5'
        (Get-StaleLogs -Files $f -Keep 3).Name | Should -Be @('l4', 'l5')
    }
    It 'returns nothing when exactly at the limit' {
        $f = 1..3 | ForEach-Object { [pscustomobject]@{ Name = "l$_"; LastWriteTime = (Get-Date).AddDays(-$_) } }
        @(Get-StaleLogs -Files $f -Keep 3).Count | Should -Be 0
    }
    It 'returns nothing for an empty list' {
        @(Get-StaleLogs -Files @() -Keep 24).Count | Should -Be 0
    }
}

Describe 'Format-HeartbeatFailBody' {
    It 'flattens whitespace and names the host' {
        Format-HeartbeatFailBody -Message "a`r`n  b" -Computer 'HOST' | Should -Be 'sage-mas90-archive on HOST: a b'
    }
    It 'truncates long messages' {
        (Format-HeartbeatFailBody -Message ('x' * 2000) -Computer 'H').Length | Should -BeLessThan 1000
    }
    It 'marks a truncated message' {
        Format-HeartbeatFailBody -Message ('x' * 2000) -Computer 'H' | Should -BeLike '* `[truncated`]'
    }
    It 'accepts an empty message' {
        { Format-HeartbeatFailBody -Message '' -Computer 'H' } | Should -Not -Throw
        Format-HeartbeatFailBody -Message '' -Computer 'H' | Should -BeLike '*(no message)*'
    }
    It 'leaves a message under the limit unchanged' {
        $msg = 'y' * 900
        Format-HeartbeatFailBody -Message $msg -Computer 'H' | Should -Be "sage-mas90-archive on H: $msg"
    }
}
