BeforeAll {
    $path = Join-Path (Split-Path $PSScriptRoot -Parent) 'Test-TSxIisCveUpdates.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $referencePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS+.ps1'
    $referenceAst = [System.Management.Automation.Language.Parser]::ParseFile($referencePath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $reference = $referenceAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-TSxFixedSystemWebVersion' }, $false)
    if (-not $reference) { throw 'Reference fixed-version function not found.' }
    . ([scriptblock]::Create(($reference.Extent.Text -replace 'function Get-TSxFixedSystemWebVersion', 'function Get-TSxReferenceFixedSystemWebVersion')))
    $reference = $referenceAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-TSx105519PatchAssessment' }, $false)
    if (-not $reference) { throw 'Reference Windows update function not found.' }
    . ([scriptblock]::Create(($reference.Extent.Text -replace 'function Get-TSx105519PatchAssessment', 'function Get-TSxReference105519PatchAssessment')))
}

Describe 'System.Web update assessment' {
    BeforeEach {
        Mock Get-ItemProperty {
            if ($LiteralPath -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'ServerNT' } }
            else { [pscustomobject]@{ CurrentBuildNumber = '26100'; UBR = 34034 } }
        }
        Mock Test-Path { $LiteralPath -like '*W3SVC' -or $PathType -eq 'Leaf' }
        Mock Get-TSxPendingReboot { [pscustomobject]@{ Status = 'No'; Reasons = @(); Issues = @() } }
        Mock Get-TSxLoadedSystemWeb { [pscustomobject]@{ Status = 'NoRunningWorkers'; WorkersExamined = 0; Files = @(); Issues = @() } }
        Mock Get-TSxWebFileAssessment {
            [pscustomobject]@{ Path = $Path; Version = '4.8.9366.0'; FixedVersion = '4.8.9366.0'; Status = 'UpdatedOnDisk' }
        }
    }

    It 'returns one structured result with separate disk and loaded assessments' {
        $result = @(Invoke-TSxDotNetUpdateAssessment)
        $result.Count | Should -Be 1
        $result[0].WindowsBuild | Should -Be 26100
        $result[0].Vulnerability | Should -Be 'CVE-2026-142748'
        $result[0].Disk.Status | Should -Be 'UpdatedOnDiskVerifyRestart'
        $result[0].Disk.Files.Count | Should -Be 4
        $result[0].LoadedSystemWeb.Status | Should -Be 'NoRunningWorkers'
        $result[0].Windows.Status | Should -Be 'BuildUpdatedVerifyRestart'
        $result[0].Windows.Version | Should -Be '26100.34034'
        $result[0].Windows.FixedVersion | Should -Be '26100.33922'
    }

    It 'reports outdated files even when another read fails' {
        Mock Get-TSxWebFileAssessment {
            if ($Path -match 'Framework64') { throw 'Access denied' }
            [pscustomobject]@{ Path = $Path; Version = '4.8.9365.0'; FixedVersion = '4.8.9366.0'; Status = 'BelowFixedVersion' }
        }
        $result = Invoke-TSxDotNetUpdateAssessment
        $result.Disk.Status | Should -Be 'PotentiallyVulnerable'
        ($result.Disk.Issues -join ' ') | Should -Match 'Access denied'
    }

    It 'does not treat failed reads, missing files or unknown versions as updated' -TestCases @(
        @{ Scenario = 'read failure' }
        @{ Scenario = 'missing files' }
        @{ Scenario = 'unknown version' }
        @{ Scenario = 'missing build' }
    ) {
        param($Scenario)
        switch ($Scenario) {
            'read failure' { Mock Get-TSxWebFileAssessment { throw 'Access denied' } }
            'missing files' { Mock Test-Path { $false } }
            'unknown version' { Mock Get-TSxWebFileAssessment { [pscustomobject]@{ Status = 'Unknown' } } }
            'missing build' { Mock Get-ItemProperty { throw 'Registry denied' } }
        }
        $result = Invoke-TSxDotNetUpdateAssessment
        $result.Disk.Status | Should -Be 'Unknown'
        if ($Scenario -eq 'missing build') { ($result.Disk.Issues -join ' ') | Should -Match 'Registry denied' }
    }

    It 'keeps missing Windows revision unknown without changing disk status' {
        Mock Get-ItemProperty {
            if ($LiteralPath -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'ServerNT' } }
            else { [pscustomobject]@{ CurrentBuildNumber = '26100' } }
        }
        $result = Invoke-TSxDotNetUpdateAssessment
        $result.Windows.Status | Should -Be 'Unknown'
        ($result.Windows.Issues -join ' ') | Should -Match 'revision'
        $result.Disk.Status | Should -Be 'UpdatedOnDiskVerifyRestart'
    }

    It 'retains restart failures and does not claim a known restart state' {
        Mock Get-TSxPendingReboot { [pscustomobject]@{ Status = 'Unknown'; Reasons = @(); Issues = @('Registry denied') } }
        $result = Invoke-TSxDotNetUpdateAssessment
        $result.Windows.RestartStatus | Should -Be 'Unknown'
        ($result.Windows.Issues -join ' ') | Should -Match 'Registry denied'
    }

    It 'keeps inaccessible IIS registration unknown' {
        Mock Test-Path {
            if ($LiteralPath -like '*W3SVC') { throw 'Access denied' }
            $PathType -eq 'Leaf'
        }
        $result = Invoke-TSxDotNetUpdateAssessment
        $result.Windows.Status | Should -Be 'Unknown'
        ($result.Windows.Issues -join ' ') | Should -Match 'Access denied'
    }

    It 'reports the Windows build and pending restart through the public output' {
        Mock Get-TSxPendingReboot { [pscustomobject]@{ Status = 'Yes'; Reasons = @('Windows Update requires a restart'); Issues = @() } }
        $overview = @(& $path)
        $overview.Count | Should -Be 1
        $overview[0].WindowsStatus | Should -Be 'BuildUpdatedRestartPending'
        $overview[0].RestartStatus | Should -Be 'Yes'
        $details = @(& $path -Detailed)
        $windows = $details | Where-Object { $_.Check -eq 'Windows' -and $_.Type -eq 'Summary' }
        $windows.Version | Should -Be '26100.34034'
        $windows.FixedVersion | Should -Be '26100.33922'
        $windows.Details | Should -Match 'Windows Update requires a restart'
    }
}

Describe 'Pending restart checks' {
    BeforeEach {
        Mock Test-Path { $false }
        Mock Get-ItemProperty { [pscustomobject]@{} }
    }

    It 'reports pending file replacements' {
        Mock Get-ItemProperty { [pscustomobject]@{ PendingFileRenameOperations = @('a', 'b') } }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Yes'
        ($result.Reasons -join ' ') | Should -Match 'PendingFileRenameOperations'
    }

    It 'reports registry failures without assuming a restart is unnecessary' {
        Mock Get-ItemProperty { throw 'Access denied' }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Unknown'
        ($result.Issues -join ' ') | Should -Match 'Access denied'
    }
}

Describe 'Windows update build assessment' {
    It 'matches the original Windows assessment for each threshold and restart state' {
        foreach ($build in @(14393, 17763, 19044, 19045, 20348, 26100, 26200, 26300, 28000, 9600, 99999)) {
            foreach ($product in @('WinNT', 'ServerNT', 'LanmanNT', '')) {
                foreach ($ubr in @(-1, 0, 6019, 7943, 9625, 9784, 10187, 10251, 33922, 34034, 99999)) {
                    $args = @{ Build = $build; UBR = $ubr; IISInstalled = $true; ProductType = $product; RebootStatus = 'No' }
                    $actual = Get-TSx105519PatchAssessment @args
                    $expected = Get-TSxReference105519PatchAssessment @args
                    $actual.Status | Should -Be $expected.Status
                    $actual.MinimumUBR | Should -Be $expected.MinimumUBR
                    $actual.StandardMinimumUBR | Should -Be $expected.StandardMinimumUBR
                }
            }
        }
    }

    It 'distinguishes below-threshold, hotpatch and restart-pending builds' -TestCases @(
        @{ UBR = 33921; Restart = 'No'; Expected = 'BelowFixedBuild' }
        @{ UBR = 33922; Restart = 'No'; Expected = 'HotpatchBuildVerifyUpdate' }
        @{ UBR = 34034; Restart = 'Yes'; Expected = 'BuildUpdatedRestartPending' }
        @{ UBR = 34034; Restart = 'No'; Expected = 'BuildUpdatedVerifyRestart' }
    ) {
        param($UBR, $Restart, $Expected)
        (Get-TSx105519PatchAssessment -Build 26100 -UBR $UBR -ProductType ServerNT -IISInstalled $true -RebootStatus $Restart).Status | Should -Be $Expected
    }

    It 'does not assess missing IIS or unknown product information as patched' {
        (Get-TSx105519PatchAssessment -Build 26100 -UBR 34034 -ProductType ServerNT -IISInstalled $false -RebootStatus No).Status | Should -Be 'IISNotDetected'
        (Get-TSx105519PatchAssessment -Build 26100 -UBR 34034 -ProductType '' -IISInstalled $true -RebootStatus No).Status | Should -Be 'Unknown'
    }
}

Describe 'System.Web fixed version boundaries' {
    It 'matches the main detection script for supported and unsupported combinations' {
        foreach ($build in @(14393, 17763, 19044, 19045, 20348, 22631, 26100, 26200, 26300, 28000, 99999)) {
            foreach ($version in @('2.0.50727.0', '4.6.1.0', '4.7.1.0', '4.8.4813.0', '4.8.9366.0', '5.0.0.0')) {
                $expected = Get-TSxReferenceFixedSystemWebVersion -Build $build -Version ([version]$version)
                Get-TSxFixedSystemWebVersion -Build $build -Version ([version]$version) | Should -Be $expected
            }
        }
    }

    It 'uses the fixed version boundary and leaves unsupported combinations unknown' {
        Mock Get-Item {
            $v = [version]$script:testVersion
            [pscustomobject]@{ FullName = 'C:\System.Web.dll'; VersionInfo = [pscustomobject]@{
                FileMajorPart = $v.Major; FileMinorPart = $v.Minor; FileBuildPart = $v.Build; FilePrivatePart = $v.Revision
            } }
        }
        $script:testVersion = '4.8.9365.0'
        (Get-TSxWebFileAssessment -Path 'C:\System.Web.dll' -Build 26100).Status | Should -Be 'BelowFixedVersion'
        $script:testVersion = '4.8.9366.0'
        (Get-TSxWebFileAssessment -Path 'C:\System.Web.dll' -Build 26100).Status | Should -Be 'UpdatedOnDisk'
        (Get-TSxWebFileAssessment -Path 'C:\System.Web.dll' -Build 99999).Status | Should -Be 'Unknown'
    }
}

Describe 'Remote .NET Framework checks' {
    BeforeEach {
        Mock Invoke-Command {
            if ($ComputerName -eq 'SERVER02') { throw 'Connection refused' }
            $report = [pscustomobject]@{
                ComputerName = $ComputerName; WindowsBuild = 26100; Vulnerability = 'CVE-2026-142748'
                Disk = [pscustomobject]@{ Status = 'UpdatedOnDiskVerifyRestart'; Files = @(); Issues = @() }
                LoadedSystemWeb = [pscustomobject]@{ Status = 'NoRunningWorkers'; WorkersExamined = 0; Files = @(); Issues = @() }
                Windows = [pscustomobject]@{
                    Status = 'BuildUpdatedVerifyRestart'; Files = @(); Issues = @(); Version = '26100.34034'
                    FixedVersion = '26100.33922'; StandardFixedVersion = '26100.34034'; ProductType = 'ServerNT'
                    RestartStatus = 'No'; RestartReasons = @(); Note = 'Verify update.'
                }
            }
            ConvertTo-TSxDotNetUpdateRows -Report $report
        }
    }

    It 'returns one overview per target and continues after a connection failure' {
        $results = @(Get-TSxDotNetUpdateReports -ComputerName SERVER01,SERVER02,SERVER03 -ScriptPath $path)
        $results.Count | Should -Be 3
        $failed = $results | Where-Object ComputerName -eq 'SERVER02'
        $failed.DiskStatus | Should -Be 'Unknown'
        $failed.LoadedStatus | Should -Be 'Unknown'
        $failed.WindowsStatus | Should -Be 'Unknown'
        $failed.RestartStatus | Should -Be 'Unknown'
        $failed.IssueDetails | Should -Match 'Connection refused'
        $results[2].ComputerName | Should -Be 'SERVER03'
        Should -Invoke Invoke-Command -Times 3 -Exactly
    }

    It 'reports invalid remote output as unknown' {
        Mock Invoke-Command { [pscustomobject]@{ ComputerName = 'SERVER01' } }
        $result = Get-TSxDotNetUpdateReports -ComputerName SERVER01 -ScriptPath $path
        $result.DiskStatus | Should -Be 'Unknown'
        $result.LoadedStatus | Should -Be 'Unknown'
        $result.WindowsStatus | Should -Be 'Unknown'
        $result.IssueDetails | Should -Match 'valid disk'
    }

    It 'passes the script and each target through the public parameter' {
        $results = @(& $path -ComputerName SERVER01,SERVER03)
        $results.Count | Should -Be 2
        $results[0].ComputerName | Should -Be 'SERVER01'
        $results[1].ComputerName | Should -Be 'SERVER03'
        Should -Invoke Invoke-Command -Times 2 -Exactly -ParameterFilter { $ScriptBlock -and $ArgumentList }
    }

    It 'preserves detailed rows when requested' {
        $results = @(& $path -ComputerName SERVER01,SERVER02 -Detailed)
        @($results | Where-Object { $_.ComputerName -eq 'SERVER01' -and $_.Type -eq 'Summary' }).Count | Should -Be 3
        @($results | Where-Object { $_.ComputerName -eq 'SERVER02' -and $_.Type -eq 'Issue' -and $_.Details -match 'Connection refused' }).Count | Should -Be 3
    }

    It 'executes the transmitted script with detailed output' {
        Mock Invoke-Command { & $ScriptBlock @ArgumentList }
        $results = @(Get-TSxDotNetUpdateReports -ComputerName SERVER01 -ScriptPath $path)
        $results.Count | Should -Be 1
        $results[0].DiskStatus | Should -Not -BeNullOrEmpty
        $results[0].LoadedStatus | Should -Not -BeNullOrEmpty
        $results[0].WindowsStatus | Should -Not -BeNullOrEmpty
    }
}

Describe 'Flat output rows' {
    BeforeEach {
        $report = [pscustomobject]@{
            ComputerName = 'SERVER01'; WindowsBuild = 26100; Vulnerability = 'CVE-2026-142748'
            Disk = [pscustomobject]@{
                Status = 'UpdatedOnDiskVerifyRestart'
                Files = @([pscustomobject]@{ Path = 'C:\disk.dll'; Version = '4.8.9366.0'; FixedVersion = '4.8.9366.0'; Status = 'UpdatedOnDisk' })
                Issues = @()
            }
            LoadedSystemWeb = [pscustomobject]@{
                Status = 'Checked'; WorkersExamined = 1
                Files = @([pscustomobject]@{ ProcessId = 123; Path = 'C:\loaded.dll'; Version = '4.8.9365.0'; FixedVersion = '4.8.9366.0'; Status = 'OlderModuleReported' })
                Issues = @('One worker could not be inspected')
            }
            Windows = [pscustomobject]@{
                Status = 'BuildUpdatedRestartPending'; Files = @(); Issues = @(); Version = '26100.34034'
                FixedVersion = '26100.33922'; StandardFixedVersion = '26100.34034'; ProductType = 'ServerNT'
                RestartStatus = 'Yes'; RestartReasons = @('Restart required'); Note = 'Verify update.'
            }
        }
    }

    It 'retains file details, issues and summary statuses in scalar properties' {
        $rows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
        $rows.Count | Should -Be 5
        ($rows | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'Summary' }).Status | Should -Be 'OlderModuleReported'
        $loadedFile = $rows | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'File' }
        $loadedFile.ProcessId | Should -Be 123
        $loadedFile.Version | Should -Be '4.8.9365.0'
        $loadedFile.FixedVersion | Should -Be '4.8.9366.0'
        $loadedFile.Path | Should -Be 'C:\loaded.dll'
        ($rows | Where-Object Type -eq 'Issue').Details | Should -Match 'could not be inspected'
        foreach ($row in $rows) {
            foreach ($property in $row.PSObject.Properties) {
                if ($null -ne $property.Value) {
                    ($property.Value -is [string] -or $property.Value -is [ValueType]) | Should -BeTrue
                }
            }
        }
    }

    It 'combines updated disk files into one summary row' {
        $report.Disk.Files += [pscustomobject]@{ Path = 'C:\disk2.dll'; Version = '4.8.9366.0'; FixedVersion = '4.8.9366.0'; Status = 'UpdatedOnDisk' }
        $rows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
        $disk = @($rows | Where-Object Check -eq 'Disk')
        $disk.Count | Should -Be 1
        $disk[0].Type | Should -Be 'Summary'
        $disk[0].Status | Should -Be 'UpdatedOnDiskVerifyRestart'
        $disk[0].Details | Should -Match 'All 2 discovered files'
    }

    It 'retains disk file details when the assessment is <Status>' -TestCases @(
        @{ Status = 'PotentiallyVulnerable'; FileStatus = 'BelowFixedVersion' }
        @{ Status = 'Unknown'; FileStatus = 'Unknown' }
    ) {
        param($Status, $FileStatus)
        $report.Disk.Status = $Status
        $report.Disk.Files[0].Status = $FileStatus
        $report.Disk.Issues = @('Disk read failed')
        $disk = @(ConvertTo-TSxDotNetUpdateRows -Report $report | Where-Object Check -eq 'Disk')
        @($disk | Where-Object { $_.Type -eq 'File' -and $_.Status -eq $FileStatus -and $_.Path -eq 'C:\disk.dll' }).Count | Should -Be 1
        @($disk | Where-Object { $_.Type -eq 'Issue' -and $_.Details -match 'Disk read failed' }).Count | Should -Be 1
    }

    It 'does not report loaded modules as updated when there are coverage gaps' {
        $report.LoadedSystemWeb.Files[0].Status = 'UpdatedModuleReported'
        $rows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
        ($rows | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'Summary' }).Status | Should -Be 'Unknown'
        $report.LoadedSystemWeb.Issues = @()
        $rows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
        ($rows | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'Summary' }).Status | Should -Be 'UpdatedModuleReported'
    }

    It 'combines statuses and preserves issue details in one flat overview' {
        $rows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
        $overview = @(ConvertTo-TSxDotNetOverview -Rows $rows)
        $overview.Count | Should -Be 1
        $overview[0].DiskStatus | Should -Be 'UpdatedOnDiskVerifyRestart'
        $overview[0].LoadedStatus | Should -Be 'OlderModuleReported'
        $overview[0].WindowsStatus | Should -Be 'BuildUpdatedRestartPending'
        $overview[0].RestartStatus | Should -Be 'Yes'
        $overview[0].WindowsVersion | Should -Be '26100.34034'
        $overview[0].WindowsFixedVersion | Should -Be '26100.33922'
        $overview[0].WindowsVulnerability | Should -Be 'CVE-2026-105519'
        $overview[0].IssueCount | Should -Be 1
        $overview[0].IssueDetails | Should -Match 'could not be inspected'
        foreach ($property in $overview[0].PSObject.Properties) {
            if ($null -ne $property.Value) {
                ($property.Value -is [string] -or $property.Value -is [ValueType]) | Should -BeTrue
            }
        }
    }
}

Describe 'Loaded System.Web assessment' {
    BeforeEach {
        $module = [pscustomobject]@{ ModuleName = 'System.Web.dll'; FileName = 'C:\System.Web.dll'; BaseAddress = [IntPtr]::Zero; ModuleMemorySize = 100 }
        $worker = [pscustomobject]@{ Id = 123; ProcessName = 'w3wp'; Modules = @($module) }
        $worker | Add-Member ScriptMethod Dispose {}
        Mock Get-Process { $worker }
        Mock Get-TSxMappedModuleVersion { '4.8.9365.0' }
    }

    It 'uses the mapped module version, independently of the disk version' {
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.WorkersExamined | Should -Be 1
        $result.Files[0].Status | Should -Be 'OlderModuleReported'
        $result.Files[0].FixedVersion | Should -Be '4.8.9366.0'
    }

    It 'recognizes an updated mapped module' {
        Mock Get-TSxMappedModuleVersion { '4.8.9366.0' }
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.Files[0].Status | Should -Be 'UpdatedModuleReported'
    }

    It 'reports unreadable mapped versions without declaring them updated' {
        Mock Get-TSxMappedModuleVersion { throw 'Access denied' }
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.Files[0].Status | Should -Be 'Unknown'
        ($result.Issues -join ' ') | Should -Match 'Access denied'
    }

    It 'reports when no workers are running' {
        Mock Get-Process { }
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.Status | Should -Be 'NoRunningWorkers'
        $result.Files.Count | Should -Be 0
    }
}
