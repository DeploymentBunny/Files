BeforeAll {
    Set-StrictMode -Version Latest
    $script:sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:sourcePath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $source = Get-Content -LiteralPath $script:sourcePath -Raw
    $start = $source.IndexOf('$issues = [System.Collections.Generic.List[string]]::new()', $source.IndexOf('Run this script as administrator'))
    $localFunction = $definitions | Where-Object Name -eq 'Invoke-TSxLocalAssessment'
    if ($start -lt 0 -or -not $localFunction) { throw 'Cannot locate the assessment entry point.' }
    $length = $localFunction.Body.Extent.EndOffset - 1 - $start
    $script:assessment = [scriptblock]::Create('param([datetime]$Since)' + "`n" + $source.Substring($start, $length))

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
        { Convert-TSxProcessEvent -Event $event -LogName Security } | Should -Throw '*missing process or parent image*'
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
        Mock Get-ItemProperty { [pscustomobject]@{ CurrentBuildNumber = '26100' } }
        Mock Test-Path {
            if ($Path -like '*W3SVC') { return $true }
            return $LiteralPath -match '\\Framework$|\\Framework\\v4\.0\.30319\\System\.Web\.dll$'
        }
        Mock Get-TSxWebFileAssessment {
            [pscustomobject]@{ Path = $Path; Version = '4.8.9366.0'; FixedVersion = '4.8.9366.0'; Status = $script:fileStatus }
        }
        Mock Get-TSxAuditEvents {
            $findings = if ($EventId -eq 4688 -and $script:foundShell) { @([pscustomobject]@{ Image = 'cmd.exe' }) } else { @() }
            [pscustomobject]@{ Log = $LogName; EventId = $EventId; Enabled = $true; OldestRetainedEvent = $null; EventsExamined = 0; Issues = @('No events'); Findings = $findings }
        }
        Mock Get-TSxLiveShells {}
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
        $script:foundRequest = $false
    }

    It 'reports vulnerable and updated files without claiming runtime patch verification' {
        $script:fileStatus = 'BelowFixedVersion'
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'PotentiallyVulnerable'
        $result.ShellStatus | Should -Be 'NoDirectChildFoundNotProofOfSafety'
        $result.EventLogs.Count | Should -Be 2
        $result.FollowUp.Status | Should -Be 'NotRunNoShellFinding'
        $result.FollowUp.EventLogs.Count | Should -Be 0
        $script:fileStatus = 'UpdatedOnDisk'
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'UpdatedOnDiskVerifyRestart'
    }

    It 'reports an unreadable file as unknown' {
        Mock Get-TSxWebFileAssessment { throw 'access denied' }
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ExposureStatus | Should -Be 'Unknown'
        $result.PlatformIssues | Should -Match 'access denied'
    }

    It 'checks account and scheduled task events for 24 hours only after a shell finding' {
        $script:fileStatus = 'UpdatedOnDisk'
        $script:foundShell = $true
        $before = (Get-Date).AddHours(-24)
        $result = & $script:assessment (Get-Date).AddDays(-90)
        $after = (Get-Date).AddHours(-24)
        $result.FollowUp.Status | Should -Be 'Checked'
        $result.FollowUp.SearchStart | Should -BeGreaterOrEqual $before
        $result.FollowUp.SearchStart | Should -BeLessOrEqual $after
        $result.FollowUp.EventLogs.Count | Should -Be 3
        @($result.FollowUp.EventLogs.EventId) | Should -Be @(4720, 4698, 106)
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

    It 'starts account and task follow-up for HTTPERR or persistence findings' -TestCases @(
        @{ Source = 'HTTPERR' }
        @{ Source = 'Persistence' }
    ) {
        param($Source)
        $script:fileStatus = 'UpdatedOnDisk'
        if ($Source -eq 'HTTPERR') {
            Mock Get-TSxHttpErrEvidence { [pscustomobject]@{ Findings = @([pscustomobject]@{ HttpStatus = '400' }); Issues = @() } }
        } else {
            Mock Get-TSxPersistenceEvidence { [pscustomobject]@{ Findings = @([pscustomobject]@{ Kind = 'ServiceInstalled' }); Issues = @() } }
        }
        $result = & $script:assessment (Get-Date).AddDays(-1)
        $result.ShellStatus | Should -Be 'NoDirectChildFoundNotProofOfSafety'
        $result.FollowUp.Status | Should -Be 'Checked'
        $result.FollowUp.EventLogs.Count | Should -Be 3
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
            ShellStatus = 'NoDirectChildFoundNotProofOfSafety'; SearchStart = [datetime]'2026-12-01'
            EventLogs = @(); LiveShells = @(); LiveProcessIssue = $null; PlatformIssues = @()
            IisLogs = [pscustomobject]@{ Findings = @(); Issues = @() }
            HttpErr = [pscustomobject]@{ Findings = @(); Issues = @() }
            LoadedSystemWeb = [pscustomobject]@{ WorkersExamined = 0; Files = @(); Issues = @() }
            Persistence = [pscustomobject]@{ Findings = @(); Issues = @() }
            Coverage = [pscustomobject]@{ Status = 'Observed data only'; Gaps = @(); Meaning = 'Not a clean bill of health.' }
            PendingReboot = [pscustomobject]@{ Status = 'No'; Reasons = @(); Issues = @() }
            FollowUp = [pscustomobject]@{ Status = 'NotRunNoShellFinding'; SearchStart = $null; EventLogs = @() }
        }
    }

    It 'uses the correct color for update and shell status' -TestCases @(
        @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Cyan' }
        @{ Exposure = 'PotentiallyVulnerable'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
        @{ Exposure = 'PotentiallyVulnerable'; Shell = 'SuspiciousDirectChildFound'; Color = 'Red' }
        @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'SuspiciousDirectChildFound'; Color = 'Red' }
        @{ Exposure = 'Unknown'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
        @{ Exposure = 'IISNotDetected'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
        @{ Exposure = 'Unknown'; Shell = 'Unknown'; Color = 'Red' }
    ) {
        param($Exposure, $Shell, $Color)
        $script:report.ExposureStatus = $Exposure
        $script:report.ShellStatus = $Shell
        Write-TSxNemesIISSummary -Report $script:report
        $header = @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0]
        $header.Color.ToString() | Should -Be $Color
        $text = ($script:messages.Text -join "`n")
        if ($Shell -eq 'SuspiciousDirectChildFound') { $text | Should -Match 'Contact your security team' }
        elseif ($Shell -eq 'Unknown') { $text | Should -Match 'Shell activity is unknown' }
        else { $text | Should -Match 'do not prove the server is clean' }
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
        $header.Color.ToString() | Should -Be 'Red'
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
}

Describe 'Local and remote execution and CSV output' {
    It 'runs locally when no computer name is given' {
        Mock Invoke-TSxLocalAssessment { [pscustomobject]@{ ComputerName = 'LOCAL' } }
        Mock Invoke-Command { throw 'Remote execution must not be used.' }
        $result = @(Get-TSxReports -Since (Get-Date) -ScriptPath $script:sourcePath)
        $result.Count | Should -Be 1
        $result[0].ComputerName | Should -Be 'LOCAL'
        Should -Invoke Invoke-TSxLocalAssessment -Times 1 -Exactly
        Should -Invoke Invoke-Command -Times 0 -Exactly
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
        $rows = @(Import-Csv -LiteralPath $path -UseCulture)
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
        $rows = @(Import-Csv -LiteralPath $path -UseCulture)
        $parts = @($rows | Where-Object Type -like 'Warning (part*')
        $parts.Count | Should -Be 2
        ($parts.Details -join '') | Should -Be $report.PlatformIssues[0]
    }
}
