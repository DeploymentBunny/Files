<#
.SYNOPSIS
    Checks an IIS host for NemesIIS and IIS worker child executables.
.DESCRIPTION
    Read-only triage for CVE-2026-142748. File versions describe the
    installed update, not necessarily what running workers have loaded.
    Process events are indicators, not proof of compromise or its absence.
.PARAMETER Since
    Start of the process-event search, in local time. Defaults to 30 days ago.
.PARAMETER ComputerName
    One or more remote Windows servers. When omitted, the local computer is checked.
.PARAMETER CsvOutput
    Save the detailed report as a CSV file next to the script instead of displaying the summary.
.EXAMPLE
    .\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02 -CsvOutput
#>
[CmdletBinding()]
param(
    [ValidateScript({ $_ -le (Get-Date) })]
    [datetime]$Since = (Get-Date).AddDays(-30),
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,
    [switch]$CsvOutput,
    [Parameter(DontShow)]
    [switch]$InternalRemote
)

Set-StrictMode -Version Latest

function Get-TSxFixedSystemWebVersion {
    param([int]$Build, [version]$Version)

    $clr2 = switch ($Build) {
        14393 { '2.0.50727.8990' }
        17763 { '2.0.50727.9077' }
        { $_ -in 19044, 19045, 20348, 22631, 26100, 26200, 26300, 28000 } { '2.0.50727.9192' }
    }
    if ($Version.Major -eq 2) { return $clr2 }
    if ($Version.Major -ne 4) { return $null }

    if ($Version.Minor -in 6, 7 -and $Build -in 14393, 17763) {
        return '4.7.4152.0'
    }
    if ($Version.Minor -eq 8 -and $Version.Build -lt 9000 -and $Build -in 14393, 17763, 19044, 19045, 20348) {
        return '4.8.4813.0'
    }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -in 19044, 19045, 20348, 22631, 26100, 26200, 28000) {
        return '4.8.9366.0'
    }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -eq 26300) {
        return '4.8.10011.0'
    }
    return $null
}

function Get-TSxWebFileAssessment {
    param([string]$Path, [int]$Build)

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $info = $item.VersionInfo
    $version = [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart)
    $minimum = Get-TSxFixedSystemWebVersion -Build $Build -Version $version
    $status = if (-not $minimum) { 'Unknown' }
              elseif ($version -lt [version]$minimum) { 'BelowFixedVersion' }
              else { 'UpdatedOnDisk' }
    [pscustomobject]@{ Path = $item.FullName; Version = "$version"; FixedVersion = $minimum; Status = $status }
}

function Convert-TSxProcessEvent {
    param($Event, [string]$LogName)

    [xml]$xml = $Event.ToXml()
    $data = @{}
    foreach ($entry in $xml.SelectNodes("/*[local-name()='Event']/*[local-name()='EventData']/*[local-name()='Data']")) {
        $name = $entry.GetAttribute('Name')
        if ($name) { $data[$name] = $entry.InnerText }
    }
    if ($LogName -eq 'Security') {
        $parent = $data['ParentProcessName']
        if (-not $parent) { $parent = $data['ProcessName'] }
        $image = $data['NewProcessName']
        $command = $data['CommandLine']
        $user = if ($data['SubjectDomainName']) { "$($data['SubjectDomainName'])\$($data['SubjectUserName'])" } else { $data['SubjectUserName'] }
    } else {
        $parent = $data['ParentImage']
        $image = $data['Image']
        $command = $data['CommandLine']
        $user = $data['User']
    }
    if (-not $parent -or -not $image) { throw "Event $($Event.RecordId) is missing process or parent image." }
    if ([System.IO.Path]::GetFileName($parent) -notmatch '^w3wp\.exe$' -or
        [System.IO.Path]::GetFileName($image) -notmatch '\.exe$') {
        return
    }
    [pscustomobject]@{
        Source = $LogName; RecordId = $Event.RecordId; TimeCreated = $Event.TimeCreated
        ParentImage = $parent; Image = $image; CommandLine = $command; User = $user
    }
}

function Convert-TSxCreationEvent {
    param($Event, [string]$LogName, [string]$Kind)

    [xml]$xml = $Event.ToXml()
    $data = [ordered]@{}
    $index = 0
    foreach ($entry in $xml.SelectNodes("/*[local-name()='Event']/*[local-name()='EventData']/*[local-name()='Data']")) {
        $index++
        $name = $entry.GetAttribute('Name')
        if (-not $name) { $name = "Data$index" }
        $data[$name] = $entry.InnerText
    }
    if ($data.Count -eq 0) { throw "Event $($Event.RecordId) has no event data." }
    [pscustomobject]@{
        Kind = $Kind; Source = $LogName; EventId = $Event.Id
        RecordId = $Event.RecordId; TimeCreated = $Event.TimeCreated; EventData = [pscustomobject]$data
    }
}

function Get-TSxAuditEvents {
    param(
        [string]$LogName, [int]$EventId, [datetime]$StartTime,
        [ValidateSet('Shell', 'Account', 'ScheduledTask')][string]$Kind = 'Shell'
    )

    $findings = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $oldest = $null
    $enabled = $null
    $count = 0
    try {
        $log = Get-WinEvent -ListLog $LogName -ErrorAction Stop
        $enabled = $log.IsEnabled
        if (-not $enabled) { $issues.Add('Log is disabled; historical coverage is not assured.') }
        if ($log.RecordCount -gt 0) {
            $first = Get-WinEvent -LogName $LogName -Oldest -MaxEvents 1 -ErrorAction Stop
            $oldest = $first.TimeCreated
        } else {
            $issues.Add('Log is empty; historical coverage is not assured.')
        }
        try {
            Get-WinEvent -FilterHashtable @{ LogName = $LogName; Id = $EventId; StartTime = $StartTime } -ErrorAction Stop |
                ForEach-Object {
                    $count++
                    $event = $_
                    try {
                        $finding = if ($Kind -eq 'Shell') {
                            Convert-TSxProcessEvent -Event $event -LogName $LogName
                        } else {
                            Convert-TSxCreationEvent -Event $event -LogName $LogName -Kind $Kind
                        }
                        if ($finding) { $findings.Add($finding) }
                    } catch { $issues.Add("Could not interpret event $($event.RecordId): $($_.Exception.Message)") }
                }
        } catch {
            if ($_.FullyQualifiedErrorId -notmatch '^NoMatchingEventsFound') {
                $issues.Add("Event query failed: $($_.Exception.Message)")
            }
        }
        if ($count -eq 0) { $issues.Add("No event $EventId records found; auditing or retention may be insufficient.") }
        if ($oldest -and $oldest -gt $StartTime) { $issues.Add('The oldest retained event is newer than the requested start time.') }
    } catch {
        $issues.Add("Cannot read log: $($_.Exception.Message)")
    }
    [pscustomobject]@{
        Log = $LogName; EventId = $EventId; Kind = $Kind; Enabled = $enabled; OldestRetainedEvent = $oldest
        EventsExamined = $count; Issues = @($issues.ToArray()); Findings = @($findings.ToArray())
    }
}

function Get-TSxLiveShells {
    $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId = @{}
    foreach ($process in $processes) { $byId[[int]$process.ProcessId] = $process }
    foreach ($process in $processes) {
        if ($process.Name -notmatch '\.exe$') { continue }
        $parent = $byId[[int]$process.ParentProcessId]
        if ($parent -and $parent.Name -ieq 'w3wp.exe' -and $parent.CreationDate -and $process.CreationDate -and
            $parent.CreationDate -le $process.CreationDate) {
            [pscustomobject]@{
                ProcessId = $process.ProcessId; ParentProcessId = $parent.ProcessId
                TimeCreated = $process.CreationDate; Image = $process.ExecutablePath
                CommandLine = $process.CommandLine; ParentImage = $parent.ExecutablePath
            }
        }
    }
}

function Open-TSxReadOnlyTextFile {
    param([string]$Path)

    $stream = [System.IO.FileStream]::new(
        $Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
    try { return [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true) }
    catch { $stream.Dispose(); throw }
}

function Get-TSxPendingReboot {
    $reasons = [System.Collections.Generic.List[string]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    foreach ($check in @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'; Reason = 'Windows component servicing requires a restart' }
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'; Reason = 'Windows Update requires a restart' }
    )) {
        try {
            if (Test-Path -LiteralPath $check.Path -ErrorAction Stop) { $reasons.Add($check.Reason) }
        } catch { $issues.Add("Cannot check $($check.Path): $($_.Exception.Message)") }
    }
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    try {
        $properties = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
        foreach ($name in @('PendingFileRenameOperations', 'PendingFileRenameOperations2')) {
            $property = $properties.PSObject.Properties[$name]
            if ($property -and @($property.Value | Where-Object { $_ }).Count -gt 0) {
                $reasons.Add("File replacements or deletions are waiting for a restart ($name)")
            }
        }
    } catch { $issues.Add("Cannot check ${path}: $($_.Exception.Message)") }
    [pscustomobject]@{
        Status = if ($reasons.Count -gt 0) { 'Yes' } elseif ($issues.Count -gt 0) { 'Unknown' } else { 'No' }
        Reasons = @($reasons.ToArray()); Issues = @($issues.ToArray())
    }
}

function Get-TSxIisLogDirectories {
    param([string]$ConfigPath = (Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'))

    $paths = [System.Collections.Generic.List[string]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $paths.Add([Environment]::ExpandEnvironmentVariables('%SystemDrive%\inetpub\logs\LogFiles'))
    $reader = $null
    try {
        $reader = Open-TSxReadOnlyTextFile -Path $ConfigPath
        [xml]$config = $reader.ReadToEnd()
        foreach ($node in $config.SelectNodes('/configuration/system.applicationHost/sites/siteDefaults/logFile | /configuration/system.applicationHost/sites/site/logFile | /configuration/system.applicationHost/log/centralW3CLogFile')) {
            $directory = $node.GetAttribute('directory')
            if ($directory) { $paths.Add([Environment]::ExpandEnvironmentVariables($directory)) }
            if ($node.HasAttribute('logFormat') -and $node.GetAttribute('logFormat') -ne 'W3C') {
                $issues.Add("A configured IIS log uses $($node.GetAttribute('logFormat')) format; only W3C logs are checked.")
            }
        }
    } catch { $issues.Add("Cannot read IIS log configuration ${ConfigPath}: $($_.Exception.Message)") }
    finally { if ($reader) { $reader.Dispose() } }
    [pscustomobject]@{ Paths = @($paths | Select-Object -Unique); Issues = @($issues.ToArray()) }
}

function Test-TSxShellRequest {
    param([string]$Request)

    $decoded = $Request
    for ($i = 0; $i -lt 2; $i++) {
        $decoded = [System.Net.WebUtility]::UrlDecode($decoded)
        $decoded = [regex]::Replace($decoded, '(?i)%u([0-9a-f]{4})', {
            param($match)
            $code = [convert]::ToInt32($match.Groups[1].Value, 16)
            if ($code -ge 0xd800 -and $code -le 0xdfff) { return $match.Value }
            [string][char]$code
        })
    }
    $decoded = $decoded.Normalize([System.Text.NormalizationForm]::FormKC)
    if ($decoded -match '(?i)(?<![\w-])(?:powershell|pwsh|cmd|wsh|wscript|cscript|bash|sh|whoami|mshta|rundll32|regsvr32)\.exe(?![\w])') {
        return $true
    }
    if ($decoded -match '(?i)(?<![\w-])(?:cmd\s*/[ck]\b|(?:powershell|pwsh)\s+-(?:c(?:ommand)?|e(?:nc(?:odedcommand)?)?|nop(?:rofile)?|w(?:indowstyle)?|executionpolicy|file)\b|(?:wsh|wscript|cscript)\s+(?://[a-z]|[^\s]*\.(?:vbs|vbe|js|jse|wsf|wsh)\b)|(?:whoami|bash|sh)\s+(?:/|-)\w)') {
        return $true
    }
    if ($decoded -match '(?i)(?<![\w])(?:wscript\s*\.\s*shell|shell\s*\.\s*application)(?![\w])') {
        return $true
    }
    return ($decoded -match '(?i)(wscript\s*\.\s*shell|system\s*\.\s*diagnostics\s*\.\s*process|processstartinfo)' -and
        $decoded -match '(?i)(\.\s*(exec|run|start)\s*\(|\bprocess\s*::\s*start\s*\()')
}

function Get-TSxIisLogEvidence {
    param([string[]]$Directories, [datetime]$StartTime)

    $findings = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $seenFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $filesScanned = 0
    $cutoff = $StartTime.ToUniversalTime()
    foreach ($directory in $Directories) {
        try {
            $files = @(Get-ChildItem -LiteralPath $directory -Filter '*.log' -File -Recurse -ErrorAction Stop)
            if ($files.Count -eq 0) { $issues.Add("No IIS log files found in ${directory}.") }
        } catch {
            $issues.Add("Cannot enumerate IIS logs in ${directory}: $($_.Exception.Message)")
            continue
        }
        foreach ($file in $files) {
            if (-not $seenFiles.Add($file.FullName)) { continue }
            $reader = $null
            $fields = @()
            $lineNumber = 0
            $missingFieldsReported = $false
            $invalidRowReported = $false
            try {
                $reader = Open-TSxReadOnlyTextFile -Path $file.FullName
                $filesScanned++
                while ($null -ne ($line = $reader.ReadLine())) {
                    $lineNumber++
                    if ($line -match '^#Fields:\s*(.+)$') {
                        $fields = @($Matches[1] -split '\s+')
                        continue
                    }
                    if (-not $line -or $line.StartsWith('#')) { continue }
                    if ($fields -notcontains 'cs-uri-stem') {
                        if (-not $missingFieldsReported) {
                            $issues.Add("Missing W3C cs-uri-stem field in $($file.FullName); some entries were not checked.")
                            $missingFieldsReported = $true
                        }
                        continue
                    }
                    $values = @($line -split ' ')
                    if ($values.Count -ne $fields.Count) {
                        if (-not $invalidRowReported) {
                            $issues.Add("Malformed W3C log row in $($file.FullName); some entries were not checked.")
                            $invalidRowReported = $true
                        }
                        continue
                    }
                    $row = @{}
                    for ($i = 0; $i -lt $fields.Count; $i++) { $row[$fields[$i]] = $values[$i] }
                    $request = "$($row['cs-uri-stem']) $($row['cs-uri-query'])"
                    if (-not (Test-TSxShellRequest -Request $request)) { continue }
                    $timestamp = [datetime]::MinValue
                    $validTime = [datetime]::TryParseExact(
                        "$($row['date']) $($row['time'])", 'yyyy-MM-dd HH:mm:ss',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
                        [ref]$timestamp)
                    if ($validTime -and $timestamp -lt $cutoff) { continue }
                    if (-not $validTime) { $issues.Add("Cannot determine the UTC timestamp of suspicious entry $($file.FullName):$lineNumber.") }
                    $findings.Add([pscustomobject]@{
                        Path = $file.FullName; LineNumber = $lineNumber
                        TimeUtc = if ($validTime) { $timestamp } else { $null }
                        ClientIP = $row['c-ip']; Method = $row['cs-method']
                        UriStem = $row['cs-uri-stem']; UriQuery = $row['cs-uri-query']
                        HttpStatus = $row['sc-status']; RawLine = $line
                    })
                }
            } catch { $issues.Add("Cannot read IIS log $($file.FullName): $($_.Exception.Message)") }
            finally { if ($reader) { $reader.Dispose() } }
        }
    }
    [pscustomobject]@{
        Directories = @($Directories); FilesScanned = $filesScanned
        Issues = @($issues.ToArray()); Findings = @($findings.ToArray())
    }
}

function Write-TSxNemesIISSummary {
    param([Parameter(Mandatory)]$Report)

    $shellFound = $Report.ShellStatus -eq 'SuspiciousDirectChildFound'
    $requestFound = $Report.IisLogs.Findings.Count -gt 0
    $updated = $Report.ExposureStatus -eq 'UpdatedOnDiskVerifyRestart'
    $color = if ($updated -and -not $requestFound -and $Report.ShellStatus -eq 'NoDirectChildFoundNotProofOfSafety') { 'Cyan' } else { 'Red' }

    Write-Host ''
    Write-Host '============================================================' -ForegroundColor $color
    Write-Host " NEMESIIS - RESULTS FOR $($Report.ComputerName)" -ForegroundColor $color
    Write-Host '============================================================' -ForegroundColor $color

    switch ($Report.ExposureStatus) {
        'UpdatedOnDiskVerifyRestart' {
            Write-Host 'UPDATE: The checked files on disk contain the security update.' -ForegroundColor $color
            Write-Host 'Important: Make sure the server was restarted after the update.'
            Write-Host 'This check cannot tell whether IIS is still using an older file in memory.'
        }
        'PotentiallyVulnerable' {
            Write-Host 'UPDATE: One or more files are older than the security update.' -ForegroundColor $color
            Write-Host 'This server may be vulnerable. Install the correct .NET Framework security update and restart.'
        }
        'IISNotDetected' {
            Write-Host 'UPDATE: Cannot determine the status because the IIS service was not found.' -ForegroundColor $color
            Write-Host 'Check that this is the correct server. Check other web servers separately.'
        }
        default {
            Write-Host 'UPDATE: This check cannot determine whether the server is updated.' -ForegroundColor $color
            Write-Host 'Check the files and error details in the detailed report.'
        }
    }

    Write-Host ''
    switch ($Report.PendingReboot.Status) {
        'Yes' {
            Write-Host 'RESTART: A restart is pending. Arrange a server restart with the responsible team.' -ForegroundColor Yellow
            foreach ($reason in $Report.PendingReboot.Reasons) { Write-Host "  $reason" }
        }
        'No' { Write-Host 'RESTART: No pending restart was detected in the checked Windows settings.' }
        default { Write-Host 'RESTART: The pending restart status could not be determined.' -ForegroundColor Yellow }
    }
    foreach ($issue in $Report.PendingReboot.Issues) { Write-Host "  Restart check warning: $issue" }
    Write-Host 'A pending restart is not proof of an attack. No pending restart does not prove IIS loaded the updated files.'
    Write-Host ''
    if ($shellFound) {
        Write-Host 'PROCESS: An executable started directly by IIS was found.' -ForegroundColor $color
        Write-Host 'This may be normal activity or a security incident. Contact your security team immediately.'
        Write-Host 'Installing an update does not remove an existing compromise.'
        foreach ($log in $Report.EventLogs) {
            foreach ($finding in $log.Findings) {
                Write-Host "  Log: $($finding.Source), record ID: $($finding.RecordId), time: $($finding.TimeCreated)"
                Write-Host "  Process: $($finding.Image)"
                if ($finding.CommandLine) { Write-Host "  Command: $($finding.CommandLine)" }
            }
        }
        foreach ($finding in $Report.LiveShells) {
            Write-Host "  Running now: $($finding.Image), process ID: $($finding.ProcessId), started: $($finding.TimeCreated)"
            if ($finding.CommandLine) { Write-Host "  Command: $($finding.CommandLine)" }
        }

    } elseif ($Report.ShellStatus -eq 'NoDirectChildFoundNotProofOfSafety') {
        Write-Host 'PROCESS: No evidence was found that IIS directly started an executable.' -ForegroundColor $color
        Write-Host "The search began at $($Report.SearchStart). No findings do not prove the server is clean."
        Write-Host 'Only executables started directly by IIS are checked.'
    } else {
        Write-Host 'SHELL: The check could not be completed. Shell activity is unknown.' -ForegroundColor $color
    }

    if ($requestFound) {
        Write-Host ''
        Write-Host 'IIS LOG: A request referencing a shell, command tool, or process-start code was found.' -ForegroundColor Red
        Write-Host 'This is a possible attack. The request and HTTP status alone do not prove that the command ran.'
        Write-Host 'Contact your security team immediately and investigate the server and related logs.'
        foreach ($finding in $Report.IisLogs.Findings) {
            Write-Host "  UTC: $($finding.TimeUtc), client: $($finding.ClientIP), HTTP status: $($finding.HttpStatus)"
            Write-Host "  Log: $($finding.Path), line: $($finding.LineNumber)"
            if ($finding.HttpStatus -eq '200') {
                Write-Host '  HTTP 200 means the server returned success; it does not confirm the command executed.'
            }
        }
    }
    if ($shellFound -or $requestFound) {
        Write-Host ''
        Write-Host "ACCOUNTS AND SCHEDULED TASKS: Local logs from $($Report.FollowUp.SearchStart) until now."
        foreach ($kind in @('Account', 'ScheduledTask')) {
            $label = if ($kind -eq 'Account') { 'Accounts created' } else { 'Scheduled tasks created' }
            $matches = @($Report.FollowUp.EventLogs | Where-Object Kind -eq $kind | ForEach-Object { $_.Findings })
            Write-Host "  ${label}: $($matches.Count) log events."
            foreach ($finding in $matches) {
                $nameField = if ($kind -eq 'Account') { 'TargetUserName' } else { 'TaskName' }
                $property = $finding.EventData.PSObject.Properties[$nameField]
                $name = if ($property -and $property.Value) { $property.Value } else { '(name missing from event)' }
                Write-Host "    $name - time: $($finding.TimeCreated), log: $($finding.Source), record ID: $($finding.RecordId)"
            }
        }
        Write-Host 'The same task may appear in multiple logs. These events do not prove who created it.'
        Write-Host 'Check domain controller logs separately for domain accounts.'
    }

    $logs = @($Report.EventLogs) + @($Report.FollowUp.EventLogs)
    $logsWithIssues = @($logs | Where-Object { $_.Issues.Count -gt 0 })
    if ($logsWithIssues.Count -gt 0 -or $Report.LiveProcessIssue -or $Report.IisLogs.Issues.Count -gt 0) {
        Write-Host ''
        Write-Host 'WARNING: Events may have been missed because logs or process information are incomplete.' -ForegroundColor Red
        foreach ($log in $logsWithIssues) {
            Write-Host "  $($log.Log), event ID $($log.EventId):"
            foreach ($issue in @($log.Issues | Select-Object -First 3)) { Write-Host "    $issue" }
            if ($log.Issues.Count -gt 3) { Write-Host '    See the report for more details.' }
        }
        if ($Report.LiveProcessIssue) { Write-Host "  Could not check running processes: $($Report.LiveProcessIssue)" }
        foreach ($issue in @($Report.IisLogs.Issues | Select-Object -First 3)) { Write-Host "  IIS log: $issue" }
        if ($Report.IisLogs.Issues.Count -gt 3) { Write-Host '  See the report for more IIS log details.' }
        Write-Host 'Missing events do not prove nothing happened. Check logging and other security data.'
    }
    Write-Host ''
    Write-Host 'The detailed report contains file versions, findings, and errors.'
    foreach ($issue in $Report.PlatformIssues) { Write-Host "  $issue" }
    Write-Host '============================================================' -ForegroundColor $color
    Write-Host ''
}

function Invoke-TSxLocalAssessment {
param([datetime]$Since)

if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
    throw 'Run this script in 64-bit PowerShell to avoid filesystem and registry redirection.'
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script as administrator to inspect IIS and the Security event log.'
}

$issues = [System.Collections.Generic.List[string]]::new()
$files = [System.Collections.Generic.List[object]]::new()
$build = 0
$iis = $null
try {
    $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    $build = [int]$os.CurrentBuildNumber
    $iis = Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC' -ErrorAction Stop
    foreach ($root in @('Framework', 'Framework64')) {
        $base = Join-Path $env:windir "Microsoft.NET\$root"
        if (-not (Test-Path -LiteralPath $base -ErrorAction Stop)) { continue }
        foreach ($runtime in @('v2.0.50727', 'v4.0.30319')) {
            $path = Join-Path (Join-Path $base $runtime) 'System.Web.dll'
            if (Test-Path -LiteralPath $path -ErrorAction Stop) {
                try { $files.Add((Get-TSxWebFileAssessment -Path $path -Build $build)) }
                catch { $issues.Add("Cannot assess ${path}: $($_.Exception.Message)") }
            }
        }
    }
    foreach ($relative in @(
        'assembly\GAC_32\System.Web', 'assembly\GAC_64\System.Web', 'assembly\GAC_MSIL\System.Web',
        'Microsoft.NET\assembly\GAC_32\System.Web', 'Microsoft.NET\assembly\GAC_64\System.Web',
        'Microsoft.NET\assembly\GAC_MSIL\System.Web'
    )) {
        $base = Join-Path $env:windir $relative
        if (-not (Test-Path -LiteralPath $base -ErrorAction Stop)) { continue }
        try {
            Get-ChildItem -LiteralPath $base -Filter 'System.Web.dll' -File -Recurse -ErrorAction Stop | ForEach-Object {
                try { $files.Add((Get-TSxWebFileAssessment -Path $_.FullName -Build $build)) }
                catch { $issues.Add("Cannot assess $($_.TargetObject): $($_.Exception.Message)") }
            }
        } catch { $issues.Add("Cannot enumerate ${base}: $($_.Exception.Message)") }
    }
} catch { $issues.Add("Platform assessment failed: $($_.Exception.Message)") }

$status = if ($null -eq $iis -or $build -eq 0) { 'Unknown' }
          elseif (-not $iis) { 'IISNotDetected' }
          elseif (@($files | Where-Object Status -eq 'BelowFixedVersion').Count -gt 0) { 'PotentiallyVulnerable' }
          elseif ($files.Count -eq 0 -or $issues.Count -gt 0 -or @($files | Where-Object Status -eq 'Unknown').Count -gt 0) { 'Unknown' }
          else { 'UpdatedOnDiskVerifyRestart' }

$eventLogs = @(
    Get-TSxAuditEvents -LogName 'Security' -EventId 4688 -StartTime $Since
    Get-TSxAuditEvents -LogName 'Microsoft-Windows-Sysmon/Operational' -EventId 1 -StartTime $Since
)
$live = @()
$liveIssue = $null
try { $live = @(Get-TSxLiveShells) } catch { $liveIssue = $_.Exception.Message }
$iisLogConfig = Get-TSxIisLogDirectories
$iisLogs = Get-TSxIisLogEvidence -Directories $iisLogConfig.Paths -StartTime $Since
$iisLogs.Issues = @($iisLogConfig.Issues) + @($iisLogs.Issues)
$pendingReboot = Get-TSxPendingReboot
$findingCount = @($eventLogs | ForEach-Object { $_.Findings }).Count + $live.Count
$followUpStart = (Get-Date).AddHours(-24)
$followUpLogs = @()
if ($findingCount -gt 0 -or $iisLogs.Findings.Count -gt 0) {
    $followUpLogs = @(
        Get-TSxAuditEvents -LogName 'Security' -EventId 4720 -StartTime $followUpStart -Kind Account
        Get-TSxAuditEvents -LogName 'Security' -EventId 4698 -StartTime $followUpStart -Kind ScheduledTask
        Get-TSxAuditEvents -LogName 'Microsoft-Windows-TaskScheduler/Operational' -EventId 106 -StartTime $followUpStart -Kind ScheduledTask
    )
}

$report = [pscustomobject]@{
    ComputerName = $env:COMPUTERNAME
    CheckedAt = Get-Date
    CVE = 'CVE-2026-142748'
    OSBuild = $build
    IISServiceInstalled = $iis
    ExposureStatus = $status
    SystemWebFiles = @($files.ToArray())
    PlatformIssues = @($issues.ToArray())
    SearchStart = $Since
    ShellStatus = if ($findingCount -gt 0) { 'SuspiciousDirectChildFound' } else { 'NoDirectChildFoundNotProofOfSafety' }
    EventLogs = $eventLogs
    LiveShells = $live
    LiveProcessIssue = $liveIssue
    IisLogs = $iisLogs
    PendingReboot = $pendingReboot
    FollowUp = [pscustomobject]@{
        Status = if ($findingCount -gt 0 -or $iisLogs.Findings.Count -gt 0) { 'Checked' } else { 'NotRunNoShellFinding' }
        SearchStart = if ($findingCount -gt 0 -or $iisLogs.Findings.Count -gt 0) { $followUpStart } else { $null }
        EventLogs = $followUpLogs
    }
}
$report
}

function New-TSxRemoteFailureReport {
    param([string]$Server, [datetime]$StartTime, [string]$Message)

    [pscustomobject]@{
        ComputerName = $Server; CheckedAt = Get-Date; CVE = 'CVE-2026-142748'
        OSBuild = $null; IISServiceInstalled = $null; ExposureStatus = 'Unknown'
        SystemWebFiles = @(); PlatformIssues = @("Remote check failed: $Message")
        SearchStart = $StartTime; ShellStatus = 'Unknown'; EventLogs = @()
        LiveShells = @(); LiveProcessIssue = $null
        PendingReboot = [pscustomobject]@{ Status = 'Unknown'; Reasons = @(); Issues = @('Remote restart status was not checked.') }
        IisLogs = [pscustomobject]@{ Directories = @(); FilesScanned = 0; Issues = @('Remote IIS logs were not checked.'); Findings = @() }
        FollowUp = [pscustomobject]@{ Status = 'NotRun'; SearchStart = $null; EventLogs = @() }
    }
}

function Get-TSxReports {
    param([string[]]$ComputerName, [datetime]$Since, [string]$ScriptPath)
    if ($ComputerName) {
        $scriptText = Get-Content -LiteralPath $ScriptPath -Raw -ErrorAction Stop
        foreach ($server in $ComputerName) {
            try {
                $remoteResults = @(Invoke-Command -ComputerName $server -ErrorAction Stop -ScriptBlock {
                    param($Source, $StartTime)
                    & ([scriptblock]::Create($Source)) -Since $StartTime -InternalRemote
                } -ArgumentList $scriptText, $Since)
                if ($remoteResults.Count -ne 1 -or -not $remoteResults[0].PSObject.Properties['ExposureStatus']) {
                    throw "The remote check returned $($remoteResults.Count) reports instead of one valid report."
                }
                $remoteResults[0]
            } catch {
                New-TSxRemoteFailureReport -Server $server -StartTime $Since -Message $_.Exception.Message
            }
        }
    } else {
        Invoke-TSxLocalAssessment -Since $Since
    }
}

function ConvertTo-TSxExcelText {
    param([AllowEmptyString()][string]$Text)

    if ($Text -match '^[\s]*[=+\-@]') { return "'$Text" }
    return $Text
}

function Export-TSxReports {
    param([object[]]$Reports, [string]$Path)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($report in $Reports) {
        $requestFound = $report.IisLogs.Findings.Count -gt 0
        $processFound = $report.ShellStatus -eq 'SuspiciousDirectChildFound'
        $result = if ($processFound -or $requestFound) { 'INVESTIGATE' }
                  elseif ($report.ExposureStatus -eq 'PotentiallyVulnerable') { 'UPDATE REQUIRED' }
                  elseif ($report.ExposureStatus -eq 'UpdatedOnDiskVerifyRestart' -and $report.ShellStatus -eq 'NoDirectChildFoundNotProofOfSafety') { 'UPDATED ON DISK' }
                  else { 'UNKNOWN' }
        $update = switch ($report.ExposureStatus) {
            'UpdatedOnDiskVerifyRestart' { 'Updated on disk; verify restart' }
            'PotentiallyVulnerable' { 'One or more files are outdated' }
            'IISNotDetected' { 'IIS service not found' }
            default { 'Unknown' }
        }
        $shell = switch ($report.ShellStatus) {
            'SuspiciousDirectChildFound' { 'IIS child executable found' }
            'NoDirectChildFoundNotProofOfSafety' { 'Not found; not proof of safety' }
            default { 'Unknown' }
        }
        $action = if ($processFound -or $requestFound) { 'Contact security team, investigate, and install the update if needed.' }
                  elseif ($report.ExposureStatus -eq 'PotentiallyVulnerable') { 'Install the security update and restart.' }
                  elseif ($result -eq 'UPDATED ON DISK') { 'Verify restart and review logging gaps.' }
                  else { 'Investigate why the check could not determine the status.' }
        if ($report.PendingReboot.Status -eq 'Yes') { $action += ' Arrange the pending server restart.' }

        $evidence = [System.Collections.Generic.List[object]]::new()
        $evidence.Add([pscustomobject]@{
            Type = 'Summary'; Time = $report.CheckedAt; Item = $report.CVE; Source = ''
            Details = "OS build: $($report.OSBuild); IIS service installed: $($report.IISServiceInstalled); search start: $($report.SearchStart); follow-up: $($report.FollowUp.Status); follow-up start: $($report.FollowUp.SearchStart)"
        })
        foreach ($reason in $report.PendingReboot.Reasons) {
            $evidence.Add([pscustomobject]@{ Type = 'Pending restart'; Time = ''; Item = ''; Source = 'Windows registry'; Details = $reason })
        }
        foreach ($issue in $report.PendingReboot.Issues) {
            $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = 'Pending restart'; Source = 'Windows registry'; Details = $issue })
        }
        foreach ($file in $report.SystemWebFiles) {
            $evidence.Add([pscustomobject]@{ Type = 'System.Web file'; Time = ''; Item = $file.Path; Source = 'Disk'; Details = "Version: $($file.Version); fixed version: $($file.FixedVersion); status: $($file.Status)" })
        }
        foreach ($log in $report.EventLogs + $report.FollowUp.EventLogs) {
            $evidence.Add([pscustomobject]@{ Type = 'Event log coverage'; Time = $log.OldestRetainedEvent; Item = "Event ID $($log.EventId)"; Source = $log.Log; Details = "Enabled: $($log.Enabled); events examined: $($log.EventsExamined); time is the oldest retained event" })
            foreach ($issue in $log.Issues) {
                $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = "Event ID $($log.EventId)"; Source = $log.Log; Details = $issue })
            }
            foreach ($finding in $log.Findings) {
                if ($log.Kind -eq 'Shell') {
                    $evidence.Add([pscustomobject]@{ Type = 'IIS child process'; Time = $finding.TimeCreated; Item = $finding.Image; Source = "$($finding.Source), record $($finding.RecordId)"; Details = "Parent: $($finding.ParentImage); user: $($finding.User); command: $($finding.CommandLine)" })
                } else {
                    $nameField = if ($log.Kind -eq 'Account') { 'TargetUserName' } else { 'TaskName' }
                    $nameProperty = $finding.EventData.PSObject.Properties[$nameField]
                    $name = if ($nameProperty -and $nameProperty.Value) { [string]$nameProperty.Value } else { '(name missing)' }
                    $type = if ($log.Kind -eq 'Account') { 'Account created' } else { 'Scheduled task created' }
                    $details = @($finding.EventData.PSObject.Properties | ForEach-Object { "$($_.Name): $($_.Value)" }) -join '; '
                    $evidence.Add([pscustomobject]@{ Type = $type; Time = $finding.TimeCreated; Item = $name; Source = "$($finding.Source), event $($finding.EventId), record $($finding.RecordId)"; Details = $details })
                }
            }
        }
        foreach ($finding in $report.LiveShells) {
            $evidence.Add([pscustomobject]@{ Type = 'Running IIS child process'; Time = $finding.TimeCreated; Item = $finding.Image; Source = "Process ID $($finding.ProcessId)"; Details = "Parent: $($finding.ParentImage); parent process ID: $($finding.ParentProcessId); command: $($finding.CommandLine)" })
        }
        $evidence.Add([pscustomobject]@{ Type = 'IIS log coverage'; Time = ''; Item = "$($report.IisLogs.FilesScanned) files scanned"; Source = $report.IisLogs.Directories -join '; '; Details = 'Only accessible W3C log files were checked.' })
        foreach ($finding in $report.IisLogs.Findings) {
            $evidence.Add([pscustomobject]@{ Type = 'Suspicious IIS request'; Time = $finding.TimeUtc; Item = "Client: $($finding.ClientIP); HTTP: $($finding.HttpStatus)"; Source = "$($finding.Path), line $($finding.LineNumber)"; Details = $finding.RawLine })
        }
        foreach ($issue in @($report.PlatformIssues) + @($report.IisLogs.Issues)) {
            $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = ''; Source = ''; Details = $issue })
        }
        if ($report.LiveProcessIssue) {
            $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = 'Running processes'; Source = ''; Details = $report.LiveProcessIssue })
        }

        foreach ($entry in $evidence) {
            $details = [string]$entry.Details
            $parts = [Math]::Max(1, [Math]::Ceiling($details.Length / 30000.0))
            for ($part = 0; $part -lt $parts; $part++) {
                $offset = $part * 30000
                $length = [Math]::Min(30000, $details.Length - $offset)
                $rows.Add([pscustomobject]@{
                    Server = ConvertTo-TSxExcelText ([string]$report.ComputerName); Result = $result; Update = $update; Shell = $shell
                    PendingReboot = $report.PendingReboot.Status
                    Type = if ($parts -gt 1) { "$($entry.Type) (part $($part + 1) of $parts)" } else { $entry.Type }
                    Time = $entry.Time; Item = ConvertTo-TSxExcelText ([string]$entry.Item); Source = ConvertTo-TSxExcelText ([string]$entry.Source)
                    Details = ConvertTo-TSxExcelText ($details.Substring($offset, $length)); Action = $action
                })
            }
        }
    }
    $rows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -UseCulture -ErrorAction Stop
}

if ($InternalRemote) {
    Invoke-TSxLocalAssessment -Since $Since
    return
}

$reports = @(Get-TSxReports -ComputerName $ComputerName -Since $Since -ScriptPath $PSCommandPath)
if ($CsvOutput) {
    $csvPath = Join-Path $PSScriptRoot (([IO.Path]::GetFileNameWithoutExtension($PSCommandPath)) + '.csv')
    Export-TSxReports -Reports $reports -Path $csvPath
    Write-Host "Report saved to: $csvPath"
} else {
    foreach ($result in $reports) {
        Write-TSxNemesIISSummary -Report $result
    }
}