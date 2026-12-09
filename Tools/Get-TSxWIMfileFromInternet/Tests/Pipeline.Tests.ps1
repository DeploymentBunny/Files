BeforeAll {
    $scriptPath = Join-Path $PSScriptRoot '..\Convert-TSxESDtoWIM.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
    $function = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Resolve-EsdSourcePath'
    }, $true)
    . ([scriptblock]::Create($function.Extent.Text))

    $downloadPath = Join-Path $PSScriptRoot '..\Invoke-TSxESDDownload.ps1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($downloadPath, [ref]$tokens, [ref]$errors)
    $function = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Save-EsdFile'
    }, $true)
    . ([scriptblock]::Create($function.Extent.Text))
    $script:LogFilePath = Join-Path $TestDrive 'test.log'

    $loggingPath = (Resolve-Path (Join-Path $PSScriptRoot '..\Modules\TSxLogging\TSxLogging.psd1')).Path
    $downloadSource = Get-Content -LiteralPath $downloadPath -Raw
    $downloadSource = $downloadSource.Replace('#requires -RunAsAdministrator', '')
    $downloadSource = $downloadSource.Replace("Import-Module -Name (Join-Path `$PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop", "Import-Module -Name '$loggingPath' -ErrorAction Stop")
    $testDownloadScript = Join-Path $TestDrive 'Invoke-TSxESDDownload.ps1'
    Set-Content -LiteralPath $testDownloadScript -Value $downloadSource -Encoding UTF8
}

Describe 'ESD pipeline input' {
    It 'accepts a path or a download result' {
        Resolve-EsdSourcePath -InputObject 'D:\Images\install.esd' | Should -Be 'D:\Images\install.esd'
        Resolve-EsdSourcePath -InputObject ([pscustomobject]@{ DownloadedPath = 'D:\Images\install.esd'; Path = 'D:\Images\install.esd' }) |
            Should -Be 'D:\Images\install.esd'
    }

    It 'does not return a file path for a simulated download' {
        function Write-TSxLog { param($Message, $Level, $LogFilePath, [switch]$WriteVerbose) }
        Mock Invoke-WebRequest { throw 'Offline test' }
        $path = Join-Path $TestDrive 'install.esd'
        $result = Save-EsdFile -Url 'https://example.invalid/install.esd' -DestinationPath $path -WhatIf
        $result | Should -BeNullOrEmpty
        Test-Path -LiteralPath $path | Should -BeFalse
    }

    It 'writes formatted logs while simulating the standalone downloader' {
        $previousTemp = $env:TEMP
        try {
            $env:TEMP = $TestDrive
            $outputPath = Join-Path $TestDrive 'missing-download-directory'
            $result = & $testDownloadScript -Url 'https://example.invalid/install.esd' -OutputPath $outputPath -WhatIf -NoProgress
            $result | Should -BeNullOrEmpty
            Test-Path -LiteralPath $outputPath | Should -BeFalse
            $log = Join-Path $TestDrive 'Get-TSxWIMfileFromInternet\Invoke-TSxESDDownload.log'
            $lines = @(Get-Content -LiteralPath $log -Encoding UTF8)
            $lines.Count | Should -BeGreaterThan 0
            foreach ($line in $lines) {
                $line | Should -Match '^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[(INFO|WARN|ERROR)\] '
            }
        }
        finally {
            $env:TEMP = $previousTemp
        }
    }
}
