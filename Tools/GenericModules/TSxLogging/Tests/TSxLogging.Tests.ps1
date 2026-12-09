BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\TSxLogging.psd1') -Force
}

Describe 'TSxLogging' {
    BeforeEach {
        $log = Join-Path $TestDrive ("logs\{0}\[tool].log" -f [guid]::NewGuid())
    }

    It 'creates a log and appends formatted UTF-8 entries with levels and multiline messages' {
        Start-TSxLog -FilePath $log
        $text = 'Swedish: ' + [char]0x00e5 + [char]0x00e4 + [char]0x00f6
        Write-TSxLog -Message "$text`nsecond line"
        Write-TSxLog -Message 'Problem' -Level ERROR
        $lines = @(Get-TSxLog -FilePath $log)
        $lines.Count | Should -Be 3
        $lines[0] | Should -Match ('^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[INFO\] ' + $text + '$')
        $lines[1] | Should -Match '^\[.*\] \[INFO\] second line$'
        $lines[2] | Should -Match '^\[.*\] \[ERROR\] Problem$'
        @(Get-TSxLog -FilePath $log -Tail 1).Count | Should -Be 1
    }

    It 'uses an explicit path even after another log was started' {
        $other = Join-Path $TestDrive ("{0}.log" -f [guid]::NewGuid())
        Start-TSxLog -FilePath $other
        Write-TSxLog -LogFilePath $log -Message 'Explicit'
        (Get-TSxLog -FilePath $log) | Should -Match 'Explicit$'
        @(Get-TSxLog -FilePath $other).Count | Should -Be 0
    }

    It 'preserves logs during WhatIf for clear and removal' {
        Write-TSxLog -LogFilePath $log -Message 'Keep'
        Clear-TSxLog -FilePath $log -WhatIf
        Remove-TSxLog -FilePath $log -WhatIf
        (Get-TSxLog -FilePath $log) | Should -Match 'Keep$'
        Clear-TSxLog -FilePath $log -Confirm:$false
        @(Get-TSxLog -FilePath $log).Count | Should -Be 0
        Remove-TSxLog -FilePath $log -Confirm:$false
        Test-Path -LiteralPath $log | Should -BeFalse
    }

    It 'logs during WhatIf without clearing an existing log' {
        Write-TSxLog -LogFilePath $log -Message 'Before'
        Start-TSxLog -FilePath $log -Force -WhatIf
        Write-TSxLog -Message 'After'
        @(Get-TSxLog -FilePath $log).Count | Should -Be 2
    }

    It 'clears an existing log when explicitly started with Force' {
        Write-TSxLog -LogFilePath $log -Message 'Before'
        Start-TSxLog -FilePath $log -Force -Confirm:$false
        Write-TSxLog -Message 'After'
        $lines = @(Get-TSxLog -FilePath $log)
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match 'After$'
    }

    It 'reports a missing log when reading' {
        { Get-TSxLog -FilePath $log } | Should -Throw
    }

    It 'resolves relative paths from the PowerShell location' {
        Push-Location $TestDrive
        try {
            $relative = '{0}.log' -f [guid]::NewGuid()
            Start-TSxLog -FilePath $relative
            Write-TSxLog -Message 'Relative'
            (Get-TSxLog -FilePath $relative) | Should -Match 'Relative$'
        }
        finally {
            Pop-Location
        }
    }

    It 'writes verbose messages to the verbose stream without polluting output' {
        $result = @(Write-TSxLog -LogFilePath $log -Message 'Details' -WriteVerbose -Verbose 4>&1)
        $result.Count | Should -Be 1
        $result[0] | Should -BeOfType ([System.Management.Automation.VerboseRecord])
        $result[0].Message | Should -Match '\[INFO\] Details$'
    }
}
