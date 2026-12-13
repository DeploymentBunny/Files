BeforeAll {
    $script:path = Join-Path (Split-Path $PSScriptRoot -Parent) 'Check-TSxPatchStatus.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
}

Describe 'Windows security build comparison' {
    It 'assesses product-specific thresholds without treating a hotpatch build as proof' -TestCases @(
        @{ Build = 14393; UBR = 9783; Product = 'ServerNT'; Status = 'UPDATE REQUIRED'; Minimum = '14393.9784'; Standard = $null }
        @{ Build = 17763; UBR = 9625; Product = 'ServerNT'; Status = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Minimum = '17763.9625'; Standard = $null }
        @{ Build = 20348; UBR = 6018; Product = 'ServerNT'; Status = 'UPDATE REQUIRED'; Minimum = '20348.6019'; Standard = $null }
        @{ Build = 20348; UBR = 6019; Product = 'ServerNT'; Status = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Minimum = '20348.6019'; Standard = $null }
        @{ Build = 26100; UBR = 33922; Product = 'ServerNT'; Status = 'VERIFY HOTPATCH'; Minimum = '26100.33922'; Standard = '26100.34034' }
        @{ Build = 26100; UBR = 34034; Product = 'ServerNT'; Status = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Minimum = '26100.33922'; Standard = '26100.34034' }
        @{ Build = 26100; UBR = 10187; Product = 'WinNT'; Status = 'VERIFY HOTPATCH'; Minimum = '26100.10187'; Standard = '26100.10251' }
        @{ Build = 26100; UBR = 10251; Product = 'WinNT'; Status = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Minimum = '26100.10187'; Standard = '26100.10251' }
        @{ Build = 20348; UBR = 6019; Product = 'WinNT'; Status = 'INCONCLUSIVE'; Minimum = $null; Standard = $null }
        @{ Build = 26100; UBR = -1; Product = 'ServerNT'; Status = 'INCONCLUSIVE'; Minimum = '26100.33922'; Standard = '26100.34034' }
        @{ Build = 99999; UBR = 99999; Product = 'ServerNT'; Status = 'INCONCLUSIVE'; Minimum = $null; Standard = $null }
    ) {
        param($Build, $UBR, $Product, $Status, $Minimum, $Standard)
        $result = Get-TSxWindowsPatchAssessment -Build $Build -UBR $UBR -ProductType $Product
        $result.Status | Should -Be $Status
        $result.MinimumBuild | Should -Be $Minimum
        $result.StandardBuild | Should -Be $Standard
    }
}

Describe 'Update event interpretation' {
    It 'reports restart timing without claiming the recorded update fixes a CVE' {
        $event = [pscustomobject]@{ TimeCreated = [datetime]'2026-12-08'; Message = 'Update installed (KB5000000)' }
        (Get-UpdateStatus -Type 'Windows OS' -Update $event -LastBoot ([datetime]'2026-12-09')).Status | Should -Be 'RESTART OBSERVED'
        (Get-UpdateStatus -Type 'Windows OS' -Update $event -LastBoot ([datetime]'2026-12-07')).Status | Should -Be 'NO RESTART OBSERVED'
        (Get-UpdateStatus -Type 'Windows OS' -Update $event -LastBoot ([datetime]'2026-12-08')).Status | Should -Be 'NO RESTART OBSERVED'
        (Get-UpdateStatus -Type 'Windows OS' -Update $event -LastBoot $null).Status | Should -Be 'INCONCLUSIVE'
        (Get-UpdateStatus -Type 'Windows OS' -Update ([pscustomobject]@{ TimeCreated = $null; Message = 'Update' }) -LastBoot ([datetime]'2026-12-09')).Status | Should -Be 'INCONCLUSIVE'
        (Get-UpdateStatus -Type 'Windows OS' -Update $null -LastBoot ([datetime]'2026-12-09')).Status | Should -Be 'INCONCLUSIVE'
    }
}

Describe 'Overall patch and restart assessment' {
    It 'combines version, event timing and restart checks without masking unknowns' -TestCases @(
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'OK' }
        @{ Windows = 'UPDATE REQUIRED'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'UPDATE REQUIRED' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATE REQUIRED'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'YES'; Errors = @(); Expected = 'UPDATE REQUIRED' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'NO RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'RESTART REQUIRED' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'NO RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'RESTART REQUIRED' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'YES'; Errors = @(); Expected = 'RESTART REQUIRED' }
        @{ Windows = 'VERIFY HOTPATCH'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'INCONCLUSIVE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'INCONCLUSIVE'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'INCONCLUSIVE'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'INCONCLUSIVE'; Pending = 'NO INDICATORS FOUND'; Errors = @(); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'INCONCLUSIVE'; Errors = @('Registry denied'); Expected = 'INCONCLUSIVE' }
        @{ Windows = 'BUILD MEETS THRESHOLD - VERIFY UPDATE'; Dll = 'UPDATED ON DISK - VERIFY RESTART'; OS = 'RESTART OBSERVED'; Net = 'RESTART OBSERVED'; Pending = 'NO INDICATORS FOUND'; Errors = @('Registry denied'); Expected = 'INCONCLUSIVE' }
    ) {
        param($Windows, $Dll, $OS, $Net, $Pending, $Errors, $Expected)
        $reports = @(
            [pscustomobject]@{ Type = 'Windows OS'; Status = $OS }
            [pscustomobject]@{ Type = '.NET Framework'; Status = $Net }
        )
        $result = Get-TSxOverallPatchAssessment -WindowsAssessment ([pscustomobject]@{ Status = $Windows }) `
            -NemesIISStatus $Dll -PatchReport $reports -PendingReboot $Pending -PendingRebootErrors $Errors
        $result.Status | Should -Be $Expected
        $result.Reasons.Count | Should -BeGreaterThan 0
    }

    It 'does not accept an absent or duplicate update event result' -TestCases @(
        @{ Count = 0 }
        @{ Count = 2 }
    ) {
        param($Count)
        $rows = @([pscustomobject]@{ Type = 'Windows OS'; Status = 'RESTART OBSERVED' }) +
            @([pscustomobject]@{ Type = '.NET Framework'; Status = 'RESTART OBSERVED' }) * $Count
        $result = Get-TSxOverallPatchAssessment -WindowsAssessment ([pscustomobject]@{ Status = 'BUILD MEETS THRESHOLD - VERIFY UPDATE' }) `
            -NemesIISStatus 'UPDATED ON DISK - VERIFY RESTART' -PatchReport $rows -PendingReboot 'NO INDICATORS FOUND' -PendingRebootErrors @()
        $result.Status | Should -Be 'INCONCLUSIVE'
    }
}

Describe 'System.Web security file comparison' {
    BeforeEach {
        Mock Test-Path { $true }
        Mock Get-Item {
            $v = [version]$script:version
            [pscustomobject]@{
                LastWriteTime = [datetime]'2026-12-08'
                VersionInfo = [pscustomobject]@{
                    FileMajorPart = $v.Major; FileMinorPart = $v.Minor; FileBuildPart = $v.Build
                    FilePrivatePart = $v.Revision; ProductVersion = 'test'
                }
            }
        }
    }

    It 'compares the OS and .NET branch using numeric file version components' -TestCases @(
        @{ Build = 14393; Version = '2.0.50727.8989'; Fixed = '2.0.50727.8990'; Status = 'UPDATE REQUIRED' }
        @{ Build = 14393; Version = '4.7.4152.0'; Fixed = '4.7.4152.0'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 17763; Version = '2.0.50727.9077'; Fixed = '2.0.50727.9077'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 20348; Version = '4.8.4812.0'; Fixed = '4.8.4813.0'; Status = 'UPDATE REQUIRED' }
        @{ Build = 20348; Version = '4.8.4813.0'; Fixed = '4.8.4813.0'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 20348; Version = '4.8.9366.0'; Fixed = '4.8.9366.0'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 26100; Version = '4.8.9365.0'; Fixed = '4.8.9366.0'; Status = 'UPDATE REQUIRED' }
        @{ Build = 26300; Version = '4.8.10011.0'; Fixed = '4.8.10011.0'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 28000; Version = '2.0.50727.9192'; Fixed = '2.0.50727.9192'; Status = 'UPDATED ON DISK - VERIFY RESTART' }
        @{ Build = 99999; Version = '4.8.9366.0'; Fixed = $null; Status = 'INCONCLUSIVE' }
    ) {
        param($Build, $Version, $Fixed, $Status)
        $script:version = $Version
        $result = Get-TSxSystemWebAssessment -Path 'C:\System.Web.dll' -Build $Build
        $result.Status | Should -Be $Status
        $result.FixedVersion | Should -Be $Fixed
        $result.FileVersion | Should -Be $Version
    }

    It 'distinguishes missing files from inaccessible files' {
        Mock Test-Path { $false }
        (Get-TSxSystemWebAssessment -Path 'C:\System.Web.dll' -Build 20348).Status | Should -Be 'NOT FOUND'
        Mock Test-Path { throw 'Access denied' }
        $result = Get-TSxSystemWebAssessment -Path 'C:\System.Web.dll' -Build 20348
        $result.Status | Should -Be 'INCONCLUSIVE'
        $result.Error | Should -Match 'Access denied'
    }
}

Describe 'Patch status script integration' {
    BeforeEach {
        Mock Get-CimInstance { [pscustomobject]@{ Caption = 'Windows Server 2022'; Version = '10.0.20348'; LastBootUpTime = [datetime]'2026-12-10' } }
        Mock Get-ItemProperty {
            if ($LiteralPath -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'ServerNT' } }
            elseif ($LiteralPath -like '*Session Manager') { [pscustomobject]@{} }
            else { [pscustomobject]@{ CurrentBuildNumber = '20348'; UBR = 6019 } }
        }
        Mock Get-WinEvent { @() }
        Mock Test-Path { $LiteralPath -like '*v4.0.30319*' }
        Mock Get-Item {
            $v = [version]'4.8.4813.0'
            [pscustomobject]@{
                LastWriteTime = [datetime]'2026-12-08'
                VersionInfo = [pscustomobject]@{
                    FileMajorPart = $v.Major; FileMinorPart = $v.Minor; FileBuildPart = $v.Build
                    FilePrivatePart = $v.Revision; ProductVersion = 'test'
                }
            }
        }
    }

    It 'returns actual build and independent Windows and DLL assessments' {
        Mock Write-Host {}
        $result = @(& $script:path -AsObject)[0]
        @($result.PSObject.Properties.Name)[0] | Should -Be 'ComputerName'
        $result.ComputerName | Should -Be $env:COMPUTERNAME
        $result.Build | Should -Be '20348.6019'
        $result.WindowsAssessment.Status | Should -Be 'BUILD MEETS THRESHOLD - VERIFY UPDATE'
        $result.WindowsAssessment.MinimumBuild | Should -Be '20348.6019'
        $result.NemesIISStatus | Should -Be 'UPDATED ON DISK - VERIFY RESTART'
        @($result.DllVersions | Where-Object Status -eq 'UPDATED ON DISK - VERIFY RESTART').Count | Should -Be 2
        @($result.DllVersions | Where-Object Status -eq 'NOT FOUND').Count | Should -Be 2
        $result.OverallAssessment.Status | Should -Be 'INCONCLUSIVE'
        $summary = @(& $script:path)
        $summary.Count | Should -Be 1
        $summary[0].ComputerName | Should -Be $env:COMPUTERNAME
        $summary[0].OSAndDllVersions | Should -Be 'OK'
        $summary[0].RestartedAfterUpdates | Should -Be 'UNKNOWN'
        $summary[0].OverallStatus | Should -Be 'INCONCLUSIVE'
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq 'DETAILS:' }
    }

    It 'reports OK only after both latest detected updates and the reboot' {
        Mock Write-Host {}
        Mock Get-WinEvent {
            [pscustomobject]@{ TimeCreated = [datetime]'2026-12-08'; Message = 'Cumulative Update for Windows (KB5143584)' }
            [pscustomobject]@{ TimeCreated = [datetime]'2026-12-09'; Message = 'Cumulative Update for .NET Framework (KB5137287)' }
            [pscustomobject]@{ TimeCreated = [datetime]'2026-12-01'; Message = 'Cumulative Update for Windows (KB5000000)' }
        }
        $result = @(& $script:path -AsObject)[0]
        @($result.PSObject.Properties.Name)[0] | Should -Be 'ComputerName'
        $result.OverallAssessment.Status | Should -Be 'OK'
        $result.ComputerName | Should -Be $env:COMPUTERNAME
        $result.ScriptVersion | Should -Be '1.0.0.2'
        $result.OSAndDllVersions | Should -Be 'OK'
        $result.RestartedAfterUpdates | Should -Be 'YES'
        $result.OverallStatus | Should -Be 'OK'
        @($result.PatchStatus | Where-Object Type -eq 'Windows OS')[0].KB | Should -Be 'KB5143584'
        @($result.PatchStatus | Where-Object Type -eq '.NET Framework')[0].KB | Should -Be 'KB5137287'
        @($result.PatchStatus | Where-Object Status -eq 'RESTART OBSERVED').Count | Should -Be 2
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq 'Check-TSxPatchStatus version 1.0.0.2' }
        $output = @(& $script:path)
        $output.Count | Should -Be 1
        $output[0].ComputerName | Should -Be $env:COMPUTERNAME
        $output[0].OSAndDllVersions | Should -Be 'OK'
        $output[0].RestartedAfterUpdates | Should -Be 'YES'
        $output[0].OverallStatus | Should -Be 'OK'
        @($output[0].PSObject.Properties.Name) -join ',' | Should -Be 'ComputerName,OSAndDllVersions,RestartedAfterUpdates,OverallStatus'
        Should -Invoke Write-Host -Times 2 -Exactly
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter { $Object -eq 'Check-TSxPatchStatus version 1.0.0.2' }
    }

    It 'reports restart required if the latest update followed the last boot' {
        Mock Get-WinEvent {
            [pscustomobject]@{ TimeCreated = [datetime]'2026-12-08'; Message = 'Cumulative Update for Windows (KB5143584)' }
            [pscustomobject]@{ TimeCreated = [datetime]'2026-12-11'; Message = 'Cumulative Update for .NET Framework (KB5137287)' }
        }
        Mock Write-Host {}
        $result = @(& $script:path -AsObject)[0]
        $result.OverallAssessment.Status | Should -Be 'RESTART REQUIRED'
        ($result.OverallAssessment.Reasons -join ' ') | Should -Match '\.NET Framework update'
        $output = @(& $script:path)
        $output.Count | Should -Be 1
        $output[0].OSAndDllVersions | Should -Be 'OK'
        $output[0].RestartedAfterUpdates | Should -Be 'NO'
        $output[0].OverallStatus | Should -Be 'RESTART REQUIRED'
        @($output | Where-Object OverallStatus -ne 'OK').Count | Should -Be 1
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq 'DETAILS:' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -like '*last boot was not after*Framework update*' }
        Should -Invoke Write-Host -Times 4 -Exactly -ParameterFilter { $Object -like '  DLL:*' }
    }

    It 'does not invent a missing Windows revision or mask a vulnerable DLL' {
        Mock Write-Host {}
        Mock Get-ItemProperty {
            if ($LiteralPath -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'ServerNT' } }
            elseif ($LiteralPath -like '*Session Manager') { [pscustomobject]@{} }
            else { [pscustomobject]@{ CurrentBuildNumber = '20348' } }
        }
        Mock Get-Item {
            [pscustomobject]@{
                LastWriteTime = [datetime]'2026-12-08'
                VersionInfo = [pscustomobject]@{ FileMajorPart = 4; FileMinorPart = 8; FileBuildPart = 4812; FilePrivatePart = 0; ProductVersion = 'test' }
            }
        }
        $result = @(& $script:path -AsObject 3>$null)[0]
        $result.Build | Should -Be '20348 (revision unknown)'
        $result.WindowsAssessment.Status | Should -Be 'INCONCLUSIVE'
        $result.NemesIISStatus | Should -Be 'UPDATE REQUIRED'
        $summary = @(& $script:path 3>$null)
        $summary.Count | Should -Be 1
        $summary[0].OSAndDllVersions | Should -Be 'UPDATE REQUIRED'
        $summary[0].OverallStatus | Should -Be 'UPDATE REQUIRED'
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq 'DETAILS:' }
    }

    It 'marks restart state inconclusive on access failure and preserves the error' {
        Mock Get-ItemProperty {
            if ($LiteralPath -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'ServerNT' } }
            elseif ($LiteralPath -like '*Session Manager') { throw 'Registry denied' }
            else { [pscustomobject]@{ CurrentBuildNumber = '20348'; UBR = 6019 } }
        }
        $result = @(& $script:path -AsObject 3>$null)[0]
        $result.PendingReboot | Should -Be 'INCONCLUSIVE'
        ($result.RebootErrors -join ' ') | Should -Match 'Registry denied'
    }

    It 'checks each named computer and accepts pipeline computer names' {
        Mock Write-Host {}
        Mock Invoke-Command {
            & $ScriptBlock @ArgumentList
        }

        $named = @(& $script:path -ComputerName SERVER01,SERVER02 -AsObject)
        $named.Count | Should -Be 2
        @($named[0].PSObject.Properties.Name)[0] | Should -Be 'ComputerName'
        $named[0].ComputerName | Should -Be $env:COMPUTERNAME
        $named[0].Build | Should -Be '20348.6019'
        $named[1].Build | Should -Be '20348.6019'
        Should -Invoke Invoke-Command -Times 2 -Exactly
        Should -Invoke Invoke-Command -Times 1 -Exactly -ParameterFilter { $ComputerName -eq 'SERVER01' }
        Should -Invoke Invoke-Command -Times 1 -Exactly -ParameterFilter { $ComputerName -eq 'SERVER02' }

        $systems = @([pscustomobject]@{ ComputerName = 'SERVER03' }, [pscustomobject]@{ ComputerName = 'SERVER04' })
        $piped = @($systems | & $script:path -AsObject)
        $piped.Count | Should -Be 2
        @($piped[0].PSObject.Properties.Name)[0] | Should -Be 'ComputerName'
        $piped[0].Build | Should -Be '20348.6019'
        $piped[1].Build | Should -Be '20348.6019'
        Should -Invoke Invoke-Command -Times 4 -Exactly
    }

    It 'keeps the DLL assessment inconclusive if one installed file cannot be inspected' {
        Mock Test-Path {
            if ($LiteralPath -like '*Framework64*v4.0.30319*') { throw 'DLL access denied' }
            $LiteralPath -like '*v4.0.30319*'
        }
        $result = @(& $script:path -AsObject)[0]
        $result.NemesIISStatus | Should -Be 'INCONCLUSIVE'
        @($result.DllVersions | Where-Object Status -eq 'INCONCLUSIVE')[0].Error | Should -Match 'DLL access denied'
    }
}
