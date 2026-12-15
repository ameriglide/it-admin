BeforeAll {
    if (-not $env:LOCALAPPDATA) { $env:LOCALAPPDATA = [System.IO.Path]::GetTempPath() }
    . "$PSScriptRoot/../scripts/sage-default-printer-guard.ps1"
}

Describe 'Test-ReplaceableDefault' {
    It 'replaces an empty default' {
        Test-ReplaceableDefault '' '' | Should -BeTrue
    }
    It 'replaces the Paperless driver the spooler falls back to' {
        Test-ReplaceableDefault 'Sage 100 Paperless Office Driver Version 650' '' | Should -BeTrue
    }
    It 'replaces the Guacamole PDF printer the guard set itself' {
        Test-ReplaceableDefault 'Guacamole PDF (redirected 316)' 'Guacamole PDF (redirected 316)' | Should -BeTrue
    }
    It 'leaves a Guacamole PDF printer the user picked' {
        Test-ReplaceableDefault 'Guacamole PDF (redirected 316)' '' | Should -BeFalse
    }
    It 'leaves a Guacamole PDF printer from a different session than the recorded fallback' {
        Test-ReplaceableDefault 'Guacamole PDF (redirected 320)' 'Guacamole PDF (redirected 316)' | Should -BeFalse
    }
    It 'leaves any other printer the user chose' {
        Test-ReplaceableDefault 'Microsoft Print to PDF' 'Guacamole PDF (redirected 316)' | Should -BeFalse
    }
}

Describe 'Select-GuacamolePrinter' {
    It 'picks the printer for this session' {
        $names = @('Microsoft Print to PDF', 'Guacamole PDF (redirected 293)', 'Guacamole PDF (redirected 316)')
        Select-GuacamolePrinter $names 316 | Should -Be 'Guacamole PDF (redirected 316)'
    }
    It 'falls back to any Guacamole PDF printer when the session id does not match' {
        $names = @('Sage 100 Paperless Office Driver Version 650', 'Guacamole PDF (redirected 293)')
        Select-GuacamolePrinter $names 316 | Should -Be 'Guacamole PDF (redirected 293)'
    }
    It 'returns empty when the session has no Guacamole PDF printer' {
        $names = @('Microsoft Print to PDF', 'Sage 100 Paperless Office Driver Version 650')
        Select-GuacamolePrinter $names 316 | Should -Be ''
    }
    It 'does not match a printer that only mentions Guacamole' {
        Select-GuacamolePrinter @('Guacamole PDF') 316 | Should -Be ''
    }
}
