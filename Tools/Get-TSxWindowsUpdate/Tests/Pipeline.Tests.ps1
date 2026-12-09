BeforeAll {
    $sourcePath = Join-Path $PSScriptRoot '..\Add-TSxUpdatesToImage.ps1'
    $modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..\Modules\TSxWindowsUpdateUtility\TSxWindowsUpdateUtility.psd1')).Path
    $loggingPath = (Resolve-Path (Join-Path $PSScriptRoot '..\Modules\TSxLogging\TSxLogging.psd1')).Path
    $source = Get-Content -LiteralPath $sourcePath -Raw
    $source = $source.Replace('#requires -RunAsAdministrator', '')
    $source = $source.Replace("Import-Module -Name (Join-Path `$PSScriptRoot 'Modules\TSxWindowsUpdateUtility\TSxWindowsUpdateUtility.psd1') -Force -ErrorAction Stop", "Import-Module -Name '$modulePath' -Force -ErrorAction Stop")
    $source = $source.Replace("Import-Module -Name (Join-Path `$PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop", "Import-Module -Name '$loggingPath' -ErrorAction Stop")
    $source = $source.Replace('Assert-TSxCliEnvironment', '')
    $source = $source.Replace('Assert-TSxAdministrator', '')
    $source = $source.Replace('Import-TSxWindowsModule -Name Dism', '')
    $source = $source.Replace('Add-TSxPackagesToWim -ImagePath $resolvedImage -ImageIndex $Index -Packages $packages -ScratchPath $ScratchDirectory -TempPath $script:TempPath', '$null = $packages.Count')
    $testScript = Join-Path $TestDrive 'Add-TSxUpdatesToImage.ps1'
    Set-Content -LiteralPath $testScript -Value $source -Encoding UTF8
}

Describe 'Windows Update image pipeline' {
    BeforeEach {
        $image = Join-Path $TestDrive 'server.wim'
        $package = Join-Path $TestDrive 'update.msu'
        Set-Content -LiteralPath $image -Value 'test'
        Set-Content -LiteralPath $package -Value 'test'
    }

    It 'returns the same path for direct and piped input' {
        $direct = & $testScript -Image $image -UpdatePath $package -TempPath $TestDrive -Confirm:$false
        $piped = $image | & $testScript -UpdatePath $package -TempPath $TestDrive -Confirm:$false
        $direct | Should -Be $image
        $piped | Should -Be $image
    }

    It 'rejects a simulated download result' {
        $packageResult = [pscustomobject]@{ Path = $package; WasDownloaded = $false; WasSkipped = $false }
        { & $testScript -Image $image -UpdatePath $packageResult -TempPath $TestDrive -Confirm:$false } |
            Should -Throw '*not downloaded*'
    }

    It 'uses the initialized log from utility functions' {
        $otherLoggingPath = (Resolve-Path (Join-Path $PSScriptRoot '..\..\Convert-TSxWIMToVHD\Modules\TSxLogging\TSxLogging.psd1')).Path
        Import-Module $otherLoggingPath -Force -ErrorAction Stop
        Import-Module $loggingPath -ErrorAction Stop
        Import-Module $modulePath -Force -ErrorAction Stop
        $log = Join-Path $TestDrive 'utility.log'
        $settingsFile = Join-Path $TestDrive 'settings.json'
        Set-Content -LiteralPath $settingsFile -Value '{"Example":true}' -Encoding UTF8
        Start-TSxLog -FilePath $log -Force -Confirm:$false
        $settings = Import-TSxUiSettings -SettingsFile $settingsFile
        $settings.Example | Should -BeTrue
        @(Get-TSxLog -FilePath $log) | Should -Match '\[INFO\] Settings loaded:'
    }
}
