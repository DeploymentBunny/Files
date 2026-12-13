BeforeAll {
    Set-StrictMode -Version Latest
    $script:sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS+.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:sourcePath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
    function Import-TSxTestRows {
        param([string]$LiteralPath)
        Import-Csv -LiteralPath $LiteralPath -Delimiter ';' -WarningAction SilentlyContinue |
            ForEach-Object { ConvertFrom-Json -InputObject $_.Verbose }
    }
    $source = Get-Content -LiteralPath $script:sourcePath -Raw
    $start = $source.IndexOf('$issues = [System.Collections.Generic.List[string]]::new()', $source.IndexOf('Run this script as administrator'))
    $localFunction = $definitions | Where-Object Name -eq 'Invoke-TSxLocalAssessment'
    if ($start -lt 0 -or -not $localFunction) { throw 'Cannot locate the assessment entry point.' }
    $length = $localFunction.Body.Extent.EndOffset - 1 - $start
    $script:assessment = [scriptblock]::Create('param([datetime]$Since, [switch]$QuickMode)' + "`n" + $source.Substring($start, $length))

    function New-TestProcessEvent {
        param([string]$Data, [int]$RecordId = 42, [int]$Id = 1)
        $event = [pscustomobject]@{
            RecordId = $RecordId; Id = $Id; TimeCreated = [datetime]'2026-12-09T10:00:00'
            Xml = "<Event><EventData>$Data</EventData></Event>"
        }
        $event | Add-Member ScriptMethod ToXml { $this.Xml }
        $event
    }
}

Describe 'NemesIIS fixed versions' {
    It 'classifies versions below, at and above the fixed threshold' {
        Mock Get-Item {
            $v = [version]$script:testVersion
            [pscustomobject]@{ FullName = 'C:\test\System.Web.dll'; VersionInfo = [pscustomobject]@{
                FileMajorPart = $v.Major; FileMinorPart = $v.Minor; FileBuildPart = $v.Build; FilePrivatePart = $v.Revision
            } }
        }
        $script:testVersion = '4.8.9365.0'
        (Get-TSxWebFileAssessment -Path 'C:\test\System.Web.dll' -Build 26100).Status | Should -Be 'BelowFixedVersion'
        $script:testVersion = '4.8.9366.0'
        (Get-TSxWebFileAssessment -Path 'C:\test\System.Web.dll' -Build 26100).Status | Should -Be 'UpdatedOnDisk'
        $script:testVersion = '4.8.9367.0'
        (Get-TSxWebFileAssessment -Path 'C:\test\System.Web.dll' -Build 26100).Status | Should -Be 'UpdatedOnDisk'
    }

    It 'uses the OS and CLR-specific fixed version' {
        Get-TSxFixedSystemWebVersion -Build 17763 -Version ([version]'2.0.50727.9076') | Should -Be '2.0.50727.9077'
        Get-TSxFixedSystemWebVersion -Build 14393 -Version ([version]'4.7.4000.0') | Should -Be '4.7.4152.0'
        Get-TSxFixedSystemWebVersion -Build 26300 -Version ([version]'4.8.9999.0') | Should -Be '4.8.10011.0'
        Get-TSxFixedSystemWebVersion -Build 99999 -Version ([version]'4.8.9366.0') | Should -BeNullOrEmpty
        Get-TSxFixedSystemWebVersion -Build 26100 -Version ([version]'4.8.4813.0') | Should -BeNullOrEmpty
    }
}

Describe 'CVE-2026-105519 build assessment' {
    It 'compares the applicable build <Build> for <Product>' -TestCases @(
        @{ Build = 14393; Product = 'ServerNT'; Minimum = 9784 }
        @{ Build = 17763; Product = 'WinNT'; Minimum = 9625 }
        @{ Build = 19044; Product = 'WinNT'; Minimum = 7943 }
        @{ Build = 19045; Product = 'WinNT'; Minimum = 7943 }
        @{ Build = 20348; Product = 'ServerNT'; Minimum = 6019 }
        @{ Build = 26100; Product = 'ServerNT'; Minimum = 33922 }
        @{ Build = 26100; Product = 'WinNT'; Minimum = 10187 }
        @{ Build = 26200; Product = 'WinNT'; Minimum = 10187 }
        @{ Build = 26300; Product = 'WinNT'; Minimum = 10187 }
        @{ Build = 28000; Product = 'WinNT'; Minimum = 3782 }
    ) {
        param($Build, $Product, $Minimum)
        $args = @{ Build = $Build; ProductType = $Product; IISInstalled = $true; RebootStatus = 'No' }
        (Get-TSx105519PatchAssessment @args -UBR ($Minimum - 1)).Status | Should -Be 'BelowFixedBuild'
        $result = Get-TSx105519PatchAssessment @args -UBR $Minimum
        $expected = if ($Build -in @(26100, 26200, 26300)) { 'HotpatchBuildVerifyUpdate' } else { 'BuildUpdatedVerifyRestart' }
        $result.Status | Should -Be $expected
        $result.MinimumUBR | Should -Be $Minimum
    }

    It 'requires verification of the lower hotpatch branch without assuming eligibility' -TestCases @(
        @{ Product = 'WinNT'; Standard = 10251 }
        @{ Product = 'ServerNT'; Standard = 34034 }
    ) {
        param($Product, $Standard)
        $args = @{ Build = 26100; ProductType = $Product; IISInstalled = $true; RebootStatus = 'No' }
        (Get-TSx105519PatchAssessment @args -UBR ($Standard - 1)).Status | Should -Be 'HotpatchBuildVerifyUpdate'
        (Get-TSx105519PatchAssessment @args -UBR $Standard).Status | Should -Be 'BuildUpdatedVerifyRestart'
    }

    It 'keeps unrecognized products, builds and missing inputs unknown' {
        (Get-TSx105519PatchAssessment -Build 26100 -UBR 34034 -IISInstalled $true -ProductType '' -RebootStatus No).Status | Should -Be 'Unknown'
        (Get-TSx105519PatchAssessment -Build 20348 -UBR 99999 -IISInstalled $true -ProductType WinNT -RebootStatus No).Status | Should -Be 'Unknown'
        (Get-TSx105519PatchAssessment -Build 99999 -UBR 99999 -IISInstalled $true -ProductType ServerNT -RebootStatus No).Status | Should -Be 'Unknown'
        (Get-TSx105519PatchAssessment -Build 26100 -UBR -1 -IISInstalled $true -ProductType WinNT -RebootStatus No).Status | Should -Be 'Unknown'
        (Get-TSx105519PatchAssessment -Build 26100 -UBR 34034 -IISInstalled $null -ProductType ServerNT -RebootStatus No).Status | Should -Be 'Unknown'
    }

    It 'never declares protection from a build or restart marker' -TestCases @(
        @{ Reboot = 'Yes'; Expected = 'BuildUpdatedRestartPending' }
        @{ Reboot = 'No'; Expected = 'BuildUpdatedVerifyRestart' }
        @{ Reboot = 'Unknown'; Expected = 'BuildUpdatedVerifyRestart' }
    ) {
        param($Reboot, $Expected)
        (Get-TSx105519PatchAssessment -Build 26100 -UBR 34034 -IISInstalled $true -ProductType ServerNT -RebootStatus $Reboot).Status | Should -Be $Expected
    }
}

Describe 'IIS and ASP.NET platform assessment' {
    BeforeEach {
        Mock Get-Service { [pscustomobject]@{ Status = 'Running' } }
    }

    It 'classifies IIS <Version> and its service state' -TestCases @(
        @{ Version = '7.5'; Major = 7; Minor = 5; Legacy = $true }
        @{ Version = '8.5'; Major = 8; Minor = 5; Legacy = $true }
        @{ Version = '10.0'; Major = 10; Minor = 0; Legacy = $false }
    ) {
        param($Version, $Major, $Minor, $Legacy)
        Mock Get-ItemProperty { [pscustomobject]@{ MajorVersion = $Major; MinorVersion = $Minor } }
        $result = Get-TSxIisPlatform -ServiceInstalled $true
        $result.Version | Should -Be $Version
        $result.VersionStatus | Should -Be 'Known'
        $result.Legacy | Should -Be $Legacy
        $result.ServiceStatus | Should -Be 'Running'
        $result.Issues.Count | Should -Be 0
    }

    It 'reports absent IIS and does not query its registration' {
        Mock Get-ItemProperty { throw 'Should not read absent IIS' }
        $result = Get-TSxIisPlatform -ServiceInstalled $false
        $result.VersionStatus | Should -Be 'NotInstalled'
        $result.ServiceStatus | Should -Be 'NotInstalled'
        $result.Legacy | Should -BeNullOrEmpty
        Should -Invoke Get-ItemProperty -Times 0 -Exactly
    }

    It 'does not classify unavailable or invalid IIS versions as safe or legacy' -TestCases @(
        @{ Registration = [pscustomobject]@{ MajorVersion = 8 } }
        @{ Registration = [pscustomobject]@{ MajorVersion = 'bad'; MinorVersion = 5 } }
        @{ Registration = [pscustomobject]@{ MajorVersion = -1; MinorVersion = 5 } }
    ) {
        param($Registration)
        Mock Get-ItemProperty { $Registration }
        $result = Get-TSxIisPlatform -ServiceInstalled $true
        $result.VersionStatus | Should -Be 'Unknown'
        $result.Legacy | Should -BeNullOrEmpty
        $result.Issues | Should -Match 'missing or invalid'
    }

    It 'preserves registry and service read failures' {
        Mock Get-ItemProperty { throw 'Registry access denied' }
        Mock Get-Service { throw 'Service access denied' }
        $result = Get-TSxIisPlatform -ServiceInstalled $true
        $result.VersionStatus | Should -Be 'Unknown'
        $result.ServiceStatus | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'Registry access denied'
        ($result.Issues -join "`n") | Should -Match 'Service access denied'
    }

    It 'reports enabled or disabled ASP.NET IIS features separately' -TestCases @(
        @{ First = 'Enabled'; Second = 'Disabled'; Expected = 'Enabled' }
        @{ First = 'Disabled'; Second = 'Enabled'; Expected = 'Enabled' }
        @{ First = 'DisabledWithPayloadRemoved'; Second = 'Disabled'; Expected = 'Disabled' }
    ) {
        param($First, $Second, $Expected)
        Mock Get-WindowsOptionalFeature {
            [pscustomobject]@{ FeatureName = 'IIS-ASPNET'; State = $First }
            [pscustomobject]@{ FeatureName = 'IIS-ASPNET45'; State = $Second }
        }
        $result = Get-TSxAspNetFeatures
        $result.Status | Should -Be $Expected
        $result.Features[0].State | Should -Be $First
        $result.Features[1].State | Should -Be $Second
        $result.Issues.Count | Should -Be 0
    }

    It 'treats a pending or missing feature as unknown' {
        Mock Get-WindowsOptionalFeature { [pscustomobject]@{ FeatureName = 'IIS-ASPNET'; State = 'EnablePending' } }
        $result = Get-TSxAspNetFeatures
        $result.Status | Should -Be 'Unknown'
        $result.Features[0].State | Should -Be 'Unknown'
        $result.Features[1].State | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'EnablePending'
    }

    It 'reports an enabled feature while retaining an unknown second feature as a gap' {
        Mock Get-WindowsOptionalFeature { [pscustomobject]@{ FeatureName = 'IIS-ASPNET'; State = 'Enabled' } }
        $result = Get-TSxAspNetFeatures
        $result.Status | Should -Be 'Enabled'
        $result.Features[1].State | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'IIS-ASPNET45'
    }

    It 'reports feature query failure rather than assuming ASP.NET is disabled' {
        Mock Get-WindowsOptionalFeature { throw 'DISM access denied' }
        $result = Get-TSxAspNetFeatures
        $result.Status | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'DISM access denied'
    }

    It 'reports malformed feature results as unknown' {
        Mock Get-WindowsOptionalFeature { [pscustomobject]@{ FeatureName = 'IIS-ASPNET' }; [pscustomobject]@{} }
        $result = Get-TSxAspNetFeatures
        $result.Status | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'IIS-ASPNET'
    }
}

Describe 'Forms Authentication system presence' {
    BeforeEach {
        Mock Test-Path { $false }
        Mock Test-TSxFormsAuthenticationModule { $true }
    }

    It 'detects Forms Authentication in each standard framework and bitness location' -TestCases @(
        @{ Root = 'Framework'; Runtime = 'v2.0.50727' }
        @{ Root = 'Framework'; Runtime = 'v4.0.30319' }
        @{ Root = 'Framework64'; Runtime = 'v2.0.50727' }
        @{ Root = 'Framework64'; Runtime = 'v4.0.30319' }
    ) {
        param($Root, $Runtime)
        $expected = Join-Path $env:windir "Microsoft.NET\$Root\$Runtime\System.Web.dll"
        Mock Test-Path { $LiteralPath -eq $expected }
        $result = Get-TSxFormsAuthentication
        $result.Status | Should -Be 'Present'
        $result.Files | Should -Be @($expected)
        $result.Issues.Count | Should -Be 0
    }

    It 'includes discovered GAC copies once without depending on application settings' {
        $gac = 'C:\Windows\Microsoft.NET\assembly\GAC_64\System.Web\v4.0_4.0.0.0__b03f5f7f11d50a3a\System.Web.dll'
        Mock Test-Path { $LiteralPath -eq $gac }
        $result = Get-TSxFormsAuthentication -AdditionalPaths @($gac, $gac)
        $result.Status | Should -Be 'Present'
        $result.Files.Count | Should -Be 1
        Should -Invoke Test-TSxFormsAuthenticationModule -Times 1 -Exactly -ParameterFilter { $Path -eq $gac }
    }

    It 'stops after the first verified match because only system presence is needed' {
        Mock Test-Path { $true }
        $result = Get-TSxFormsAuthentication
        $result.Status | Should -Be 'Present'
        $result.Files.Count | Should -Be 1
        Should -Invoke Test-TSxFormsAuthenticationModule -Times 1 -Exactly
    }

    It 'reports not found only after a successful check without module evidence' {
        $result = Get-TSxFormsAuthentication
        $result.Status | Should -Be 'NotFound'
        $result.Files.Count | Should -Be 0
        $result.Issues.Count | Should -Be 0
        Should -Invoke Test-TSxFormsAuthenticationModule -Times 0
    }

    It 'does not treat a file without the Forms Authentication type as positive evidence' {
        Mock Test-Path { $LiteralPath -like '*Framework\v4.0.30319\System.Web.dll' }
        Mock Test-TSxFormsAuthenticationModule { $false }
        (Get-TSxFormsAuthentication).Status | Should -Be 'NotFound'
    }

    It 'reports unreadable metadata as unknown and sanitizes exception contents' {
        Mock Test-Path { $LiteralPath -like '*Framework\v4.0.30319\System.Web.dll' }
        Mock Test-TSxFormsAuthenticationModule { throw 'sensitive fixture error' }
        $result = Get-TSxFormsAuthentication
        $result.Status | Should -Be 'Unknown'
        $result.Issues.Count | Should -Be 1
        $result.Issues[0] | Should -Match 'Cannot inspect Forms Authentication'
        $result.Issues[0] | Should -Not -Match 'sensitive fixture error'
    }

    It 'reports file access failures as unknown instead of not found' {
        Mock Test-Path { throw 'Access denied' }
        $result = Get-TSxFormsAuthentication
        $result.Status | Should -Be 'Unknown'
        $result.Issues.Count | Should -Be 4
    }

    It 'preserves presence evidence even when discovery was incomplete' {
        Mock Test-Path { $LiteralPath -like '*Framework\v4.0.30319\System.Web.dll' }
        $result = Get-TSxFormsAuthentication -DiscoveryIssues @('GAC enumeration failed')
        $result.Status | Should -Be 'Present'
        $result.Issues | Should -Contain 'GAC enumeration failed'
    }

    It 'does not claim absence after an incomplete file inventory' {
        $result = Get-TSxFormsAuthentication -DiscoveryIssues @('GAC enumeration failed')
        $result.Status | Should -Be 'Unknown'
        $result.Issues | Should -Contain 'GAC enumeration failed'
    }
}

Describe 'Forms Authentication metadata inspection' {
    It 'finds the actual FormsAuthenticationModule in the installed System.Web assembly without activating it' {
        $path = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\System.Web.dll'
        if (-not (Test-Path -LiteralPath $path)) { Set-ItResult -Skipped -Because 'The standard 64-bit System.Web assembly is not installed.'; return }
        Test-TSxFormsAuthenticationModule -Path $path | Should -BeTrue
    }

    It 'rejects an assembly that does not contain FormsAuthenticationModule' {
        Test-TSxFormsAuthenticationModule -Path ([object].Assembly.Location) | Should -BeFalse
    }
}

Describe 'Process and follow-up event evidence' {
    It 'finds a Security 4688 shell launched directly by an IIS worker' {
        $event = New-TestProcessEvent '<Data Name="NewProcessName">C:\Windows\System32\cmd.exe</Data><Data Name="ParentProcessName">C:\Windows\System32\inetsrv\w3wp.exe</Data><Data Name="CommandLine">cmd.exe /c whoami</Data><Data Name="SubjectDomainName">DOMAIN</Data><Data Name="SubjectUserName">account</Data>'
        $result = Convert-TSxProcessEvent -Event $event -LogName Security
        $result.RecordId | Should -Be 42
        $result.CommandLine | Should -Be 'cmd.exe /c whoami'
        $result.User | Should -Be 'DOMAIN\account'
    }

    It 'finds Sysmon events and ignores unrelated parent processes' {
        $event = New-TestProcessEvent '<Data Name="Image">C:\Program Files\PowerShell\7\pwsh.exe</Data><Data Name="ParentImage">C:\Windows\System32\inetsrv\w3wp.exe</Data>'
        (Convert-TSxProcessEvent -Event $event -LogName 'Microsoft-Windows-Sysmon/Operational').Image | Should -Match 'pwsh.exe$'
        $event = New-TestProcessEvent '<Data Name="Image">C:\Windows\System32\cmd.exe</Data><Data Name="ParentImage">C:\Windows\explorer.exe</Data>'
        Convert-TSxProcessEvent -Event $event -LogName 'Microsoft-Windows-Sysmon/Operational' | Should -BeNullOrEmpty
    }

    It 'detects other executables started directly by IIS' {
        $event = New-TestProcessEvent '<Data Name="NewProcessName">C:\Tools\worker.exe</Data><Data Name="ParentProcessName">C:\Windows\System32\inetsrv\w3wp.exe</Data>'
        (Convert-TSxProcessEvent -Event $event -LogName Security).Image | Should -Be 'C:\Tools\worker.exe'
    }

    It 'reports missing parent process evidence' {
        $event = New-TestProcessEvent '<Data Name="NewProcessName">C:\Windows\System32\cmd.exe</Data>'
        { Convert-TSxProcessEvent -Event $event -LogName Security } | Should -Throw '*ParentProcessName/ProcessName*'
    }

    It 'identifies missing process fields and accepts the legacy parent field' {
        $event = New-TestProcessEvent '<Data Name="NewProcessName">-</Data><Data Name="ProcessName"> </Data>'
        { Convert-TSxProcessEvent -Event $event -LogName Security } | Should -Throw '*NewProcessName, ParentProcessName/ProcessName*'
        $event = New-TestProcessEvent '<Data Name="NewProcessName">C:\cmd.exe</Data><Data Name="ParentProcessName">-</Data><Data Name="ProcessName">C:\w3wp.exe</Data>'
        (Convert-TSxProcessEvent -Event $event -LogName Security).Image | Should -Be 'C:\cmd.exe'
    }

    It 'treats a missing optional Sysmon log as informational but preserves access errors' {
        Mock Get-WinEvent {
            throw [System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new('Log not found'), 'NoMatchingLogsFound,Microsoft.PowerShell.Commands.GetWinEventCommand',
                [System.Management.Automation.ErrorCategory]::ObjectNotFound, $LogName)
        }
        $result = Get-TSxAuditEvents -LogName 'Microsoft-Windows-Sysmon/Operational' -EventId 1 -StartTime ([datetime]'2026-12-01')
        $result.Availability | Should -Be 'NotPresent' -Because ($result.Issues -join '; ')
        $result.Issues.Count | Should -Be 0
        Mock Get-WinEvent { throw 'Access denied' }
        $result = Get-TSxAuditEvents -LogName 'Microsoft-Windows-Sysmon/Operational' -EventId 1 -StartTime ([datetime]'2026-12-01')
        $result.Availability | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'Access denied'
    }

    It 'reports a missing log as an issue' {
        Mock Get-WinEvent { throw 'Access denied or log missing' }
        $result = Get-TSxAuditEvents -LogName Security -EventId 4688 -StartTime (Get-Date).AddDays(-1)
        ($result.Issues -join "`n") | Should -Match 'Cannot read log'
        $result.Findings.Count | Should -Be 0
    }

    It 'reports incomplete retention and records a matching event' {
        $event = New-TestProcessEvent '<Data Name="Image">C:\Windows\System32\cmd.exe</Data><Data Name="ParentImage">C:\Windows\System32\inetsrv\w3wp.exe</Data>'
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            return $event
        }
        $result = Get-TSxAuditEvents -LogName 'Microsoft-Windows-Sysmon/Operational' -EventId 1 -StartTime ([datetime]'2026-12-01')
        $result.EventsExamined | Should -Be 1
        $result.Findings.Count | Should -Be 1
        ($result.Issues -join "`n") | Should -Match 'oldest retained event'
    }

    It 'summarizes unreadable events while retaining each record in detailed output' {
        $bad1 = New-TestProcessEvent '<Data Name="NewProcessName">C:\cmd.exe</Data>' -RecordId 10
        $bad2 = New-TestProcessEvent '<Data Name="NewProcessName">C:\cmd.exe</Data>' -RecordId 11
        $good = New-TestProcessEvent '<Data Name="NewProcessName">C:\cmd.exe</Data><Data Name="ParentProcessName">C:\w3wp.exe</Data>' -RecordId 12
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 3 } }
            if ($Oldest) { return $good }
            return @($bad1, $bad2, $good)
        }
        $eventLog = Get-TSxAuditEvents -LogName Security -EventId 4688 -StartTime ([datetime]'2026-12-01')
        @($eventLog.Issues | Where-Object { $_ -like 'Could not interpret*' }).Count | Should -Be 1
        ($eventLog.Issues -join "`n") | Should -Match 'Could not interpret 2 event'
        $eventLog.EventParseIssues.Count | Should -Be 2
        $eventLog.Findings.Count | Should -Be 1
        $report = New-TSxRemoteFailureReport -Server 'TEST' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.EventLogs = @($eventLog)
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $details = @($rows | Where-Object Type -eq 'Event parse error')
        $details.Count | Should -Be 2
        ($details.Details -join "`n") | Should -Match 'event 10:'
        ($details.Details -join "`n") | Should -Match 'event 11:'
    }

    It 'does not treat an absence of account or task creation events as a coverage gap' -TestCases @(
        @{ Kind = 'Account'; EventId = 4720 }
        @{ Kind = 'ScheduledTask'; EventId = 4698 }
    ) {
        param($Kind, $EventId)
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            if ($Oldest) { return [pscustomobject]@{ TimeCreated = [datetime]'2026-11-30' } }
        }
        $result = Get-TSxAuditEvents -LogName Security -EventId $EventId -StartTime ([datetime]'2026-12-01') -Kind $Kind
        $result.Findings.Count | Should -Be 0
        $result.Issues.Count | Should -Be 0
    }

    It 'preserves account and task event details' {
        $account = New-TestProcessEvent '<Data Name="TargetUserName">newuser</Data><Data Name="SubjectUserName">creator</Data>' -Id 4720
        $result = Convert-TSxCreationEvent -Event $account -LogName Security -Kind Account
        $result.EventId | Should -Be 4720
        $result.EventData.TargetUserName | Should -Be 'newuser'
        $result.EventData.SubjectUserName | Should -Be 'creator'
        $task = New-TestProcessEvent '<Data Name="TaskName">\Example</Data><Data Name="UserContext">DOMAIN\user</Data>' -Id 106
        $result = Convert-TSxCreationEvent -Event $task -LogName 'Microsoft-Windows-TaskScheduler/Operational' -Kind ScheduledTask
        $result.EventData.TaskName | Should -Be '\Example'
        $result.EventData.UserContext | Should -Be 'DOMAIN\user'
    }

    It 'reports missing creation-event data' {
        $event = New-TestProcessEvent '' -Id 4720
        { Convert-TSxCreationEvent -Event $event -LogName Security -Kind Account } | Should -Throw '*no event data*'
    }

    It 'rejects a reused parent PID and finds a current direct child' {
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{ ProcessId = 10; ParentProcessId = 1; Name = 'w3wp.exe'; CreationDate = [datetime]'2026-12-09T10:00:00'; ExecutablePath = 'C:\w3wp.exe'; CommandLine = '' }
                [pscustomobject]@{ ProcessId = 20; ParentProcessId = 10; Name = 'cmd.exe'; CreationDate = [datetime]'2026-12-09T09:00:00'; ExecutablePath = 'C:\cmd.exe'; CommandLine = 'old' }
                [pscustomobject]@{ ProcessId = 21; ParentProcessId = 10; Name = 'powershell.exe'; CreationDate = [datetime]'2026-12-09T11:00:00'; ExecutablePath = 'C:\powershell.exe'; CommandLine = 'new' }
                [pscustomobject]@{ ProcessId = 22; ParentProcessId = 10; Name = 'worker.exe'; CreationDate = [datetime]'2026-12-09T11:00:00'; ExecutablePath = 'C:\worker.exe'; CommandLine = 'worker' }
            )
        }
        $result = @(Get-TSxLiveShells)
        $result.Count | Should -Be 2
        $result[0].ProcessId | Should -Be 21
        $result[1].ProcessId | Should -Be 22
    }
}

Describe 'Assessment integration' {
    BeforeEach {
        Mock Get-CimInstance { [pscustomobject]@{ Caption = 'Microsoft Windows Server 2025 Standard'; Version = '10.0.26100' } } -ParameterFilter { $ClassName -eq 'Win32_OperatingSystem' }
        Mock Get-ItemProperty { [pscustomobject]@{ CurrentBuildNumber = '26100' } }
        Mock Test-Path {
            if ($Path -like '*W3SVC') { return $true }
            return $LiteralPath -match '\\Framework$|\\Framework\\v4\.0\.30319\\System\.Web\.dll$'
        }
        Mock Get-TSxWebFileAssessment {
            [pscustomobject]@{ Path = $Path; Version = '4.8.9366.0'; FixedVersion = '4.8.9366.0'; Status = $script:fileStatus }
        }
        Mock Get-TSxIisPlatform { [pscustomobject]@{ Version = '10.0'; VersionStatus = 'Known'; ServiceStatus = 'Running'; Legacy = $false; Issues = @() } }
        Mock Get-TSxAspNetFeatures { [pscustomobject]@{ Status = 'Enabled'; Features = @(); Issues = @() } }
        Mock Get-TSxFormsAuthentication { [pscustomobject]@{ Status = 'NotFound'; Files = @(); Issues = @() } }
        Mock Get-TSxAuditEvents {
            $findings = if ($EventId -eq 4688 -and $script:foundShell) { @([pscustomobject]@{ Image = 'cmd.exe' }) } else { @() }
            [pscustomobject]@{ Log = $LogName; EventId = $EventId; Enabled = $true; OldestRetainedEvent = $null; EventsExamined = 0; Issues = @('No events'); Findings = $findings }
        }
        Mock Get-TSxLiveShells {
            if ($script:foundLive) { [pscustomobject]@{ Image = 'cmd.exe' } }
        }
        Mock Get-TSxHttpErrEvidence { [pscustomobject]@{ Findings = @(); Issues = @() } }
        Mock Get-TSxLoadedSystemWeb { [pscustomobject]@{ WorkersExamined = 0; Files = @(); Issues = @() } }
        Mock Get-TSxPersistenceEvidence { [pscustomobject]@{ Findings = @(); Issues = @() } }
        Mock Get-TSxPendingReboot { [pscustomobject]@{ Status = 'No'; Reasons = @(); Issues = @() } }
        Mock Get-TSxIisLogDirectories { [pscustomobject]@{ Paths = @(); Issues = @() } }
        Mock Get-TSxIisLogEvidence {
            $findings = @(if ($script:foundRequest) { [pscustomobject]@{ HttpStatus = '200' } })
            [pscustomobject]@{ Directories = @(); FilesScanned = 1; Issues = @(); Findings = $findings }
        }
        $script:foundShell = $false
        $script:foundLive = $false
        $script:foundRequest = $false
    }

    It 'passes QuickMode only to IIS file selection while retaining other checks' -TestCases @(
        @{ Enabled = $true }
        @{ Enabled = $false }
    ) {
        param($Enabled)
        $script:fileStatus = 'UpdatedOnDisk'
        $start = [datetime]'2026-12-01'
        $null = & $script:assessment -Since $start -QuickMode:$Enabled
        Should -Invoke Get-TSxIisLogEvidence -Times 1 -Exactly -ParameterFilter { [bool]$QuickMode -eq $Enabled -and $StartTime -eq $start }
        Should -Invoke Get-TSxHttpErrEvidence -Times 1 -Exactly -ParameterFilter { $StartTime -eq $start }
        Should -Invoke Get-TSxAuditEvents -Times 2 -Exactly
        Should -Invoke Get-TSxLoadedSystemWeb -Times 1 -Exactly
    }

    It 'reports vulnerable and updated files without claiming runtime patch verification' {
        $script:fileStatus = 'BelowFixedVersion'
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'PotentiallyVulnerable'
        $result.ShellStatus | Should -Be 'NoDirectChildFoundNotProofOfSafety'
        $result.EventLogs.Count | Should -Be 2
        $result.FollowUp.Status | Should -Be 'NotRunNoInitialFinding'
        $result.FollowUp.EventLogs.Count | Should -Be 0
        $result.Persistence.Findings.Count | Should -Be 0
        Should -Invoke Get-TSxPersistenceEvidence -Times 0 -Exactly
        Should -Invoke Get-TSxAuditEvents -Times 0 -Exactly -ParameterFilter { $EventId -in @(4720, 4698, 106) }
        $script:fileStatus = 'UpdatedOnDisk'
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'UpdatedOnDiskVerifyRestart'
    }

    It 'collects product and UBR and exports the new assessment' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-ItemProperty {
            if ($Path -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'WinNT' } }
            else { [pscustomobject]@{ CurrentBuildNumber = '26100'; UBR = 10251 } }
        }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.OperatingSystem.Name | Should -Be 'Microsoft Windows Server 2025 Standard'
        $result.OperatingSystem.Version | Should -Be '10.0.26100'
        $result.IIS105519.Status | Should -Be 'BuildUpdatedVerifyRestart'
        $result.IIS105519.MinimumUBR | Should -Be 10187
        $report = New-TSxRemoteFailureReport -Server Test -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.IIS105519 = $result.IIS105519
        $row = @(ConvertTo-TSxReportRows -Reports @($report) | Where-Object Type -eq 'CVE-2026-105519 build')[0]
        $row.Item | Should -Be 'BuildUpdatedVerifyRestart'
        $row.Details | Should -Match 'product type: WinNT'
    }

    It 'preserves OS information collection errors without aborting other checks' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-CimInstance { throw 'OS query access denied' } -ParameterFilter { $ClassName -eq 'Win32_OperatingSystem' }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.OperatingSystem.Name | Should -Be 'Unknown'
        $result.OperatingSystem.Version | Should -Be 'Unknown'
        ($result.PlatformIssues -join "`n") | Should -Match 'Cannot read Windows operating system information: OS query access denied'
        $result.ExposureStatus | Should -Be 'UpdatedOnDiskVerifyRestart'
    }

    It 'checks Forms Authentication even when the ASP.NET IIS features are disabled' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-TSxAspNetFeatures { [pscustomobject]@{ Status = 'Disabled'; Features = @(); Issues = @() } }
        Mock Get-TSxFormsAuthentication {
            [pscustomobject]@{ Status = 'Present'; Files = @('C:\Windows\Microsoft.NET\Framework\v4.0.30319\System.Web.dll'); Issues = @() }
        }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.FormsAuthentication.Status | Should -Be 'Present'
        $result.AspNetFeatures.Status | Should -Be 'Disabled'
        $result.FollowUp.Status | Should -Be 'NotRunNoInitialFinding'
        Should -Invoke Get-TSxFormsAuthentication -Times 1 -Exactly -ParameterFilter {
            @($AdditionalPaths | Where-Object { $_ -like '*Framework\v4.0.30319\System.Web.dll' }).Count -eq 1
        }
    }

    It 'reports missing UBR and unavailable IIS registration as unknown without throwing' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-ItemProperty {
            if ($Path -like '*ProductOptions') { [pscustomobject]@{ ProductType = 'WinNT' } }
            else { [pscustomobject]@{ CurrentBuildNumber = '26100' } }
        }
        Mock Test-Path { throw 'IIS registration inaccessible' }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.IIS105519.Status | Should -Be 'Unknown'
        $result.PlatformIssues | Should -Match 'IIS registration inaccessible'
    }

    It 'reports an unreadable file as unknown' {
        Mock Get-TSxWebFileAssessment { throw 'access denied' }
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'Unknown'
        $result.PlatformIssues | Should -Match 'access denied'
    }

    It 'includes platform checks and their errors without changing the file assessment' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-TSxIisPlatform { [pscustomobject]@{ Version = $null; VersionStatus = 'Unknown'; ServiceStatus = 'Running'; Legacy = $null; Issues = @('IIS version access denied') } }
        Mock Get-TSxAspNetFeatures { [pscustomobject]@{ Status = 'Unknown'; Features = @(); Issues = @('ASP.NET feature access denied') } }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.ExposureStatus | Should -Be 'UpdatedOnDiskVerifyRestart'
        $result.IisPlatform.VersionStatus | Should -Be 'Unknown'
        $result.AspNetFeatures.Status | Should -Be 'Unknown'
        ($result.Coverage.Gaps -join "`n") | Should -Match 'IIS version access denied'
        ($result.Coverage.Gaps -join "`n") | Should -Match 'ASP.NET feature access denied'
    }

    It 'does not trigger follow-up for an old loaded module alone' {
        $script:fileStatus = 'UpdatedOnDisk'
        Mock Get-TSxLoadedSystemWeb {
            [pscustomobject]@{ WorkersExamined = 1; Files = @([pscustomobject]@{ Status = 'OlderModuleReported' }); Issues = @() }
        }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.FollowUp.Status | Should -Be 'NotRunNoInitialFinding'
        Should -Invoke Get-TSxPersistenceEvidence -Times 0 -Exactly
        Should -Invoke Get-TSxAuditEvents -Times 0 -Exactly -ParameterFilter { $EventId -in @(4720, 4698, 106) }
    }

    It 'passes the chosen start time to each historical source' {
        $script:fileStatus = 'UpdatedOnDisk'
        $script:foundShell = $true
        $since = [datetime]'2026-12-01'
        $result = & $script:assessment $since
        $result.SearchStart | Should -Be $since
        Should -Invoke Get-TSxAuditEvents -Times 2 -Exactly -ParameterFilter { $StartTime -eq $since -and $EventId -in @(4688, 1) }
        Should -Invoke Get-TSxIisLogEvidence -Times 1 -Exactly -ParameterFilter { $StartTime -eq $since }
        Should -Invoke Get-TSxHttpErrEvidence -Times 1 -Exactly -ParameterFilter { $StartTime -eq $since }
        Should -Invoke Get-TSxPersistenceEvidence -Times 1 -Exactly -ParameterFilter { $StartTime -eq $since }
    }

    It 'checks account and scheduled task events from the fixed start after a shell finding' {
        $script:fileStatus = 'UpdatedOnDisk'
        $script:foundShell = $true
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.FollowUp.Status | Should -Be 'Checked'
        $result.FollowUp.SearchStart | Should -Be ([datetime]'2026-12-01')
        $result.FollowUp.EventLogs.Count | Should -Be 3
        @($result.FollowUp.EventLogs.EventId) | Should -Be @(4720, 4698, 106)
        Should -Invoke Get-TSxAuditEvents -Times 3 -Exactly -ParameterFilter {
            $Kind -in @('Account', 'ScheduledTask') -and $StartTime -eq [datetime]'2026-12-01'
        }
    }

    It 'starts follow-up checks for a suspicious request even without a process event' {
        $script:fileStatus = 'UpdatedOnDisk'
        $script:foundRequest = $true
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ShellStatus | Should -Be 'NoDirectChildFoundNotProofOfSafety'
        $result.IisLogs.Findings.Count | Should -Be 1
        $result.FollowUp.Status | Should -Be 'Checked'
        $result.FollowUp.EventLogs.Count | Should -Be 3
    }

    It 'runs service, persistence, account and task follow-up for initial indicators' -TestCases @(
        @{ Source = 'HistoricalProcess' }
        @{ Source = 'LiveProcess' }
        @{ Source = 'IIS' }
        @{ Source = 'HTTPERR' }
    ) {
        param($Source)
        $script:fileStatus = 'UpdatedOnDisk'
        switch ($Source) {
            'HistoricalProcess' { $script:foundShell = $true }
            'LiveProcess' { $script:foundLive = $true }
            'IIS' { $script:foundRequest = $true }
            'HTTPERR' {
                Mock Get-TSxHttpErrEvidence { [pscustomobject]@{ Findings = @([pscustomobject]@{ HttpStatus = '400' }); Issues = @() } }
            }
        }
        Mock Get-TSxPersistenceEvidence { [pscustomobject]@{ Findings = @([pscustomobject]@{ Kind = 'ServiceInstalled' }); Issues = @() } }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.FollowUp.Status | Should -Be 'Checked'
        $result.FollowUp.EventLogs.Count | Should -Be 3
        $result.Persistence.Findings.Count | Should -Be 1
        Should -Invoke Get-TSxPersistenceEvidence -Times 1 -Exactly -ParameterFilter { $StartTime -eq [datetime]'2026-12-01' }
        Should -Invoke Get-TSxAuditEvents -Times 3 -Exactly -ParameterFilter { $EventId -in @(4720, 4698, 106) }
    }

    It 'retains persistence collection errors when follow-up runs' {
        $script:fileStatus = 'UpdatedOnDisk'
        $script:foundShell = $true
        Mock Get-TSxPersistenceEvidence { [pscustomobject]@{ Findings = @(); Issues = @('Service history access denied') } }
        $result = & $script:assessment ([datetime]'2026-12-01')
        $result.FollowUp.Status | Should -Be 'Checked'
        ($result.Coverage.Gaps -join "`n") | Should -Match 'Service history access denied'
    }
}

Describe 'IIS log request detection' {
    BeforeEach {
        $script:root = Join-Path $TestDrive 'iis'
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
        $separator = [char]0x2028
        $leftQuote = [char]0x201c
        $rightQuote = [char]0x201d
        $script:payload = "/:${rightQuote},1)${separator}#If+P=0${separator}r.Write(CreateObject(${leftQuote}WScript.Shell${rightQuote}).Exec(${leftQuote}cmd+${rightQuote}&Chr(47)&${leftQuote}c+whoami${rightQuote}))"
        $script:header = '#Fields: date time s-ip cs-method cs-uri-stem cs-uri-query s-port c-ip sc-status'
        $script:logPath = Join-Path $script:root 'u_ex261209.log'
    }

    It 'selects QuickMode files by either inclusive timestamp and preserves non-QuickMode selection' -TestCases @(
        @{ Created = '2026-12-01'; Modified = '2026-11-30T23:59:59'; Enabled = $true; Expected = 1 }
        @{ Created = '2015-12-01'; Modified = '2026-12-01'; Enabled = $true; Expected = 1 }
        @{ Created = '2026-12-02'; Modified = '2026-12-02'; Enabled = $true; Expected = 1 }
        @{ Created = '2026-11-30T23:59:59'; Modified = '2026-11-30T23:59:59'; Enabled = $true; Expected = 0 }
        @{ Created = '2025-01-01'; Modified = '2025-01-01'; Enabled = $false; Expected = 1 }
        @{ Created = '2015-12-01'; Modified = '2026-12-01'; Enabled = $false; Expected = 0 }
    ) {
        param($Created, $Modified, $Enabled, $Expected)
        $script:logMetadata = [pscustomobject]@{
            FullName = $script:logPath; CreationTime = [datetime]$Created; LastWriteTime = [datetime]$Modified
        }
        Mock Get-ChildItem { $script:logMetadata }
        Mock Open-TSxReadOnlyTextFile {
            [IO.StringReader]::new(($script:header,
                '2026-12-08 23:59:59 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200',
                '2026-12-09 00:00:00 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200') -join "`n")
        }
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z') -QuickMode:$Enabled
        $result.FilesScanned | Should -Be $Expected
        $result.Findings.Count | Should -Be $Expected
        $result.QuickMode | Should -Be $Enabled
        Should -Invoke Open-TSxReadOnlyTextFile -Times $Expected -Exactly -ParameterFilter { $Path -eq $script:logPath }
        if ($Expected -eq 1) { $result.Findings[0].LineNumber | Should -Be 3 }
        if ($Enabled) {
            $result.FilesSkippedQuickMode | Should -Be (1 - $Expected)
            $result.FilesSkippedBeforeCutoff | Should -Be 0
            $report = New-TSxRemoteFailureReport -Server Test -StartTime ([datetime]'2026-12-01') -Message 'test'
            $report.IisLogs = $result
            $coverage = Get-TSxCoverage -Report $report
            ($coverage.Limitations -join "`n") | Should -Match 'QuickMode selects IIS log files created or modified on or after 1 December 2026'
            ($coverage.Limitations -join "`n") | Should -Not -Match 'before 1 December 2016'
            $row = @(ConvertTo-TSxReportRows -Reports @($report) | Where-Object Type -eq 'IIS log coverage')[0]
            $row.Details | Should -Match "Files skipped by QuickMode: $(1 - $Expected)"
            $row.Details | Should -Not -Match 'before 2016-12-01'
        }
    }

    It 'records heuristic path variants but not an ordinary encoded character' {
        @(
            $script:header
            '2026-12-10 10:00:00 192.0.2.2 GET /admin/%252e%252e%252fprivate - 80 192.0.2.1 200'
            '2026-12-10 10:00:01 192.0.2.2 GET /hello%20world - 80 192.0.2.1 200'
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z')
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].Indicators | Should -Match 'CVE-2026-105519 heuristic'
        $result.Findings[0].RawLine | Should -Match '%252e'
    }

    It 'detects the reported request with Unicode line separators and HTTP 200' {
        @(
            $script:header
            "2026-12-09 10:43:15 192.0.2.2 GET $($script:payload) - 80 192.0.2.1 200"
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z')
        $result.Issues.Count | Should -Be 0
        $result.FilesScanned | Should -Be 1
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].HttpStatus | Should -Be '200'
        $result.Findings[0].ClientIP | Should -Be '192.0.2.1'
        $result.Findings[0].LineNumber | Should -Be 2
        $result.Findings[0].RawLine | Should -Match 'WScript\.Shell'
    }

    It 'reports aggregate progress without listing log files while retaining finding paths' {
        $script:hostMessages = [System.Collections.Generic.List[string]]::new()
        $script:progressMessages = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:hostMessages.Add([string]$Object) }
        Mock Write-Progress { if ($Status) { $script:progressMessages.Add([string]$Status) } }
        $progressRoot = Join-Path $TestDrive 'iis-progress-only'
        New-Item -ItemType Directory -Path $progressRoot -Force | Out-Null
        $logPath = Join-Path $progressRoot 'u_ex261209.log'
        @(
            $script:header
            '2026-12-09 10:43:15 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200'
        ) + @('# comment') * 10000 | Set-Content -LiteralPath $logPath -Encoding UTF8
        $otherPath = Join-Path $progressRoot 'other.log'
        @($script:header, '2026-12-09 10:43:16 192.0.2.2 GET /default.aspx - 80 192.0.2.1 200') |
            Set-Content -LiteralPath $otherPath -Encoding UTF8

        $result = Get-TSxIisLogEvidence -Directories @($progressRoot) -StartTime ([datetime]'2026-12-09T00:00:00Z')
        $script:hostMessages.Count | Should -Be 2
        ($script:hostMessages -join "`n") | Should -Match 'Processed 2 of 2 files; 2 rows examined'
        ((@($script:hostMessages) + @($script:progressMessages)) -join "`n") | Should -Not -Match 'u_ex261209\.log|other\.log'
        ($script:progressMessages -join "`n") | Should -Match '10000 lines'
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].Path | Should -Be $logPath
    }

    It 'detects encoded variants and excludes old and benign requests' {
        $encoded = [System.Net.WebUtility]::UrlEncode($script:payload)
        @(
            $script:header
            "2026-12-01 10:43:15 192.0.2.2 GET $encoded - 80 192.0.2.1 200"
            "2026-12-09 10:43:15 192.0.2.2 GET $encoded - 80 192.0.2.1 404"
            '2026-12-09 10:43:16 192.0.2.2 GET /default.aspx - 80 192.0.2.1 200'
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-05T00:00:00Z')
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].HttpStatus | Should -Be '404'
    }

    It 'excludes requests before the local 1 December cutoff and includes the boundary' {
        $start = [datetime]::SpecifyKind([datetime]'2026-12-01', [DateTimeKind]::Local)
        $utc = $start.ToUniversalTime()
        @(
            $script:header
            "$($utc.AddSeconds(-1).ToString('yyyy-MM-dd HH:mm:ss')) 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200"
            "$($utc.ToString('yyyy-MM-dd HH:mm:ss')) 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200"
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime $start
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].LineNumber | Should -Be 3
    }

    It 'detects shell and related tool references in paths and queries' -TestCases @(
        @{ Request = '/run.aspx?tool=PoWeRsHeLl.ExE' }
        @{ Request = '/CMD.exe' }
        @{ Request = '/run.aspx?tool=WSH.EXE' }
        @{ Request = '/run.aspx?tool=wscript.exe' }
        @{ Request = '/run.aspx?tool=cscript.exe' }
        @{ Request = '/run.aspx?tool=pwsh.exe' }
        @{ Request = '/run.aspx?tool=whoami.exe' }
        @{ Request = '/run.aspx?tool=mshta.exe' }
        @{ Request = '/run.aspx?tool=rundll32.exe' }
        @{ Request = '/run.aspx?tool=regsvr32.exe' }
        @{ Request = '/run.aspx?command=cmd+/c+whoami' }
        @{ Request = '/run.aspx?command=powershell+-EncodedCommand+example' }
        @{ Request = '/run.aspx?command=pwsh+-Command+Get-Date' }
        @{ Request = '/run.aspx?command=cscript+test.vbs' }
        @{ Request = '/run.aspx?command=wscript+//B+test.js' }
        @{ Request = '/run.aspx?command=whoami+/all' }
        @{ Request = '/run.aspx?command=sh+-c+id' }
        @{ Request = '/run.aspx?code=CreateObject("Shell.Application")' }
        @{ Request = '/run.aspx?code=WScript.Shell' }
        @{ Request = '/run.aspx?command=%2570owershell%252eexe' }
        @{ Request = '/run.aspx?command=%u0063md%u002eexe' }
    ) {
        param($Request)
        @(
            $script:header
            "2026-12-09 10:43:15 192.0.2.2 GET $Request - 80 192.0.2.1 200"
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z')
        $result.Findings.Count | Should -Be 1
        $result.Issues.Count | Should -Be 0
    }

    It 'does not flag ordinary shell-related words or longer unrelated filenames' -TestCases @(
        @{ Request = '/help/powershell.html' }
        @{ Request = '/shop/shell.aspx' }
        @{ Request = '/run.aspx?name=mycmd.exe' }
        @{ Request = '/run.aspx?name=powershell.example' }
        @{ Request = '/run.aspx?name=wscript.shellfish' }
    ) {
        param($Request)
        Test-TSxShellRequest -Request $Request | Should -BeFalse
    }

    It 'continues scanning when a request contains an invalid Unicode escape' {
        @(
            $script:header
            '2026-12-09 10:43:14 192.0.2.2 GET /%uD800 - 80 192.0.2.1 200'
            "2026-12-09 10:43:15 192.0.2.2 GET $($script:payload) - 80 192.0.2.1 200"
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z')
        $result.Issues.Count | Should -Be 0
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].LineNumber | Should -Be 3
    }

    It 'reports missing fields and unavailable folders' {
        @('#Fields: date time sc-status', '2026-12-09 10:43:15 200') | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root, (Join-Path $TestDrive 'missing')) -StartTime (Get-Date).AddDays(-1)
        ($result.Issues -join "`n") | Should -Match 'Missing W3C cs-uri-stem'
        ($result.Issues -join "`n") | Should -Match 'Cannot enumerate IIS logs'
    }

    It 'preserves suspicious entries with unknown timestamps and warns about them' {
        @(
            $script:header
            "invalid invalid 192.0.2.2 GET $($script:payload) - 80 192.0.2.1 200"
        ) | Set-Content -LiteralPath $script:logPath -Encoding UTF8
        $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime (Get-Date).AddDays(-1)
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].TimeUtc | Should -BeNullOrEmpty
        ($result.Issues -join "`n") | Should -Match 'Cannot determine the UTC timestamp'
    }

    It 'discovers configured custom IIS log directories and warns about non-W3C logs' {
        $configPath = Join-Path $TestDrive 'applicationHost.config'
        '<configuration><system.applicationHost><sites><siteDefaults><logFile directory="C:\DefaultLogs" /></siteDefaults><site name="site"><logFile directory="D:\CustomLogs" logFormat="IIS" /></site></sites></system.applicationHost></configuration>' |
            Set-Content -LiteralPath $configPath -Encoding UTF8
        $result = Get-TSxIisLogDirectories -ConfigPath $configPath
        $result.Paths | Should -Contain 'C:\DefaultLogs'
        $result.Paths | Should -Contain 'D:\CustomLogs'
        $result.Issues | Should -Match 'only W3C logs'
    }

    It 'still checks the default location when IIS configuration cannot be read' {
        $result = Get-TSxIisLogDirectories -ConfigPath (Join-Path $TestDrive 'missing.config')
        $result.Paths | Should -Contain (Join-Path $env:SystemDrive 'inetpub\logs\LogFiles')
        $result.Issues | Should -Match 'Cannot read IIS log configuration'
    }

    It 'reads an active log shared by a writer without changing its contents' {
        $content = "$($script:header)`r`n2026-12-09 10:43:15 192.0.2.2 GET /cmd.exe - 80 192.0.2.1 200`r`n"
        [IO.File]::WriteAllText($script:logPath, $content)
        $writer = [IO.FileStream]::new($script:logPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime ([datetime]'2026-12-09T00:00:00Z')
            $result.Findings.Count | Should -Be 1
            $result.Issues.Count | Should -Be 0
        } finally { $writer.Dispose() }
        [IO.File]::ReadAllText($script:logPath) | Should -Be $content
    }

    It 'reports an exclusive file lock rather than treating the log as clean' {
        [IO.File]::WriteAllText($script:logPath, 'locked')
        $writer = [IO.FileStream]::new($script:logPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $result = Get-TSxIisLogEvidence -Directories @($script:root) -StartTime (Get-Date).AddDays(-1)
            $result.Issues | Should -Match 'Cannot read IIS log'
            $result.FilesScanned | Should -Be 0
        } finally { $writer.Dispose() }
    }
}

Describe 'Pending restart detection' {
    BeforeEach {
        Mock Test-Path { $false }
        Mock Get-ItemProperty { [pscustomobject]@{} }
    }

    It 'detects Windows Update and servicing restart markers' {
        Mock Test-Path { $true }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Yes'
        $result.Reasons.Count | Should -Be 2
    }

    It 'detects pending file operations' {
        Mock Get-ItemProperty { [pscustomobject]@{ PendingFileRenameOperations = @('\??\C:\old.dll', '\??\C:\new.dll') } }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Yes'
        $result.Reasons | Should -Match 'File replacements'
    }

    It 'returns no when all checks succeeded without markers' {
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'No'
        $result.Issues.Count | Should -Be 0
    }

    It 'reports unknown when checks fail without a known pending restart' {
        Mock Get-ItemProperty { throw 'Access denied' }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Unknown'
        $result.Issues | Should -Match 'Access denied'
    }

    It 'preserves a known pending restart when another check fails' {
        Mock Test-Path { $true }
        Mock Get-ItemProperty { throw 'Access denied' }
        $result = Get-TSxPendingReboot
        $result.Status | Should -Be 'Yes'
        $result.Issues | Should -Match 'Access denied'
    }
}

Describe 'Color-coded explanatory summary' {
    BeforeEach {
        $script:messages = [System.Collections.Generic.List[object]]::new()
        Mock Write-Host { $script:messages.Add([pscustomobject]@{ Text = [string]$Object; Color = $ForegroundColor }) }
        $script:report = [pscustomobject]@{
            ComputerName = 'SERVER01'; ExposureStatus = 'UpdatedOnDiskVerifyRestart'
            OperatingSystem = [pscustomobject]@{ Name = 'Microsoft Windows Server 2025 Standard'; Version = '10.0.26100' }
            IIS105519 = [pscustomobject]@{ Status = 'BuildUpdatedVerifyRestart'; OSBuild = 26100; UBR = 34034; ProductType = 'ServerNT'; MinimumUBR = 33922; Note = 'Verify servicing and restart requirements.' }
            IisPlatform = [pscustomobject]@{ Version = '10.0'; VersionStatus = 'Known'; ServiceStatus = 'Running'; Legacy = $false; Issues = @() }
            AspNetFeatures = [pscustomobject]@{ Status = 'Enabled'; Features = @([pscustomobject]@{ Name = 'IIS-ASPNET45'; State = 'Enabled' }); Issues = @() }
            FormsAuthentication = [pscustomobject]@{ Status = 'NotFound'; Files = @(); Issues = @() }
            ShellStatus = 'NoDirectChildFoundNotProofOfSafety'; SearchStart = [datetime]'2026-12-01'
            EventLogs = @(); LiveShells = @(); LiveProcessIssue = $null; PlatformIssues = @()
            IisLogs = [pscustomobject]@{ Findings = @(); Issues = @() }
            HttpErr = [pscustomobject]@{ Findings = @(); Issues = @() }
            LoadedSystemWeb = [pscustomobject]@{ WorkersExamined = 0; Files = @(); Issues = @() }
            Persistence = [pscustomobject]@{ Findings = @(); Issues = @() }
            Coverage = [pscustomobject]@{ Status = 'Observed data only'; Gaps = @(); Meaning = 'Not a clean bill of health.' }
            PendingReboot = [pscustomobject]@{ Status = 'No'; Reasons = @(); Issues = @() }
            FollowUp = [pscustomobject]@{ Status = 'NotRunNoInitialFinding'; SearchStart = $null; EventLogs = @() }
        }
    }

    It 'shows computer and OS information before the results title without inventing missing build data' -TestCases @(
        @{ Build = 26100; UBR = 34034; Expected = '26100.34034' }
        @{ Build = 26100; UBR = 0; Expected = '26100.0' }
        @{ Build = 26100; UBR = -1; Expected = '26100 (revision unknown)' }
        @{ Build = $null; UBR = $null; Expected = 'Unknown' }
    ) {
        param($Build, $UBR, $Expected)
        $script:report.IIS105519.OSBuild = $Build
        $script:report.IIS105519.UBR = $UBR
        Write-TSxNemesIISSummary -Report $script:report
        $lines = @($script:messages.Text | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $lines[0] | Should -Be 'Computer name: SERVER01'
        $lines[1] | Should -Be 'Operating system: Microsoft Windows Server 2025 Standard'
        $lines[2] | Should -Be 'OS version: 10.0.26100'
        $lines[3] | Should -Be "OS build: $Expected"
        $lines[4] | Should -Be ('=' * 60)
        $lines[5] | Should -Match 'IIS SECURITY TRIAGE - RESULTS FOR SERVER01'
    }

    It 'shows unknown OS information when target assessment failed' {
        $report = New-TSxRemoteFailureReport -Server REMOTE01 -StartTime ([datetime]'2026-12-01') -Message 'Connection failed'
        Write-TSxNemesIISSummary -Report $report
        $script:messages.Text | Should -Contain 'Computer name: REMOTE01'
        $script:messages.Text | Should -Contain 'Operating system: Unknown'
        $script:messages.Text | Should -Contain 'OS version: Unknown'
        $script:messages.Text | Should -Contain 'OS build: Unknown'
    }

    It 'separates both CVE assessments from shared evidence even when ASP.NET features are disabled' -TestCases @(
        @{ Exposure = 'UpdatedOnDiskVerifyRestart' }
        @{ Exposure = 'PotentiallyVulnerable' }
        @{ Exposure = 'Unknown' }
    ) {
        param($Exposure)
        $script:report.ExposureStatus = $Exposure
        $script:report.AspNetFeatures.Status = 'Disabled'
        $script:report.AspNetFeatures.Features = @(
            [pscustomobject]@{ Name = 'IIS-ASPNET'; State = 'Disabled' }
            [pscustomobject]@{ Name = 'IIS-ASPNET45'; State = 'Disabled' }
        )
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $script:messages.Text | Should -Contain 'IIS-ASPNET: Disabled'
        $script:messages.Text | Should -Contain 'IIS-ASPNET45: Disabled'
        $text | Should -Not -Match 'ASP.NET FRAMEWORK IIS FEATURES:'
        $firstStart = $text.IndexOf('--- CVE-2026-142748 (NemesIIS) ---')
        $secondStart = $text.IndexOf('--- CVE-2026-105519 (IIS path equivalence) ---')
        $sharedStart = $text.IndexOf('--- SHARED EVIDENCE, RESTART AND COVERAGE ---')
        $firstStart | Should -BeGreaterThan $text.IndexOf('IIS-ASPNET45: Disabled')
        $secondStart | Should -BeGreaterThan $firstStart
        $sharedStart | Should -BeGreaterThan $secondStart
        $first = $text.Substring($firstStart, $secondStart - $firstStart)
        $second = $text.Substring($secondStart, $sharedStart - $secondStart)
        $shared = $text.Substring($sharedStart)
        $first | Should -Match 'CHECKS: .NET Framework files on disk'
        $first | Should -Match 'CVE-2026-142748 UPDATE:'
        $first | Should -Match 'LOADED ASP.NET:'
        $first | Should -Not -Match 'CVE-2026-105519'
        $second | Should -Match 'CHECKS: Forms Authentication presence, Windows security update'
        $second | Should -Match 'CVE-2026-105519 VERIFY RESTART:'
        $second | Should -Match 'FORMS AUTHENTICATION: Not found in the checked ASP.NET Framework installations'
        $second | Should -Match 'do not prove an attack'
        $second | Should -Not -Match 'CVE-2026-142748|LOADED ASP.NET:'
        $shared | Should -Match 'RESTART:'
        $shared | Should -Match 'PROCESS:'
        $shared | Should -Match 'COVERAGE:'
        $shared | Should -Match 'No findings do not prove safety'
    }

    It 'colors all section headings and their dashed separator lines yellow' {
        Write-TSxNemesIISSummary -Report $script:report
        foreach ($heading in @('--- CVE-2026-142748 (NemesIIS) ---', '--- CVE-2026-105519 (IIS path equivalence) ---', '--- SHARED EVIDENCE, RESTART AND COVERAGE ---')) {
            $matches = @($script:messages | Where-Object Text -eq $heading)
            $matches.Count | Should -Be 1
            $index = $script:messages.IndexOf($matches[0])
            $script:messages[$index - 1].Text | Should -Match '^-{5,}$'
            $script:messages[$index + 1].Text | Should -Match '^-{5,}$'
            $script:messages[$index - 1].Color.ToString() | Should -Be 'Yellow'
            $script:messages[$index].Color.ToString() | Should -Be 'Yellow'
            $script:messages[$index + 1].Color.ToString() | Should -Be 'Yellow'
        }
    }

    It 'identifies the detailed CSV report by its full path' {
        $csvPath = 'C:\Toolkit\Detect-TSxNemesIIS+.csv'
        Write-TSxNemesIISSummary -Report $script:report -CsvPath $csvPath
        $script:messages.Text | Should -Contain "Detailed results (file versions, findings, and errors): $csvPath"
        $script:messages.Text | Should -Not -Contain 'The detailed report contains file versions, findings, and errors.'
    }

    It 'warns solely on Forms Authentication presence even with disabled IIS features and updated builds' {
        $script:report.AspNetFeatures.Status = 'Disabled'
        $script:report.FormsAuthentication = [pscustomobject]@{
            Status = 'Present'; Files = @('C:\Windows\Microsoft.NET\Framework64\v4.0.30319\System.Web.dll'); Issues = @()
        }
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'WARNING: Forms Authentication is present on this system'
        $text | Should -Match 'Presence alone does not prove that the vulnerability was used'
        $text | Should -Not -Match 'LIMIT:.*login and access-control'
        @($script:messages | Where-Object Text -like 'WARNING: Forms Authentication*')[0].Color.ToString() | Should -Be 'Yellow'
        $report = New-TSxRemoteFailureReport -Server Test -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.FormsAuthentication = $script:report.FormsAuthentication
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $warning = @($rows | Where-Object Type -eq 'Forms Authentication warning')
        $warning.Count | Should -Be 1
        $warning[0].Item | Should -Be 'Present'
        $warning[0].Details | Should -Match 'Framework64\\v4.0.30319\\System.Web.dll'
        $rows[0].Action | Should -Match 'Forms Authentication is present'
    }

    It 'reports an unknown Forms Authentication check without claiming it is absent' {
        $script:report.FormsAuthentication = [pscustomobject]@{ Status = 'Unknown'; Files = @(); Issues = @('Access denied') }
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'FORMS AUTHENTICATION: Unknown'
        $text | Should -Not -Match 'FORMS AUTHENTICATION: Not found'
    }

    It 'counts only each CVE indicator set and displays overlapping request details once' {
        $script:report.IisLogs.Findings = @(
            [pscustomobject]@{
                TimeUtc = [datetime]'2026-12-10T10:00:00Z'; ClientIP = '192.0.2.1'
                HttpStatus = '400'; Path = 'C:\logs\requests.log'; LineNumber = 1
                Indicators = 'CVE-2026-142748 exploit pattern'
            }
            [pscustomobject]@{
                TimeUtc = [datetime]'2026-12-10T10:00:01Z'; ClientIP = '192.0.2.1'
                HttpStatus = '400'; Path = 'C:\logs\requests.log'; LineNumber = 2
                Indicators = 'CVE-2026-105519 heuristic: encoded path traversal'
            }
            [pscustomobject]@{
                TimeUtc = [datetime]'2026-12-10T10:00:02Z'; ClientIP = '192.0.2.1'
                HttpStatus = '400'; Path = 'C:\logs\requests.log'; LineNumber = 3
                Indicators = 'CVE-2026-142748 exploit pattern; CVE-2026-105519 heuristic: path traversal'
            }
            [pscustomobject]@{
                TimeUtc = [datetime]'2026-12-10T10:00:03Z'; ClientIP = '192.0.2.1'
                HttpStatus = '200'; Path = 'C:\logs\requests.log'; LineNumber = 4
                Indicators = 'Command or process reference'
            }
        )
        $script:report.HttpErr.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-10T10:00:00Z'; ClientIP = '192.0.2.1'
            HttpStatus = '400'; Reason = 'BadRequest'; Path = 'C:\logs\httperr.log'; LineNumber = 1
            Indicators = 'CVE-2026-105519 heuristic: path traversal'
        })
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'CVE-2026-142748 REQUEST INDICATORS: IIS 2; HTTPERR 0\.'
        $text | Should -Match 'CVE-2026-105519 REQUESTS: IIS 2; HTTPERR 1 flagged for review\.'
        [regex]::Matches($text, [regex]::Escape('Log: C:\logs\requests.log, line: 3')).Count | Should -Be 1
        $text | Should -Match 'command references are not CVE-specific'
        $text | Should -Match 'does not confirm the command executed'
    }

    It 'keeps the title block yellow and colors update results independently of other findings' -TestCases @(
        @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = $null }
        @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = $null; OtherCveStatus = 'BelowFixedBuild' }
        @{ Exposure = 'PotentiallyVulnerable'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
        @{ Exposure = 'PotentiallyVulnerable'; Shell = 'SuspiciousDirectChildFound'; Color = 'Red' }
        @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'SuspiciousDirectChildFound'; Color = $null }
        @{ Exposure = 'Unknown'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Yellow' }
        @{ Exposure = 'Unknown'; Shell = 'SuspiciousDirectChildFound'; Color = 'Yellow' }
        @{ Exposure = 'IISNotDetected'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Yellow' }
        @{ Exposure = 'Unknown'; Shell = 'Unknown'; Color = 'Yellow' }
    ) {
        param($Exposure, $Shell, $Color, $OtherCveStatus)
        $script:report.ExposureStatus = $Exposure
        $script:report.ShellStatus = $Shell
        if ($OtherCveStatus) { $script:report.IIS105519.Status = $OtherCveStatus }
        Write-TSxNemesIISSummary -Report $script:report
        $header = @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0]
        $header.Color.ToString() | Should -Be 'Yellow'
        $headerIndex = $script:messages.IndexOf($header)
        $script:messages[$headerIndex - 1].Color.ToString() | Should -Be 'Yellow'
        $script:messages[$headerIndex + 1].Color.ToString() | Should -Be 'Yellow'
        $footer = @($script:messages | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Text) })[-1]
        $footer.Color.ToString() | Should -Be 'Yellow'
        $footer.Text | Should -Match '^=+ \(\\_/\)$'
        $footer.Text.Length | Should -Be $script:messages[$headerIndex - 1].Text.Length
        $updateMessage = @($script:messages | Where-Object Text -like 'CVE-2026-142748 UPDATE:*')[0]
        if ($Color) { $updateMessage.Color.ToString() | Should -Be $Color }
        else { $updateMessage.Color | Should -BeNullOrEmpty }
        $text = ($script:messages.Text -join "`n")
        if ($Shell -eq 'SuspiciousDirectChildFound') {
            $text | Should -Match 'Contact your security team'
            @($script:messages | Where-Object Text -like 'PROCESS: An executable*')[0].Color.ToString() | Should -Be 'Red'
        }
        elseif ($Shell -eq 'Unknown') { $text | Should -Match 'Shell activity is unknown' }
        else {
            $text | Should -Match 'do not prove the server is clean'
            @($script:messages | Where-Object Text -like 'PROCESS: No executable*')[0].Color | Should -BeNullOrEmpty
        }
        if ($Exposure -eq 'UpdatedOnDiskVerifyRestart') { $text | Should -Match 'server was restarted' }
    }

    It 'shows local accounts and tasks and warns about incomplete logs' {
        $script:report.ShellStatus = 'SuspiciousDirectChildFound'
        $script:report.FollowUp.Status = 'Checked'
        $script:report.FollowUp.SearchStart = [datetime]'2026-12-08'
        $script:report.EventLogs = @([pscustomobject]@{
            Log = 'Security'; EventId = 4688; Issues = @('Log is unavailable')
            Findings = @([pscustomobject]@{ Source = 'Security'; RecordId = 42; TimeCreated = [datetime]'2026-12-09T10:00:00'; Image = 'cmd.exe'; CommandLine = 'cmd.exe /c whoami' })
        })
        $script:report.Coverage.Gaps = @('Security: Log is unavailable')
        $script:report.FollowUp.EventLogs = @(
            [pscustomobject]@{ Kind = 'Account'; Issues = @(); Findings = @([pscustomobject]@{ EventData = [pscustomobject]@{ TargetUserName = 'newuser' }; TimeCreated = [datetime]'2026-12-09T10:01:00'; Source = 'Security'; RecordId = 43 }) }
            [pscustomobject]@{ Kind = 'ScheduledTask'; Issues = @(); Findings = @([pscustomobject]@{ EventData = [pscustomobject]@{ TaskName = '\Example' }; TimeCreated = [datetime]'2026-12-09T10:02:00'; Source = 'Security'; RecordId = 44 }) }
        )
        Write-TSxNemesIISSummary -Report $script:report
        $text = ($script:messages.Text -join "`n")
        $text | Should -Match 'cmd.exe /c whoami'
        $text | Should -Match 'newuser'
        $text | Should -Match '\\Example'
        $text | Should -Match 'Log is unavailable'
        $text | Should -Match 'domain controller logs'
    }

    It 'uses red for a suspicious HTTP 200 request without claiming command execution' {
        $script:report.IisLogs.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-09T10:43:15Z'; ClientIP = '192.0.2.1'
            HttpStatus = '200'; Path = 'C:\logs\test.log'; LineNumber = 3
            Indicators = 'Command or process reference'
        })
        $script:report.FollowUp.SearchStart = [datetime]'2026-12-08'
        $script:report.FollowUp.Status = 'Checked'
        Write-TSxNemesIISSummary -Report $script:report
        $header = @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0]
        $header.Color.ToString() | Should -Be 'Yellow'
        @($script:messages | Where-Object Text -like 'IIS LOG:*')[0].Color.ToString() | Should -Be 'Red'
        $text = ($script:messages.Text -join "`n")
        $text | Should -Match 'HTTP status: 200'
        $text | Should -Match 'does not confirm the command executed'
        $text | Should -Match 'C:\\logs\\test.log'
    }

    It 'explains a pending restart without claiming compromise' {
        $script:report.PendingReboot = [pscustomobject]@{ Status = 'Yes'; Reasons = @('Windows Update requires a restart'); Issues = @() }
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'A restart is pending'
        $text | Should -Match 'Windows Update requires a restart'
        $text | Should -Match 'not proof of an attack'
    }

    It 'warns when the newer CVE build is below threshold even if .NET is updated' {
        $script:report.IIS105519.Status = 'BelowFixedBuild'
        $script:report.IIS105519.OSBuild = 20348
        $script:report.IIS105519.UBR = 6016
        $script:report.IIS105519.MinimumUBR = 6019
        Write-TSxNemesIISSummary -Report $script:report
        @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0].Color.ToString() | Should -Be 'Yellow'
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'CVE-2026-105519 UPDATE REQUIRED: Windows 20348\.6016 is older than required 20348\.6019\.'
        $text | Should -Match 'NEXT STEP: Install the applicable Windows security update and restart\.'
        $text | Should -Not -Match 'BelowFixedBuild|product type|minimum UBR'
        @($script:messages | Where-Object Text -like 'CVE-2026-105519 UPDATE REQUIRED:*')[0].Color.ToString() | Should -Be 'Red'
    }

    It 'gives an explicit next step for uncertain updates without declaring protection' -TestCases @(
        @{ Status = 'HotpatchBuildVerifyUpdate'; Decision = 'VERIFY UPDATE'; Action = 'Verify that the applicable hotpatch is installed and active' }
        @{ Status = 'BuildUpdatedRestartPending'; Decision = 'RESTART REQUIRED'; Action = 'Restart and verify the installed security update' }
        @{ Status = 'Unknown'; Decision = 'UNKNOWN'; Action = 'Review the OS details and errors' }
    ) {
        param($Status, $Decision, $Action)
        $script:report.IIS105519.Status = $Status
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match "CVE-2026-105519 ${Decision}:"
        $text | Should -Match ([regex]::Escape("NEXT STEP: $Action"))
        $text | Should -Match 'CVE-2026-105519 REQUESTS: IIS 0; HTTPERR 0 flagged for review\.'
        $text | Should -Match 'FORMS AUTHENTICATION: Not found in the checked ASP.NET Framework installations'
        $text | Should -Not -Match 'server is safe|server is protected|not vulnerable'
    }

    It 'states that follow-up was not performed without implying the server is clean' {
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'Services, persistence, accounts and scheduled tasks were not checked'
        $text | Should -Match 'not proof of safety'
    }

    It 'shows installed version, feature state and legacy warning even with a finding' {
        $script:report.IisPlatform.Version = '8.5'
        $script:report.IisPlatform.ServiceStatus = 'Stopped'
        $script:report.IisPlatform.Legacy = $true
        $script:report.ExposureStatus = 'Unknown'
        Write-TSxNemesIISSummary -Report $script:report
        $text = $script:messages.Text -join "`n"
        $text | Should -Match 'IIS: Version 8\.5; W3SVC service: Stopped'
        $text | Should -Match 'IIS-ASPNET45: Enabled'
        $text | Should -Match 'WARNING: IIS 8\.5 or older'
        @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0].Color.ToString() | Should -Be 'Yellow'
        @($script:messages | Where-Object Text -like 'WARNING: IIS 8.5*')[0].Color.ToString() | Should -Be 'Red'
    }
}

Describe 'Evidence archives' {
    BeforeAll {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
    }

    It 'archives the reports and qualifying IIS logs without flattening site directories' {
        $root = Join-Path $TestDrive 'iis'
        $site1 = Join-Path $root 'W3SVC1'
        $site2 = Join-Path $root 'W3SVC2'
        New-Item -ItemType Directory -Path $site1, $site2 -Force | Out-Null
        $old = Join-Path $site1 'old.log'
        $recent = Join-Path $site1 'u_ex.log'
        $created = Join-Path $site2 'u_ex.log'
        foreach ($path in @($old, $recent, $created)) { Set-Content -LiteralPath $path -Value $path }
        $cutoff = [datetime]'2026-12-01'
        [IO.File]::SetCreationTime($old, $cutoff.AddDays(-2))
        [IO.File]::SetLastWriteTime($old, $cutoff.AddDays(-1))
        [IO.File]::SetCreationTime($recent, $cutoff.AddDays(-2))
        [IO.File]::SetLastWriteTime($recent, $cutoff)
        [IO.File]::SetCreationTime($created, $cutoff)
        [IO.File]::SetLastWriteTime($created, $cutoff.AddDays(-1))
        $csv = Join-Path $TestDrive 'report.csv'
        $log = Join-Path $TestDrive 'report.log'
        Set-Content -LiteralPath $csv -Value 'csv evidence'
        Set-Content -LiteralPath $log -Value 'run log'
        $report = [pscustomobject]@{ ComputerName = 'SERVER01'; IisLogs = [pscustomobject]@{ Directories = @($root, $site1) } }
        $previousWindir = $env:windir
        $windowsRoot = Join-Path $TestDrive 'windows'
        $frameworkDll = Join-Path $windowsRoot 'Microsoft.NET\Framework\v2.0.50727\Temporary ASP.NET Files\Root\legacy\compiled.dll'
        $framework64Dll = Join-Path $windowsRoot 'Microsoft.NET\Framework64\v4.0.30319\Temporary ASP.NET Files\Root\random\random\compiled.dll'
        New-Item -ItemType Directory -Path (Split-Path $frameworkDll), (Split-Path $framework64Dll) -Force | Out-Null
        Set-Content -LiteralPath $frameworkDll -Value 'framework assembly'
        Set-Content -LiteralPath $framework64Dll -Value 'framework64 assembly'
        Set-Content -LiteralPath (Join-Path (Split-Path $framework64Dll) 'not-an-assembly.txt') -Value 'ignore'
        $env:windir = $windowsRoot
        try {
            Export-TSxEvidenceArchive -Report $report -CsvPath $csv -LogPath $log -OutputDirectory $TestDrive -StartTime $cutoff
            $archive = [IO.Compression.ZipFile]::OpenRead((Join-Path $TestDrive 'SERVER01-Detect-TSxNemesIIS.zip'))
            try {
                $names = @($archive.Entries | ForEach-Object FullName)
                $names.Count | Should -Be 7
                $names | Should -Contain 'report.csv'
                $names | Should -Contain 'report.log'
                $names | Should -Contain 'IISLogs/Root-001/W3SVC1/u_ex.log'
                $names | Should -Contain 'IISLogs/Root-001/W3SVC2/u_ex.log'
                $names | Should -Contain 'TemporaryAspNetFiles/Framework/v2.0.50727/Root/legacy/compiled.dll'
                $names | Should -Contain 'TemporaryAspNetFiles/Framework64/v4.0.30319/Root/random/random/compiled.dll'
                $names | Should -Contain 'TemporaryAspNetFiles/Framework64/v4.0.30319/Root/random/random/not-an-assembly.txt'
                $reader = [IO.StreamReader]::new($archive.GetEntry('IISLogs/Root-001/W3SVC1/u_ex.log').Open())
                try { $reader.ReadToEnd().Trim() | Should -Be $recent }
                finally { $reader.Dispose() }
            }
            finally { $archive.Dispose() }
            $report.IisLogs.Directories = @()
            Export-TSxEvidenceArchive -Report $report -CsvPath $csv -LogPath $log -OutputDirectory $TestDrive -StartTime $cutoff
            $archive = [IO.Compression.ZipFile]::OpenRead((Join-Path $TestDrive 'SERVER01-Detect-TSxNemesIIS.zip'))
            try {
                $names = @($archive.Entries | ForEach-Object FullName)
                $names.Count | Should -Be 5
                $names | Should -Contain 'TemporaryAspNetFiles/Framework64/v4.0.30319/Root/random/random/compiled.dll'
                $names | Should -Contain 'TemporaryAspNetFiles/Framework64/v4.0.30319/Root/random/random/not-an-assembly.txt'
                $names | Should -Not -Contain 'IISLogs/Root-001/W3SVC1/u_ex.log'
            }
            finally { $archive.Dispose() }
        }
        finally { $env:windir = $previousWindir }
    }

    It 'fails without replacing an earlier archive when an input is unreadable' {
        $directory = Join-Path $TestDrive 'archive-failure'
        New-Item -ItemType Directory -Path $directory | Out-Null
        $archivePath = Join-Path $directory 'SERVER01-Detect-TSxNemesIIS.zip'
        Set-Content -LiteralPath $archivePath -Value 'previous archive'
        $report = [pscustomobject]@{ ComputerName = 'SERVER01'; IisLogs = [pscustomobject]@{ Directories = @() } }
        { Export-TSxEvidenceArchive -Report $report -CsvPath (Join-Path $directory 'missing.csv') -LogPath (Join-Path $directory 'missing.log') -OutputDirectory $directory -StartTime ([datetime]'2026-12-01') } | Should -Throw
        (Get-Content -LiteralPath $archivePath -Raw).Trim() | Should -Be 'previous archive'
        @(Get-ChildItem -LiteralPath $directory -Force).Count | Should -Be 1
    }

    It 'collects remote logs through a session and removes the remote temporary copy' {
        $directory = Join-Path $TestDrive 'remote-archive'
        $root = Join-Path $directory 'iis'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $iisLog = Join-Path $root 'active.log'
        [IO.File]::WriteAllText($iisLog, 'remote evidence')
        [IO.File]::SetLastWriteTime($iisLog, [datetime]'2026-12-01')
        $previousWindir = $env:windir
        $windowsRoot = Join-Path $directory 'windows'
        $aspNetDll = Join-Path $windowsRoot 'Microsoft.NET\Framework64\v4.0.30319\Temporary ASP.NET Files\Root\remote\compiled.dll'
        $aspNetText = Join-Path (Split-Path $aspNetDll) 'compiled.pdb'
        New-Item -ItemType Directory -Path (Split-Path $aspNetDll) -Force | Out-Null
        [IO.File]::WriteAllText($aspNetDll, 'remote compiled assembly')
        [IO.File]::WriteAllText($aspNetText, 'remote debug symbols')
        $csv = Join-Path $directory 'report.csv'
        $log = Join-Path $directory 'report.log'
        Set-Content -LiteralPath $csv -Value 'csv evidence'
        Set-Content -LiteralPath $log -Value 'run log'
        $report = [pscustomobject]@{ ComputerName = 'SERVER02'; IisLogs = [pscustomobject]@{ Directories = @($root) } }
        $state = @{ Copies = @(); Closed = $false }
        $env:windir = $windowsRoot
        try {
            $writer = [IO.FileStream]::new($iisLog, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try {
                & {
                    function New-PSSession { [CmdletBinding()]param($ComputerName) [pscustomobject]@{ ComputerName = $ComputerName } }
                    function Invoke-Command { [CmdletBinding()]param($Session, $ScriptBlock, [object[]]$ArgumentList) & $ScriptBlock @ArgumentList }
                    function Copy-Item {
                        [CmdletBinding()]param($FromSession, $LiteralPath, $Destination)
                        $state.Copies += $LiteralPath
                        Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination -ErrorAction Stop
                    }
                    function Remove-PSSession { [CmdletBinding()]param($Session) $state.Closed = $true }
                    Export-TSxEvidenceArchive -Report $report -RemoteComputer 'SERVER02' -CsvPath $csv -LogPath $log -OutputDirectory $directory -StartTime ([datetime]'2026-12-01')
                }
            }
            finally { $writer.Dispose() }
        }
        finally { $env:windir = $previousWindir }
        $state.Closed | Should -BeTrue
        $state.Copies.Count | Should -Be 3
        foreach ($copy in $state.Copies) { Test-Path -LiteralPath $copy | Should -BeFalse }
        $archive = [IO.Compression.ZipFile]::OpenRead((Join-Path $directory 'SERVER02-Detect-TSxNemesIIS.zip'))
        try {
            $reader = [IO.StreamReader]::new($archive.GetEntry('IISLogs/Root-001/active.log').Open())
            try { $reader.ReadToEnd() | Should -Be 'remote evidence' }
            finally { $reader.Dispose() }
            $reader = [IO.StreamReader]::new($archive.GetEntry('TemporaryAspNetFiles/Framework64/v4.0.30319/Root/remote/compiled.dll').Open())
            try { $reader.ReadToEnd() | Should -Be 'remote compiled assembly' }
            finally { $reader.Dispose() }
            $reader = [IO.StreamReader]::new($archive.GetEntry('TemporaryAspNetFiles/Framework64/v4.0.30319/Root/remote/compiled.pdb').Open())
            try { $reader.ReadToEnd() | Should -Be 'remote debug symbols' }
            finally { $reader.Dispose() }
        }
        finally { $archive.Dispose() }
    }
}

Describe 'Local and remote execution and CSV output' {
    It 'runs locally when no computer name is given and forwards QuickMode' -TestCases @(
        @{ Enabled = $true }
        @{ Enabled = $false }
    ) {
        param($Enabled)
        Mock Invoke-TSxLocalAssessment { [pscustomobject]@{ ComputerName = 'LOCAL' } }
        Mock Invoke-Command { throw 'Remote execution must not be used.' }
        $result = @(Get-TSxReports -Since (Get-Date) -ScriptPath $script:sourcePath -QuickMode:$Enabled)
        $result.Count | Should -Be 1
        $result[0].ComputerName | Should -Be 'LOCAL'
        Should -Invoke Invoke-TSxLocalAssessment -Times 1 -Exactly -ParameterFilter { [bool]$QuickMode -eq $Enabled }
        Should -Invoke Invoke-Command -Times 0 -Exactly
    }

    Describe 'Execution logging' {
        BeforeAll {
            function New-LoggingTestScript {
                param([string]$Directory, [string]$Assessment)

                New-Item -ItemType Directory -Path $Directory -Force | Out-Null
                $tokens = $null
                $errors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:sourcePath, [ref]$tokens, [ref]$errors)
                $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-TSxLocalAssessment' }, $false)
                $source = Get-Content -LiteralPath $script:sourcePath -Raw
                $source = $source.Substring(0, $function.Extent.StartOffset) + $Assessment + $source.Substring($function.Extent.EndOffset)
                $path = Join-Path $Directory 'Detect-TSxNemesIIS.ps1'
                Set-Content -LiteralPath $path -Value $source -Encoding UTF8
                $path
            }

            $script:successfulAssessment = @(
                'function Invoke-TSxLocalAssessment {'
                '    param([datetime]$Since, [switch]$QuickMode)'
                "    Write-TSxProgress -Id 1 -Activity 'Test scan' -Status 'Processing evidence'"
                "    `$report = New-TSxRemoteFailureReport -Server 'TESTSERVER' -StartTime `$Since -Message 'Test issue'"
                '    $report.IisLogs | Add-Member -NotePropertyName QuickMode -NotePropertyValue ([bool]$QuickMode)'
                '    $report.IisLogs | Add-Member -NotePropertyName FilesSkippedQuickMode -NotePropertyValue 9'
                '    $report.Coverage.Gaps = @(1..6 | ForEach-Object { "Gap $_" })'
                '    $report'
                '}'
            ) -join "`n"
        }

        It 'writes CSV and logs the version, progress, summary and full details without the CSV switch' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'summary') -Assessment $script:successfulAssessment
            $csvPath = Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.csv'
            Set-Content -LiteralPath $csvPath -Value 'old CSV contents'
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path
            $LASTEXITCODE | Should -Be 0
            $log = Get-Content -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.log') -Raw
            ($output -join "`n") | Should -Match 'Detect-TSxNemesIIS version 1\.1\.0\.23(\s|$)'
            ($output -join "`n") | Should -Match 'RESULTS FOR TESTSERVER'
            ($output -join "`n") | Should -Match 'Report saved to:'
            $log | Should -Match 'Detect-TSxNemesIIS version 1\.1\.0\.23(\s|$)'
            $log | Should -Match 'Search start: 2026-12-01 00:00:00'
            $log | Should -Match 'Test scan: Processing evidence'
            $log | Should -Match 'RESULTS FOR TESTSERVER'
            $log | Should -Match 'Complete detailed results \(CSV\):'
            $log | Should -Match 'Gap 6'
            (Get-Content -LiteralPath $csvPath -Raw) | Should -Not -Match 'old CSV contents'
            $rows = @(Import-TSxTestRows -LiteralPath $csvPath)
            $rows[0].Server | Should -Be 'TESTSERVER'
            ($rows | Where-Object Type -eq 'Coverage gap').Details | Should -Contain 'Gap 6'
        }

        It 'uses the server-based CSV name even after the script is renamed' {
            $directory = Join-Path $TestDrive 'renamed-report'
            $original = New-LoggingTestScript -Directory $directory -Assessment $script:successfulAssessment
            $path = Join-Path $directory 'Renamed-Detector+.ps1'
            Move-Item -LiteralPath $original -Destination $path
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path
            $LASTEXITCODE | Should -Be 0
            $csvPath = Join-Path $directory 'TESTSERVER-Detect-TSxNemesIIS.csv'
            Test-Path -LiteralPath $csvPath -PathType Leaf | Should -BeTrue
            ($output -join "`n") | Should -Match ([regex]::Escape("Detailed results (file versions, findings, and errors): $csvPath"))
            $log = Get-Content -LiteralPath (Join-Path $directory 'TESTSERVER-Detect-TSxNemesIIS.log') -Raw
            $log | Should -Match ([regex]::Escape($csvPath))
        }

        It 'includes the completed CSV and execution log in the server archive' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'archive-run') -Assessment $script:successfulAssessment
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path | Out-Null
            $LASTEXITCODE | Should -Be 0
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $archive = [IO.Compression.ZipFile]::OpenRead((Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.zip'))
            try {
                $archive.GetEntry('TESTSERVER-Detect-TSxNemesIIS.csv') | Should -Not -BeNullOrEmpty
                $reader = [IO.StreamReader]::new($archive.GetEntry('TESTSERVER-Detect-TSxNemesIIS.log').Open())
                try {
                    $content = $reader.ReadToEnd()
                    $content | Should -Match 'Windows PowerShell transcript end'
                    $content | Should -Match 'Complete detailed results \(CSV\):'
                }
                finally { $reader.Dispose() }
            }
            finally { $archive.Dispose() }
        }

        It 'creates a matching CSV, log and ZIP for each reported server' {
            $directory = Join-Path $TestDrive 'archive-two-servers'
            $path = New-LoggingTestScript -Directory $directory -Assessment $script:successfulAssessment
            $source = Get-Content -LiteralPath $path -Raw
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
            $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-TSxReports' }, $false)
            $replacement = @'
function Get-TSxReports {
    param($ComputerName, $Since, $ScriptPath, $QuickMode)
    foreach ($server in $ComputerName) {
        New-TSxRemoteFailureReport -Server $server -StartTime $Since -Message "Evidence for $server"
    }
}
'@
            $source = $source.Substring(0, $function.Extent.StartOffset) + $replacement + $source.Substring($function.Extent.EndOffset)
            $source = $source.Replace('$remote = if ($ComputerName) { $ComputerName[$i] } else { '''' }', '$remote = ''''')
            Set-Content -LiteralPath $path -Value $source -Encoding UTF8
            $command = "`$env:windir = '$directory'; & '$path' -ComputerName SERVER01,SERVER02 -CsvOutput"
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command | Out-Null
            $LASTEXITCODE | Should -Be 0
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            foreach ($server in @('SERVER01', 'SERVER02')) {
                $base = "$server-Detect-TSxNemesIIS"
                $csv = Join-Path $directory "$base.csv"
                $log = Join-Path $directory "$base.log"
                $zip = Join-Path $directory "$base.zip"
                Test-Path -LiteralPath $csv | Should -BeTrue
                Test-Path -LiteralPath $log | Should -BeTrue
                (Import-TSxTestRows -LiteralPath $csv | Select-Object -ExpandProperty Server -Unique) | Should -Be $server
                $archive = [IO.Compression.ZipFile]::OpenRead($zip)
                try {
                    $archive.GetEntry("$base.csv") | Should -Not -BeNullOrEmpty
                    $archive.GetEntry("$base.log") | Should -Not -BeNullOrEmpty
                }
                finally { $archive.Dispose() }
            }
        }

        It 'continues archiving other servers but fails when one remote assessment has no log directories' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'archive-multiple') -Assessment $script:successfulAssessment
            $source = Get-Content -LiteralPath $path -Raw
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
            $replacements = @{
                'Get-TSxReports' = @'
function Get-TSxReports {
    param($ComputerName, $Since, $ScriptPath, $QuickMode)
    foreach ($server in $ComputerName) {
        $report = New-TSxRemoteFailureReport -Server $server -StartTime $Since -Message 'Test issue'
        if ($server -eq 'WORKING') { $report.IisLogs.Directories = @('C:\logs') }
        $report
    }
}
'@
                'Export-TSxEvidenceArchive' = @'
function Export-TSxEvidenceArchive {
    param($Report, $RemoteComputer, $CsvPath, $LogPath, $OutputDirectory, $StartTime)
    Write-Host "ARCHIVED $RemoteComputer CSV=$([IO.Path]::GetFileName($CsvPath)) LOG=$([IO.Path]::GetFileName($LogPath))"
}
'@
            }
            $functions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in @('Get-TSxReports', 'Export-TSxEvidenceArchive') }, $false) | Sort-Object { $_.Extent.StartOffset } -Descending)
            foreach ($function in $functions) {
                $source = $source.Substring(0, $function.Extent.StartOffset) + $replacements[$function.Name] + $source.Substring($function.Extent.EndOffset)
            }
            Set-Content -LiteralPath $path -Value $source -Encoding UTF8
            $command = "try { & '$path' -ComputerName BROKEN,WORKING } catch { Write-Host 'ARCHIVE FAILED'; exit 1 }"
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command 2>&1
            $LASTEXITCODE | Should -Be 1
            ($output -join "`n") | Should -Match 'ARCHIVED WORKING'
            ($output -join "`n") | Should -Match 'CSV=WORKING-Detect-TSxNemesIIS\.csv LOG=WORKING-Detect-TSxNemesIIS\.log'
            ($output -join "`n") | Should -Match 'ARCHIVE FAILED'
            $directory = Split-Path $path
            (Get-Content -LiteralPath (Join-Path $directory 'BROKEN-Detect-TSxNemesIIS.log') -Raw) | Should -Match 'BROKEN.*did not return log directories'
            (Import-TSxTestRows -LiteralPath (Join-Path $directory 'BROKEN-Detect-TSxNemesIIS.csv') | Select-Object -ExpandProperty Server -Unique) | Should -Be 'BROKEN'
            (Import-TSxTestRows -LiteralPath (Join-Path $directory 'WORKING-Detect-TSxNemesIIS.csv') | Select-Object -ExpandProperty Server -Unique) | Should -Be 'WORKING'
            Test-Path -LiteralPath (Join-Path $directory 'WORKING-Detect-TSxNemesIIS.log') | Should -BeTrue
        }

        It 'logs the full results when CSV output is selected and replaces the previous log' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'csv') -Assessment $script:successfulAssessment
            $logPath = Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.log'
            Set-Content -LiteralPath $logPath -Value 'old log contents'
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path -CsvOutput
            $LASTEXITCODE | Should -Be 0
            $log = Get-Content -LiteralPath $logPath -Raw
            ($output -join "`n") | Should -Match 'Detect-TSxNemesIIS version 1\.1\.0\.23(\s|$)'
            ($output -join "`n") | Should -Not -Match 'RESULTS FOR TESTSERVER'
            $log | Should -Not -Match 'old log contents'
            $log | Should -Match 'Report saved to:'
            $log | Should -Match 'Gap 6'
            (Import-TSxTestRows -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.csv') | Where-Object Type -eq 'Coverage gap').Details | Should -Contain 'Gap 6'
        }

        It 'warns about legacy IIS in CSV mode and records the warning in the log and CSV' {
            $assessment = $script:successfulAssessment.Replace(
                '    $report.Coverage.Gaps = @(1..6 | ForEach-Object { "Gap $_" })',
                "    `$report.IisPlatform.Version = '8.5'; `$report.IisPlatform.VersionStatus = 'Known'; `$report.IisPlatform.Legacy = `$true")
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'legacy-csv') -Assessment $assessment
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path -CsvOutput
            $LASTEXITCODE | Should -Be 0
            ($output -join "`n") | Should -Match 'WARNING: TESTSERVER runs legacy IIS 8\.5'
            $log = Get-Content -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.log') -Raw
            $log | Should -Match 'Legacy IIS warning'
            $rows = @(Import-TSxTestRows -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.csv'))
            $rows[0].Result | Should -Be 'UPGRADE REQUIRED'
            $rows[0].IISVersion | Should -Be '8.5'
            $rows[0].Action | Should -Match 'Upgrade Windows Server and IIS'
        }

        It 'records an assessment failure and still fails the invocation' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'failure') -Assessment "function Invoke-TSxLocalAssessment { param([datetime]`$Since) throw 'Assessment failed' }"
            $csvPath = Join-Path (Split-Path $path) "$env:COMPUTERNAME-Detect-TSxNemesIIS.csv"
            Set-Content -LiteralPath $csvPath -Value 'old CSV contents'
            $command = "try { & '$path' } catch { exit 1 }"
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command | Out-Null
            $LASTEXITCODE | Should -Be 1
            $log = Get-Content -LiteralPath (Join-Path (Split-Path $path) "$env:COMPUTERNAME-Detect-TSxNemesIIS.log") -Raw
            $log | Should -Match 'version 1\.1\.0\.23(\s|$)'
            $log | Should -Match 'ERROR:.*Assessment failed'
            $rows = @(Import-TSxTestRows -LiteralPath $csvPath)
            $rows[0].Result | Should -Be 'UNKNOWN'
            ($rows | Where-Object Type -eq 'Warning').Details | Should -Contain 'Local check failed: Assessment failed'
            $log | Should -Match 'Local check failed: Assessment failed'
        }

        It 'retains collected results if CSV export fails with switch <Switch>' -TestCases @(
            @{ Switch = '' }
            @{ Switch = '-CsvOutput' }
        ) {
            param($Switch)
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive "csv-failure-$($Switch.Length)") -Assessment $script:successfulAssessment
            New-Item -ItemType Directory -Path (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.csv') | Out-Null
            $command = "try { & '$path' $Switch } catch { exit 1 }"
            & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command | Out-Null
            $LASTEXITCODE | Should -Be 1
            $log = Get-Content -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.log') -Raw
            $log | Should -Match 'ERROR:'
            $log | Should -Match 'Gap 6'
        }

        It 'fails explicitly and retains the transcript when the server log cannot be created' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'log-failure') -Assessment $script:successfulAssessment
            New-Item -ItemType Directory -Path (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.log') | Out-Null
            $command = "try { & '$path' } catch { Write-Host 'LOG FAILED'; exit 1 }"
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command
            $LASTEXITCODE | Should -Be 1
            ($output -join "`n") | Should -Match 'LOG FAILED'
            @(Get-ChildItem -LiteralPath (Split-Path $path) -Filter '*.transcript.tmp' -Force).Count | Should -Be 1
        }

        It 'uses QuickMode <Mode> through a normal invocation and records its coverage' -TestCases @(
            @{ Mode = 'by default'; Argument = ''; Enabled = $true }
            @{ Mode = 'when enabled'; Argument = '-QuickMode'; Enabled = $true }
            @{ Mode = 'when disabled'; Argument = '-QuickMode:$false'; Enabled = $false }
        ) {
            param($Mode, $Argument, $Enabled)
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive "quick-mode-$($Mode.Replace(' ', '-'))") -Assessment $script:successfulAssessment
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "& '$path' $Argument"
            $LASTEXITCODE | Should -Be 0
            $rows = Import-TSxTestRows -LiteralPath (Join-Path (Split-Path $path) 'TESTSERVER-Detect-TSxNemesIIS.csv')
            $coverage = @($rows | Where-Object Type -eq 'IIS log coverage')[0].Details
            if ($Enabled) {
                ($output -join "`n") | Should -Match 'QuickMode: reading only IIS log files'
                $coverage | Should -Match 'Files skipped by QuickMode: 9'
            }
            else {
                ($output -join "`n") | Should -Not -Match 'QuickMode: reading only IIS log files'
                $coverage | Should -Not -Match 'Files skipped by QuickMode'
            }
        }

        It 'uses the fixed start date and QuickMode without logging an internal remote report' -TestCases @(
            @{ Argument = ''; Enabled = $true }
            @{ Argument = '-QuickMode'; Enabled = $true }
            @{ Argument = '-QuickMode:$false'; Enabled = $false }
        ) {
            param($Argument, $Enabled)
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'remote') -Assessment "function Invoke-TSxLocalAssessment { param([datetime]`$Since, [switch]`$QuickMode) [pscustomobject]@{ ExposureStatus = 'Unknown'; SearchStart = `$Since.ToString('yyyy-MM-dd HH:mm:ss'); QuickMode = [bool]`$QuickMode } }"
            $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "& '$path' -InternalRemote $Argument | ConvertTo-Json -Compress"
            $LASTEXITCODE | Should -Be 0
            ($output | ConvertFrom-Json).SearchStart | Should -Be '2026-12-01 00:00:00'
            ($output | ConvertFrom-Json).QuickMode | Should -Be $Enabled
            Test-Path -LiteralPath ([IO.Path]::ChangeExtension($path, '.log')) | Should -BeFalse
            Test-Path -LiteralPath ([IO.Path]::ChangeExtension($path, '.csv')) | Should -BeFalse
        }

        It 'passes the script and QuickMode to a remote target using the same fixed start date' -TestCases @(
            @{ Enabled = $true }
            @{ Enabled = $false }
        ) {
            param($Enabled)
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'remote-call') -Assessment "function Invoke-TSxLocalAssessment { param([datetime]`$Since, [switch]`$QuickMode) [pscustomobject]@{ ExposureStatus = 'Unknown'; SearchStart = `$Since; QuickMode = [bool]`$QuickMode } }"
            Mock Invoke-Command { & $ScriptBlock @ArgumentList }
            $reports = @(Get-TSxReports -ComputerName 'REMOTE' -Since ([datetime]'2026-12-01') -ScriptPath $path -QuickMode:$Enabled)
            $reports.Count | Should -Be 1
            $reports[0].SearchStart | Should -Be ([datetime]'2026-12-01')
            $reports[0].QuickMode | Should -Be $Enabled
        }

        It 'does not accept an alternative start date in local or remote execution' {
            $path = New-LoggingTestScript -Directory (Join-Path $TestDrive 'cutoff') -Assessment $script:successfulAssessment
            foreach ($remote in @('', '-InternalRemote')) {
                $command = "try { & '$path' -Since ([datetime]'2026-11-30T23:59:59') $remote } catch { Write-Host `$_.Exception.Message; exit 1 }"
                $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command
                $LASTEXITCODE | Should -Be 1
                ($output -join "`n") | Should -Match "parameter.*Since"
            }
        }
    }

    It 'continues across remote failures and preserves an unknown report for each failed server' {
        Mock Invoke-Command {
            if ($ComputerName -eq 'BAD') { throw 'Access denied' }
            if ($ComputerName -eq 'EMPTY') { return }
            [pscustomobject]@{ ComputerName = $ComputerName; ExposureStatus = 'UpdatedOnDiskVerifyRestart' }
        }
        $results = @(Get-TSxReports -ComputerName @('GOOD', 'BAD', 'EMPTY') -Since (Get-Date) -ScriptPath $script:sourcePath)
        $results.Count | Should -Be 3
        $results[0].ComputerName | Should -Be 'GOOD'
        $results[1].ComputerName | Should -Be 'BAD'
        $results[1].ExposureStatus | Should -Be 'Unknown'
        $results[1].ShellStatus | Should -Be 'Unknown'
        $results[1].PlatformIssues | Should -Match 'Access denied'
        $results[2].ComputerName | Should -Be 'EMPTY'
        $results[2].PlatformIssues | Should -Match '0 reports'
    }

    It 'exports the requested semicolon header, UTC times and request details' {
        $report = New-TSxRemoteFailureReport -Server 'WEB01' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.IisLogs.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]::SpecifyKind([datetime]'2026-12-09T10:43:15', [DateTimeKind]::Utc)
            ClientIP = '192.0.2.1'; HttpStatus = '200'; Path = 'C:\iis.log'; LineNumber = 2
            LocalIP = '192.0.2.2'; User = 'webuser'
            RawLine = 'GET /cmd.exe'; Indicators = 'Command or process reference'
        })
        $path = Join-Path $TestDrive 'new-format.csv'
        Export-TSxReports -Reports @($report) -Path $path
        (Get-Content -LiteralPath $path -TotalCount 1) | Should -Be '"Timestamp";"Event";"EventDetails";"LocalHostname";"LocalIP";"RemoteHostname";"RemoteIP";"User";"DataSource";"Comment";"Verbose";'
        $rows = @(Import-Csv -LiteralPath $path -Delimiter ';' -WarningAction SilentlyContinue)
        $request = @($rows | Where-Object Event -eq 'Suspicious IIS request')[0]
        $request.Timestamp | Should -Be '2026-12-09T10:43:15Z'
        $request.LocalHostname | Should -Be 'WEB01'
        $request.LocalIP | Should -Be '192.0.2.2'
        $request.RemoteIP | Should -Be '192.0.2.1'
        $request.User | Should -Be 'webuser'
        $request.DataSource | Should -Match 'iis\.log.*line 2'
        $request.Comment | Should -Be 'GET /cmd.exe'
        $parser = Join-Path (Split-Path $PSScriptRoot -Parent) 'Invoke-TSxParseNemesIIS.ps1'
        $parsed = @(& $parser -Path $path -WarningAction SilentlyContinue)
        $parsed.Count | Should -Be 1
        $parsed[0].Server | Should -Be 'WEB01'
        $parsed[0].Result | Should -Be 'INVESTIGATE'
        $parsed[0].Findings[0].DetailsParts[0] | Should -Be 'GET /cmd.exe'
    }

    It 'uses UTC rows captured on the remote computer when exporting' {
        $report = New-TSxRemoteFailureReport -Server 'REMOTE' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $rows[0].UtcTime = '2026-12-09T10:00:00Z'
        $report | Add-Member -NotePropertyName EvidenceRowsUtc -NotePropertyValue $rows
        $path = Join-Path $TestDrive 'remote-utc.csv'
        Export-TSxReports -Reports @($report) -Path $path
        $export = @(Import-Csv -LiteralPath $path -Delimiter ';' -WarningAction SilentlyContinue)
        $export[0].Timestamp | Should -Be '2026-12-09T10:00:00Z'
    }

    It 'writes server status once while retaining findings and aggregate scan coverage' {
        $clean = New-TSxRemoteFailureReport -Server 'CLEAN' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $clean.ExposureStatus = 'UpdatedOnDiskVerifyRestart'
        $clean.IIS105519.Status = 'BuildUpdatedVerifyRestart'
        $clean.ShellStatus = 'NoDirectChildFoundNotProofOfSafety'
        $clean.IisLogs.RowsExamined = 0
        $baselineCount = @(ConvertTo-TSxReportRows -Reports @($clean)).Count
        $clean.IisLogs.RowsExamined = 100000
        @(ConvertTo-TSxReportRows -Reports @($clean)).Count | Should -Be $baselineCount

        $finding = New-TSxRemoteFailureReport -Server 'FINDING' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $finding.IisLogs.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-09T10:43:15Z'; ClientIP = '192.0.2.1'; HttpStatus = '200'
            Path = 'C:\iis.log'; LineNumber = 2; RawLine = 'GET /cmd.exe'; Indicators = 'Command or process reference'
        })
        $path = Join-Path $TestDrive 'summary-once.csv'
        Export-TSxReports -Reports @($clean, $finding) -Path $path
        $rows = @(Import-TSxTestRows -LiteralPath $path)
        $summaries = @($rows | Where-Object Type -eq 'Summary')
        $summaries.Count | Should -Be 2
        $summaries[0].Server | Should -Be 'CLEAN'
        $summaries[0].Result | Should -Be 'INCOMPLETE CHECK'
        $summaries[1].Server | Should -Be 'FINDING'
        $summaries[1].Result | Should -Be 'INVESTIGATE'
        foreach ($row in @($rows | Where-Object Type -ne 'Summary')) {
            $row.Server | Should -BeIn @('CLEAN', 'FINDING')
            foreach ($field in @('Result', 'Update', 'Shell', 'IISVersion', 'IISService', 'AspNetFramework', 'PendingReboot', 'Coverage', 'Action')) {
                $row.$field | Should -BeNullOrEmpty
            }
        }
        $coverage = $rows | Where-Object { $_.Server -eq 'CLEAN' -and $_.Type -eq 'IIS log coverage' }
        $coverage.Details | Should -Match 'Rows examined: 100000'
        $request = $rows | Where-Object Type -eq 'Suspicious IIS request'
        $request.Server | Should -Be 'FINDING'
        $request.Details | Should -Be 'GET /cmd.exe'
        $request.Source | Should -Match 'line 2'
    }

    It 'records skipped follow-up in the CSV summary' {
        $report = New-TSxRemoteFailureReport -Server 'TEST' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.FollowUp.Status = 'NotRunNoInitialFinding'
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $rows[0].Details | Should -Match 'follow-up: NotRunNoInitialFinding'
    }

    It 'does not report updated on disk when the new CVE assessment is missing or below threshold' {
        $report = New-TSxRemoteFailureReport -Server Test -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.ExposureStatus = 'UpdatedOnDiskVerifyRestart'
        $report.ShellStatus = 'NoDirectChildFoundNotProofOfSafety'
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $rows[0].Result | Should -Be 'UNKNOWN'
        $report.IIS105519.Status = 'BelowFixedBuild'
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $rows[0].Result | Should -Be 'UPDATE REQUIRED'
        $rows[0].Action | Should -Match 'CVE-2026-105519'
    }

    It 'retains legacy upgrade advice when a suspicious request takes priority' {
        $report = New-TSxRemoteFailureReport -Server 'OLD' -StartTime ([datetime]'2026-12-01') -Message 'test'
        $report.IisPlatform = [pscustomobject]@{ Version = '8.5'; VersionStatus = 'Known'; ServiceStatus = 'Running'; Legacy = $true; Issues = @() }
        $report.AspNetFeatures = [pscustomobject]@{ Status = 'Enabled'; Features = @([pscustomobject]@{ Name = 'IIS-ASPNET45'; State = 'Enabled' }); Issues = @() }
        $report.IisLogs.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-09'; ClientIP = '192.0.2.1'; HttpStatus = '200'
            Path = 'C:\iis.log'; LineNumber = 2; RawLine = 'GET /cmd.exe'; Indicators = 'Command or process reference'
        })
        $rows = @(ConvertTo-TSxReportRows -Reports @($report))
        $rows[0].Result | Should -Be 'INVESTIGATE'
        $rows[0].IISVersion | Should -Be '8.5'
        $rows[0].IISService | Should -Be 'Running'
        $rows[0].AspNetFramework | Should -Be 'Enabled'
        $rows[0].Action | Should -Match 'Upgrade legacy Windows Server and IIS'
        ($rows | Where-Object Type -eq 'ASP.NET IIS feature').Details | Should -Be 'State: Enabled'
        @($rows | Where-Object Type -eq 'Legacy IIS warning').Count | Should -Be 1
    }

    It 'writes readable CSV rows for file, IIS evidence and errors without JSON' {
        $report = New-TSxRemoteFailureReport -Server 'BAD' -StartTime ([datetime]'2026-12-01') -Message 'Access denied'
        $report.SystemWebFiles = @([pscustomobject]@{ Path = 'C:\file.dll'; Version = '4.8.0.0'; FixedVersion = '4.8.9366.0'; Status = 'BelowFixedVersion' })
        $report.PendingReboot = [pscustomobject]@{ Status = 'Yes'; Reasons = @('Windows Update requires a restart'); Issues = @() }
        $report.IisLogs.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-09T10:43:15Z'; ClientIP = '192.0.2.1'; HttpStatus = '200'
            Path = 'C:\iis.log'; LineNumber = 2; RawLine = '=dangerous,entry'
            Indicators = 'Command or process reference'
        })
        $report.FollowUp.EventLogs = @([pscustomobject]@{
            Log = 'Security'; EventId = 4720; Kind = 'Account'; Enabled = $true
            OldestRetainedEvent = [datetime]'2026-12-01'; EventsExamined = 1; Issues = @()
            Findings = @([pscustomobject]@{
                EventId = 4720; TimeCreated = [datetime]'2026-12-09'; Source = 'Security'; RecordId = 17
                EventData = [pscustomobject]@{ TargetUserName = 'newuser'; SubjectUserName = 'creator' }
            })
        })
        $path = Join-Path $TestDrive 'report.csv'
        Export-TSxReports -Reports @($report) -Path $path
        $rows = @(Import-TSxTestRows -LiteralPath $path)
        $rows[0].Server | Should -Be 'BAD'
        $rows[0].Result | Should -Be 'INVESTIGATE'
        $rows[0].PendingReboot | Should -Be 'Yes'
        ($rows | Where-Object Type -eq 'Pending restart').Details | Should -Be 'Windows Update requires a restart'
        ($rows | Where-Object Type -eq 'System.Web file').Item | Should -Be 'C:\file.dll'
        $request = $rows | Where-Object Type -eq 'Suspicious IIS request'
        $request.Item | Should -Match 'HTTP: 200'
        $request.Details | Should -Be "'=dangerous,entry"
        ($rows | Where-Object Type -eq 'Account created').Item | Should -Be 'newuser'
        @($rows | Where-Object { $_.Type -eq 'Warning' -and $_.Details -match 'Access denied' }).Count | Should -BeGreaterThan 0
        $rows[0].PSObject.Properties.Name | Should -Not -Contain 'ReportJson'
    }

    It 'splits long evidence across Excel-safe cells without losing content' {
        $report = New-TSxRemoteFailureReport -Server 'BAD' -StartTime ([datetime]'2026-12-01') -Message ('x' * 31000)
        $path = Join-Path $TestDrive 'long.csv'
        Export-TSxReports -Reports @($report) -Path $path
        $rows = @(Import-TSxTestRows -LiteralPath $path)
        $parts = @($rows | Where-Object Type -like 'Warning (part*')
        $parts.Count | Should -Be 2
        ($parts.Details -join '') | Should -Be $report.PlatformIssues[0]
    }
}
