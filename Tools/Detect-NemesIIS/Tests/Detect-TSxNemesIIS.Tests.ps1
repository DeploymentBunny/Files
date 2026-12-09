BeforeAll {
    Set-StrictMode -Version Latest
    $scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $source = Get-Content -LiteralPath $scriptPath -Raw
    $start = $source.IndexOf('$issues = [System.Collections.Generic.List[string]]::new()', $source.IndexOf("Run this script as administrator"))
    if ($start -lt 0) { throw 'Cannot locate the assessment entry point.' }
    $localFunction = $definitions | Where-Object Name -eq 'Invoke-TSxLocalAssessment'
    $length = $localFunction.Body.Extent.EndOffset - 1 - $start
    $script:assessment = [scriptblock]::Create('param([datetime]$Since)' + "`n" + $source.Substring($start, $length))
    $script:sourcePath = $scriptPath

    function New-TestProcessEvent {
        param([string]$Data, [int]$RecordId = 42, [int]$Id = 1)
        $event = [pscustomobject]@{
            RecordId = $RecordId
            Id = $Id
            TimeCreated = [datetime]'2026-12-09T10:00:00'
            Xml = "<Event><EventData>$Data</EventData></Event>"
        }
        $event | Add-Member ScriptMethod ToXml { $this.Xml }
        $event
    }
}

Describe 'NemesIIS fixed versions' {
    It 'classifies a version at the fixed threshold and one below it' {
        Mock Get-Item {
            $v = [version]$script:testVersion
            [pscustomobject]@{
                FullName = 'C:\test\System.Web.dll'
                VersionInfo = [pscustomobject]@{
                    FileMajorPart = $v.Major; FileMinorPart = $v.Minor
                    FileBuildPart = $v.Build; FilePrivatePart = $v.Revision
                }
            }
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

Describe 'Process event evidence' {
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

    It 'reports missing parent process evidence rather than treating it as clean' {
        $event = New-TestProcessEvent '<Data Name="NewProcessName">C:\Windows\System32\cmd.exe</Data>'
        { Convert-TSxProcessEvent -Event $event -LogName Security } | Should -Throw '*missing process or parent image*'
    }

    It 'reports a missing log as an issue' {
        Mock Get-WinEvent { throw 'Access denied or log missing' }
        $result = Get-TSxAuditEvents -LogName Security -EventId 4688 -StartTime (Get-Date).AddDays(-1)
        $result.Issues | Should -Match 'Cannot read log'
        $result.Findings.Count | Should -Be 0
    }

    It 'reports incomplete retention and records a matching event' {
        $start = [datetime]'2026-12-01'
        $event = New-TestProcessEvent '<Data Name="Image">C:\Windows\System32\cmd.exe</Data><Data Name="ParentImage">C:\Windows\System32\inetsrv\w3wp.exe</Data>'
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            return $event
        }
        $result = Get-TSxAuditEvents -LogName 'Microsoft-Windows-Sysmon/Operational' -EventId 1 -StartTime $start
        $result.EventsExamined | Should -Be 1
        $result.Findings.Count | Should -Be 1
        $result.Issues | Should -Match 'oldest retained event'
    }

    It 'preserves account and task event details for investigation' {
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

    It 'reports missing creation-event data rather than silently dropping it' {
        $event = New-TestProcessEvent '' -Id 4720
        { Convert-TSxCreationEvent -Event $event -LogName Security -Kind Account } | Should -Throw '*no event data*'
    }
}

Describe 'Live process evidence' {
    It 'rejects a reused parent PID and finds a current direct child' {
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{ ProcessId = 10; ParentProcessId = 1; Name = 'w3wp.exe'; CreationDate = [datetime]'2026-12-09T10:00:00'; ExecutablePath = 'C:\w3wp.exe'; CommandLine = '' }
                [pscustomobject]@{ ProcessId = 20; ParentProcessId = 10; Name = 'cmd.exe'; CreationDate = [datetime]'2026-12-09T09:00:00'; ExecutablePath = 'C:\cmd.exe'; CommandLine = 'old' }
                [pscustomobject]@{ ProcessId = 21; ParentProcessId = 10; Name = 'powershell.exe'; CreationDate = [datetime]'2026-12-09T11:00:00'; ExecutablePath = 'C:\powershell.exe'; CommandLine = 'new' }
            )
        }

        $result = @(Get-TSxLiveShells)
        $result.Count | Should -Be 1
        $result[0].ProcessId | Should -Be 21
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
            Mock Write-TSxNemesIISSummary {}
            $script:foundShell = $false
        }

        Describe 'Color-coded explanatory summary' {
            BeforeEach {
                $script:messages = [System.Collections.Generic.List[object]]::new()
                Mock Write-Host {
                    $script:messages.Add([pscustomobject]@{ Text = [string]$Object; Color = $ForegroundColor })
                }
                $script:report = [pscustomobject]@{
                    ComputerName = 'SERVER01'; ExposureStatus = 'UpdatedOnDiskVerifyRestart'
                    ShellStatus = 'NoDirectChildFoundNotProofOfSafety'; SearchStart = [datetime]'2026-12-01'
                    EventLogs = @(); LiveShells = @(); LiveProcessIssue = $null
                    PlatformIssues = @()
                    FollowUp = [pscustomobject]@{ SearchStart = $null; EventLogs = @() }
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

                    It 'writes one CSV row per server including the entire nested report' {
                        $report = New-TSxRemoteFailureReport -Server 'BAD' -StartTime ([datetime]'2026-12-01') -Message 'Access denied'
                        $report.SystemWebFiles = @([pscustomobject]@{ Path = 'C:\file.dll'; Version = '4.8.0.0' })
                        $report.FollowUp.EventLogs = @([pscustomobject]@{ Findings = @([pscustomobject]@{ Name = 'test,task' }) })
                        $path = Join-Path $TestDrive 'report.csv'
                        Export-TSxReports -Reports @($report, $report) -Path $path
                        $rows = @(Import-Csv -LiteralPath $path)
                        $rows.Count | Should -Be 2
                        $rows[0].ComputerName | Should -Be 'BAD'
                        $details = $rows[0].ReportJson | ConvertFrom-Json
                        $details.SystemWebFiles[0].Path | Should -Be 'C:\file.dll'
                        $details.FollowUp.EventLogs[0].Findings[0].Name | Should -Be 'test,task'
                        $details.PlatformIssues[0] | Should -Match 'Access denied'
                    }
                }
            }

            It 'uses the correct color for update and shell status' -TestCases @(
                @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Blue' }
                @{ Exposure = 'PotentiallyVulnerable'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
                @{ Exposure = 'PotentiallyVulnerable'; Shell = 'SuspiciousDirectChildFound'; Color = 'Red' }
                @{ Exposure = 'UpdatedOnDiskVerifyRestart'; Shell = 'SuspiciousDirectChildFound'; Color = 'Red' }
                @{ Exposure = 'Unknown'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
                @{ Exposure = 'IISNotDetected'; Shell = 'NoDirectChildFoundNotProofOfSafety'; Color = 'Red' }
            ) {
                param($Exposure, $Shell, $Color)
                $script:report.ExposureStatus = $Exposure
                $script:report.ShellStatus = $Shell
                Write-TSxNemesIISSummary -Report $script:report
                $header = @($script:messages | Where-Object Text -like '*RESULTS FOR*')[0]
                $header.Color.ToString() | Should -Be $Color
                $text = ($script:messages.Text -join "`n")
                if ($Shell -eq 'SuspiciousDirectChildFound') {
                    $text | Should -Match 'Contact your security team'
                } else {
                    $text | Should -Match 'do not prove the server is clean'
                }
                if ($Exposure -eq 'UpdatedOnDiskVerifyRestart') {
                    $text | Should -Match 'server was restarted'
                }
            }

            It 'shows local accounts and tasks and warns about incomplete logs' {
                $script:report.ShellStatus = 'SuspiciousDirectChildFound'
                $script:report.FollowUp.SearchStart = [datetime]'2026-12-08'
                $script:report.EventLogs = @([pscustomobject]@{
                    Log = 'Security'; EventId = 4688; Issues = @('Log is unavailable')
                    Findings = @([pscustomobject]@{ Source = 'Security'; RecordId = 42; TimeCreated = '10:00'; Image = 'cmd.exe'; CommandLine = 'cmd.exe /c whoami' })
                })
                $script:report.FollowUp.EventLogs = @(
                    [pscustomobject]@{ Kind = 'Account'; Issues = @(); Findings = @([pscustomobject]@{ EventData = [pscustomobject]@{ TargetUserName = 'newuser' }; TimeCreated = '10:01'; Source = 'Security'; RecordId = 43 }) }
                    [pscustomobject]@{ Kind = 'ScheduledTask'; Issues = @(); Findings = @([pscustomobject]@{ EventData = [pscustomobject]@{ TaskName = '\Example' }; TimeCreated = '10:02'; Source = 'Security'; RecordId = 44 }) }
                )
                Write-TSxNemesIISSummary -Report $script:report
                $text = ($script:messages.Text -join "`n")
                $text | Should -Match 'cmd.exe /c whoami'
                $text | Should -Match 'newuser'
                $text | Should -Match '\\Example'
                $text | Should -Match 'Log is unavailable'
                $text | Should -Match 'domain controller logs'
            }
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
    }
}
