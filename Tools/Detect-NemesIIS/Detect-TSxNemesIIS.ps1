<#
.SYNOPSIS
    Checks an IIS host for NemesIIS, process chains and persistence indicators.
.DESCRIPTION
    Read-only triage for CVE-2026-142748. File versions describe the
    installed update, not necessarily what running workers have loaded.
    Process events are indicators, not proof of compromise or its absence.
    Each invocation writes a complete log and CSV next to the script when output is writable.
    Historical checks start at 1 December 2026 00:00 local time.
.PARAMETER ComputerName
    One or more remote Windows servers. When omitted, the local computer is checked.
.PARAMETER CsvOutput
    Suppress the text summary; the CSV report is saved on every invocation.
.EXAMPLE
    .\Detect-TSxNemesIIS.ps1 -ComputerName SERVER01,SERVER02 -CsvOutput
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,
    [switch]$CsvOutput,
    [Parameter(DontShow)]
    [switch]$InternalRemote
)

Set-StrictMode -Version Latest
$Since = [datetime]'2026-12-01'

function Write-TSxProgress {
    param([int]$Id, [string]$Activity, [string]$Status, [int]$PercentComplete = -1, [switch]$Completed)

    if (-not $Completed) { Write-Host "${Activity}: $Status" }
    Write-Progress @PSBoundParameters
}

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

function Get-TSxIisPlatform {
    param([AllowNull()][object]$ServiceInstalled)

    $version = $null
    $versionStatus = if ($null -eq $ServiceInstalled) { 'Unknown' } elseif ($ServiceInstalled) { 'Unknown' } else { 'NotInstalled' }
    $serviceStatus = if ($null -eq $ServiceInstalled) { 'Unknown' } elseif ($ServiceInstalled) { 'Unknown' } else { 'NotInstalled' }
    $legacy = $null
    $issues = [System.Collections.Generic.List[string]]::new()
    if ($ServiceInstalled) {
        try {
            $registration = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\InetStp' -ErrorAction Stop
            $majorProperty = $registration.PSObject.Properties['MajorVersion']
            $minorProperty = $registration.PSObject.Properties['MinorVersion']
            $major = 0
            $minor = 0
            if (-not $majorProperty -or -not $minorProperty -or
                -not [int]::TryParse([string]$majorProperty.Value, [ref]$major) -or
                -not [int]::TryParse([string]$minorProperty.Value, [ref]$minor) -or
                $major -lt 1 -or $minor -lt 0) {
                throw 'MajorVersion or MinorVersion is missing or invalid.'
            }
            $version = "${major}.${minor}"
            $versionStatus = 'Known'
            $legacy = [version]$version -le [version]'8.5'
        }
        catch { $issues.Add("Cannot determine IIS version: $($_.Exception.Message)") }
        try {
            $serviceStatus = [string](Get-Service -Name 'W3SVC' -ErrorAction Stop).Status
            if ([string]::IsNullOrWhiteSpace($serviceStatus)) { throw 'Service status is empty.' }
        }
        catch {
            $serviceStatus = 'Unknown'
            $issues.Add("Cannot determine IIS service status: $($_.Exception.Message)")
        }
    }
    [pscustomobject]@{ Version = $version; VersionStatus = $versionStatus; ServiceStatus = $serviceStatus; Legacy = $legacy; Issues = @($issues.ToArray()) }
}

function Get-TSxAspNetFeatures {
    $features = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $found = @()
    try { $found = @(Get-WindowsOptionalFeature -Online -FeatureName 'IIS-ASPNET*' -ErrorAction Stop) }
    catch { $issues.Add("Cannot query ASP.NET Framework IIS features: $($_.Exception.Message)") }
    foreach ($name in @('IIS-ASPNET', 'IIS-ASPNET45')) {
        $matches = @($found | Where-Object { $_.PSObject.Properties['FeatureName'] -and $_.FeatureName -eq $name })
        $state = if ($matches.Count -eq 1 -and $matches[0].PSObject.Properties['State']) { [string]$matches[0].State } else { 'Unknown' }
        if ($state -notin @('Enabled', 'Disabled', 'DisabledWithPayloadRemoved')) {
            if ($issues.Count -eq 0 -or $found.Count -gt 0) {
                $issues.Add("ASP.NET Framework IIS feature ${name} has an unavailable or pending state: $state.")
            }
            $state = 'Unknown'
        }
        $features.Add([pscustomobject]@{ Name = $name; State = $state })
    }
    $status = if (@($features | Where-Object State -eq 'Enabled').Count -gt 0) { 'Enabled' }
    elseif (@($features | Where-Object State -eq 'Unknown').Count -gt 0) { 'Unknown' }
    else { 'Disabled' }
    [pscustomobject]@{ Status = $status; Features = @($features.ToArray()); Issues = @($issues.ToArray()) }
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
    param($Event, [string]$LogName, [switch]$IncludeAll)

    [xml]$xml = $Event.ToXml()
    $data = @{}
    foreach ($entry in $xml.SelectNodes("/*[local-name()='Event']/*[local-name()='EventData']/*[local-name()='Data']")) {
        $name = $entry.GetAttribute('Name')
        if ($name) { $data[$name] = $entry.InnerText }
    }
    if ($LogName -eq 'Security') {
        $parent = $data['ParentProcessName']
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq '-') { $parent = $data['ProcessName'] }
        $image = $data['NewProcessName']
        $command = $data['CommandLine']
        $user = if ($data['SubjectDomainName']) { "$($data['SubjectDomainName'])\$($data['SubjectUserName'])" } else { $data['SubjectUserName'] }
    }
    else {
        $parent = $data['ParentImage']
        $image = $data['Image']
        $command = $data['CommandLine']
        $user = $data['User']
    }
    $missing = @(
        if ([string]::IsNullOrWhiteSpace($image) -or $image -eq '-') {
            if ($LogName -eq 'Security') { 'NewProcessName' } else { 'Image' }
        }
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq '-') {
            if ($LogName -eq 'Security') { 'ParentProcessName/ProcessName' } else { 'ParentImage' }
        }
    )
    if ($missing.Count -gt 0) { throw "Event $($Event.RecordId) is missing or has an empty value for: $($missing -join ', ')." }
    if (-not $IncludeAll -and ([System.IO.Path]::GetFileName($parent) -notmatch '^w3wp\.exe$' -or
        [System.IO.Path]::GetFileName($image) -notmatch '\.exe$')) {
        return
    }
    [pscustomobject]@{
        Source = $LogName; RecordId = $Event.RecordId; TimeCreated = $Event.TimeCreated
        ParentImage = $parent; Image = $image; CommandLine = $command; User = $user
        ProcessId = if ($LogName -eq 'Security') { $data['NewProcessId'] } else { $data['ProcessId'] }
        ParentProcessId = if ($LogName -eq 'Security') { $data['ProcessId'] } else { $data['ParentProcessId'] }
        ProcessGuid = $data['ProcessGuid']; ParentProcessGuid = $data['ParentProcessGuid']
    }
}

function Select-TSxIisProcessChains {
    param([object[]]$Processes)

    $known = @{}
    foreach ($process in @($Processes | Sort-Object TimeCreated, RecordId)) {
        $key = $null
        $parentKey = $null
        if ($process.Source -ne 'Security' -and $process.ProcessGuid) {
            $key = "GUID:$($process.ProcessGuid)"
            $parentKey = "GUID:$($process.ParentProcessGuid)"
        } elseif ($process.ProcessId -and $process.ParentProcessId) {
            try {
                $pidValue = [Convert]::ToInt64(([string]$process.ProcessId -replace '^0x', ''), $(if ([string]$process.ProcessId -match '^0x') { 16 } else { 10 }))
                $ppidValue = [Convert]::ToInt64(([string]$process.ParentProcessId -replace '^0x', ''), $(if ([string]$process.ParentProcessId -match '^0x') { 16 } else { 10 }))
                $key = "PID:$pidValue"
                $parentKey = "PID:$ppidValue"
            } catch { throw "Cannot interpret process IDs in event $($process.RecordId): $($_.Exception.Message)" }
        }
        $chain = $null
        if ([IO.Path]::GetFileName($process.ParentImage) -ieq 'w3wp.exe') {
            $chain = "$($process.ParentImage) -> $($process.Image)"
        } elseif ($parentKey -and $known.ContainsKey($parentKey)) {
            $parent = $known[$parentKey]
            $timeMatches = $parent.TimeCreated -lt $process.TimeCreated -or
                ($process.ProcessGuid -and $parent.TimeCreated -eq $process.TimeCreated)
            if ($parent.Chain -and $parent.Image -ieq $process.ParentImage -and $timeMatches) {
                $chain = "$($parent.Chain) -> $($process.Image)"
            }
        }
        if ($key) {
            # Overwrite even unrelated processes so a reused PID cannot inherit an old IIS chain.
            $known[$key] = [pscustomobject]@{ Image = $process.Image; TimeCreated = $process.TimeCreated; Chain = $chain }
        }
        if ($chain -and $process.Image -match '\.exe$') {
            $process | Add-Member -NotePropertyName ProcessChain -NotePropertyValue $chain -Force
            $process
        }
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
    $availability = 'Unknown'
    $processRows = [System.Collections.Generic.List[object]]::new()
    $eventParseIssues = [System.Collections.Generic.List[string]]::new()
    Write-TSxProgress -Id 1 -Activity 'Checking Windows event logs' -Status "Reading $LogName, event ID $EventId"
    try {
        $log = Get-WinEvent -ListLog $LogName -ErrorAction Stop
        $availability = 'Available'
        $enabled = $log.IsEnabled
        if (-not $enabled) { $issues.Add('Log is disabled; historical coverage is not assured.') }
        if ($log.RecordCount -gt 0) {
            $first = Get-WinEvent -LogName $LogName -Oldest -MaxEvents 1 -ErrorAction Stop
            $oldest = $first.TimeCreated
        }
        else {
            $issues.Add('Log is empty; historical coverage is not assured.')
        }
        try {
            Get-WinEvent -FilterHashtable @{ LogName = $LogName; Id = $EventId; StartTime = $StartTime } -ErrorAction Stop |
            ForEach-Object {
                $count++
                if ($count % 5000 -eq 0) {
                    Write-TSxProgress -Id 1 -Activity 'Checking Windows event logs' -Status "Reading $LogName, event ID $EventId - $count events examined"
                }
                $event = $_
                try {
                    $finding = if ($Kind -eq 'Shell') {
                        Convert-TSxProcessEvent -Event $event -LogName $LogName -IncludeAll
                    }
                    else {
                        Convert-TSxCreationEvent -Event $event -LogName $LogName -Kind $Kind
                    }
                    if ($finding) {
                        if ($Kind -eq 'Shell') { $processRows.Add($finding) }
                        else { $findings.Add($finding) }
                    }
                }
                catch { $eventParseIssues.Add("Could not interpret event $($event.RecordId): $($_.Exception.Message)") }
            }
        }
        catch {
            if ($_.FullyQualifiedErrorId -notmatch '^NoMatchingEventsFound') {
                $issues.Add("Event query failed: $($_.Exception.Message)")
            }
        }
        if ($count -eq 0 -and $Kind -eq 'Shell') { $issues.Add("No event $EventId records found; auditing or retention may be insufficient.") }
        if ($eventParseIssues.Count -gt 0) {
            $issues.Add("Could not interpret $($eventParseIssues.Count) event(s); see detailed results for record IDs and errors.")
        }
        if ($oldest -and $oldest -gt $StartTime) { $issues.Add('The oldest retained event is newer than the requested start time.') }
    }
    catch {
        if ($availability -eq 'Unknown' -and $LogName -eq 'Microsoft-Windows-Sysmon/Operational' -and
            $_.FullyQualifiedErrorId -match '^NoMatchingLogsFound,') {
            $availability = 'NotPresent'
        }
        else {
            $issues.Add("Cannot read log: $($_.Exception.Message)")
        }
    }
    if ($Kind -eq 'Shell') {
        try {
            foreach ($finding in @(Select-TSxIisProcessChains -Processes $processRows.ToArray())) { $findings.Add($finding) }
        } catch { $issues.Add("Process chain analysis incomplete: $($_.Exception.Message)") }
        if (@($processRows | Where-Object { -not $_.ProcessId -or -not $_.ParentProcessId }).Count -gt 0) {
            $issues.Add('Some process records lack IDs; only direct IIS children can be identified in those records.')
        }
    }
    Write-TSxProgress -Id 1 -Activity 'Checking Windows event logs' -Completed
    [pscustomobject]@{
        Log = $LogName; EventId = $EventId; Kind = $Kind; Availability = $availability; Enabled = $enabled; OldestRetainedEvent = $oldest
        EventsExamined = $count; Issues = @($issues.ToArray()); EventParseIssues = @($eventParseIssues.ToArray()); Findings = @($findings.ToArray())
    }
}

function Get-TSxLiveShells {
    $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $byId = @{}
    foreach ($process in $processes) { $byId[[int]$process.ProcessId] = $process }
    foreach ($process in $processes) {
        if ($process.Name -notmatch '\.exe$') { continue }
        $child = $process
        $seen = @{}
        $images = [System.Collections.Generic.List[string]]::new()
        $images.Add([string]$process.Name)
        $root = $null
        while ($child -and -not $seen.ContainsKey([int]$child.ProcessId)) {
            $seen[[int]$child.ProcessId] = $true
            $parent = $byId[[int]$child.ParentProcessId]
            if (-not $parent -or -not $parent.CreationDate -or -not $child.CreationDate -or $parent.CreationDate -gt $child.CreationDate) { break }
            $images.Insert(0, [string]$parent.Name)
            if ($parent.Name -ieq 'w3wp.exe') { $root = $parent; break }
            $child = $parent
        }
        if ($root) {
            [pscustomobject]@{
                ProcessId = $process.ProcessId; ParentProcessId = $process.ParentProcessId
                TimeCreated = $process.CreationDate; Image = $process.ExecutablePath
                CommandLine = $process.CommandLine; ParentImage = $byId[[int]$process.ParentProcessId].ExecutablePath
                ProcessChain = $images -join ' -> '
            }
        }
    }
}

function Get-TSxMappedModuleVersion {
    param([int]$ProcessId, [IntPtr]$BaseAddress, [int]$Size)

    if (-not ('TSxNemesIIS.MappedVersionReader' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
namespace TSxNemesIIS {
    public static class MappedVersionReader {
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr OpenProcess(uint access, bool inherit, int id);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, IntPtr size, out IntPtr read);
        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr handle);

        static byte[] Read(IntPtr process, IntPtr address, int imageSize, long offset, int count) {
            if (offset < 0 || count < 0 || offset > (long)imageSize - count)
                throw new InvalidDataException("Version resource points outside the mapped module.");
            var data = new byte[count];
            IntPtr read;
            if (!ReadProcessMemory(process, new IntPtr(checked(address.ToInt64() + offset)), data, new IntPtr(count), out read))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (read.ToInt64() != count) throw new IOException("Incomplete read of mapped module.");
            return data;
        }

        static uint ResourceEntry(IntPtr process, IntPtr address, int imageSize, uint resource, uint directory, bool versionType) {
            var header = Read(process, address, imageSize, (long)resource + directory, 16);
            int count = BitConverter.ToUInt16(header, 12) + BitConverter.ToUInt16(header, 14);
            if (count < 1 || count > 4096) throw new InvalidDataException("Invalid resource directory.");
            var entries = Read(process, address, imageSize, (long)resource + directory + 16, checked(count * 8));
            for (int i = 0; i < count; i++) {
                uint name = BitConverter.ToUInt32(entries, i * 8);
                if (!versionType || name == 16) return BitConverter.ToUInt32(entries, i * 8 + 4);
            }
            throw new InvalidDataException("No version resource in the mapped module.");
        }

        public static string ReadVersion(int id, IntPtr address, int imageSize) {
            // Read only the mapped PE resource, never the current file at the module path.
            IntPtr process = OpenProcess(0x1010, false, id);
            if (process == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            try {
                var dos = Read(process, address, imageSize, 0, 64);
                if (BitConverter.ToUInt16(dos, 0) != 0x5a4d) throw new InvalidDataException("Missing DOS header.");
                int peOffset = BitConverter.ToInt32(dos, 60);
                var pe = Read(process, address, imageSize, peOffset, 24);
                if (BitConverter.ToUInt32(pe, 0) != 0x4550) throw new InvalidDataException("Missing PE header.");
                int optionalSize = BitConverter.ToUInt16(pe, 20);
                var optional = Read(process, address, imageSize, (long)peOffset + 24, optionalSize);
                ushort magic = BitConverter.ToUInt16(optional, 0);
                int directories = magic == 0x20b ? 112 : magic == 0x10b ? 96 : -1;
                if (directories < 0 || optional.Length < directories + 24)
                    throw new InvalidDataException("Unsupported PE optional header.");
                uint resource = BitConverter.ToUInt32(optional, directories + 16);
                if (resource == 0) throw new InvalidDataException("Mapped module has no resource directory.");
                uint entry = ResourceEntry(process, address, imageSize, resource, 0, true);
                for (int depth = 0; (entry & 0x80000000) != 0; depth++) {
                    if (depth >= 3) throw new InvalidDataException("Unexpected resource directory depth.");
                    entry = ResourceEntry(process, address, imageSize, resource, entry & 0x7fffffff, false);
                }
                var descriptor = Read(process, address, imageSize, (long)resource + entry, 16);
                uint rva = BitConverter.ToUInt32(descriptor, 0);
                uint length = BitConverter.ToUInt32(descriptor, 4);
                if (length < 92 || length > 1048576) throw new InvalidDataException("Invalid version resource size.");
                var version = Read(process, address, imageSize, rva, (int)length);
                string key = Encoding.Unicode.GetString(version, 6, 32);
                int fixedOffset = 40;
                if (key != "VS_VERSION_INFO\0" || BitConverter.ToUInt16(version, 2) < 52 ||
                    BitConverter.ToUInt32(version, fixedOffset) != 0xfeef04bd)
                    throw new InvalidDataException("Missing fixed file version in mapped resource.");
                uint ms = BitConverter.ToUInt32(version, fixedOffset + 8);
                uint ls = BitConverter.ToUInt32(version, fixedOffset + 12);
                return new Version((int)(ms >> 16), (int)(ms & 65535), (int)(ls >> 16), (int)(ls & 65535)).ToString();
            } finally { CloseHandle(process); }
        }
    }
}
'@
    }
    [TSxNemesIIS.MappedVersionReader]::ReadVersion($ProcessId, $BaseAddress, $Size)
}

function Get-TSxLoadedSystemWeb {
    param([int]$Build)

    $files = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $workers = @()
    $status = 'Checked'
    try { $workers = @(Get-Process -ErrorAction Stop | Where-Object ProcessName -eq 'w3wp') }
    catch { $status = 'Unknown'; $issues.Add("Cannot enumerate IIS workers: $($_.Exception.Message)") }
    foreach ($worker in $workers) {
        try {
            $modules = @($worker.Modules)
            if ($modules.Count -eq 0 -or $null -eq $modules[0]) { throw 'No readable modules returned (access denied, exited worker or cross-bitness restriction).' }
            $webModules = @($modules | Where-Object ModuleName -match '^System\.Web(?:\.ni)?\.dll$')
            if ($webModules.Count -eq 0) {
                $issues.Add("Worker $($worker.Id): no System.Web module visible; CLR assemblies may not be exposed by module enumeration.")
            }
            foreach ($module in $webModules) {
                try {
                    $version = [version](Get-TSxMappedModuleVersion -ProcessId $worker.Id -BaseAddress $module.BaseAddress -Size $module.ModuleMemorySize)
                    $fixed = Get-TSxFixedSystemWebVersion -Build $Build -Version $version
                    $state = if (-not $fixed) { 'Unknown' } elseif ($version -lt [version]$fixed) { 'OlderModuleReported' } else { 'UpdatedModuleReported' }
                    if (-not $fixed) { $issues.Add("Worker $($worker.Id): no known fixed-version threshold for mapped version $version on build $Build.") }
                    $files.Add([pscustomobject]@{ ProcessId = $worker.Id; Path = $module.FileName; Version = "$version"; FixedVersion = $fixed; Status = $state })
                } catch {
                    $issues.Add("Cannot read mapped System.Web version for worker $($worker.Id), $($module.FileName): $($_.Exception.Message)")
                    $files.Add([pscustomobject]@{ ProcessId = $worker.Id; Path = $module.FileName; Version = ''; FixedVersion = ''; Status = 'Unknown' })
                }
            }
        } catch { $issues.Add("Cannot inspect IIS worker $($worker.Id) modules (including possible cross-bitness restrictions): $($_.Exception.Message)") }
        finally { $worker.Dispose() }
    }
    if ($workers.Count -eq 0 -and $status -eq 'Checked') { $status = 'NoRunningWorkers' }
    [pscustomobject]@{ Status = $status; WorkersExamined = $workers.Count; Files = @($files.ToArray()); Issues = @($issues.ToArray()) }
}

function Get-TSxHttpErrEvidence {
    param([datetime]$StartTime)

    $issues = [System.Collections.Generic.List[string]]::new()
    $findings = [System.Collections.Generic.List[object]]::new()
    $directory = Join-Path $env:windir 'System32\LogFiles\HTTPERR'
    try {
        $settings = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\HTTP\Parameters' -ErrorAction Stop
        $property = $settings.PSObject.Properties['ErrorLoggingDir']
        if ($property -and $property.Value) { $directory = Join-Path ([Environment]::ExpandEnvironmentVariables([string]$property.Value)) 'HTTPERR' }
        $enabled = $settings.PSObject.Properties['EnableErrorLogging']
        if ($enabled -and $enabled.Value -eq 0) { $issues.Add('HTTP error logging is disabled.') }
    } catch { $issues.Add("Cannot read HTTP error log settings; checking the default directory: $($_.Exception.Message)") }
    $scanned = 0
    $oldest = $null
    $newest = $null
    $rows = 0
    $status = 'Checked'
    try {
        $files = @(Get-ChildItem -LiteralPath $directory -Filter '*.log' -File -ErrorAction Stop)
        if ($files.Count -eq 0) { $status = 'NoFiles' }
        foreach ($file in $files) {
            $reader = $null
            $fields = @()
            $number = 0
            try {
                $reader = Open-TSxReadOnlyTextFile -Path $file.FullName
                $scanned++
                while ($null -ne ($line = $reader.ReadLine())) {
                    $number++
                    if ($line -match '^#Fields:\s*(.+)$') { $fields = @($Matches[1] -split '\s+'); continue }
                    if (-not $line -or $line.StartsWith('#')) { continue }
                    if ($fields -notcontains 'cs-uri') { throw "Missing HTTPERR cs-uri field at line $number." }
                    $values = @($line -split ' ')
                    if ($values.Count -ne $fields.Count) { $issues.Add("Malformed HTTPERR row $($file.FullName):$number."); continue }
                    $row = @{}
                    for ($i = 0; $i -lt $fields.Count; $i++) { $row[$fields[$i]] = $values[$i] }
                    $time = [datetime]::MinValue
                    $valid = [datetime]::TryParseExact("$($row['date']) $($row['time'])", 'yyyy-MM-dd HH:mm:ss',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$time)
                    $rows++
                    if ($valid) {
                        if (-not $oldest -or $time -lt $oldest) { $oldest = $time }
                        if (-not $newest -or $time -gt $newest) { $newest = $time }
                    } else { $issues.Add("Unknown timestamp at $($file.FullName):$number.") }
                    if ($valid -and $time -lt $StartTime.ToUniversalTime()) { continue }
                    $indicators = @(
                        if (Test-TSxShellRequest $row['cs-uri']) { 'Command or process reference' }
                        if (Test-TSxNemesIISRequest $row['cs-uri']) { 'CVE-2026-142748 exploit pattern' }
                    )
                    if ($indicators.Count -eq 0) { continue }
                    $findings.Add([pscustomobject]@{
                        Path = $file.FullName; LineNumber = $number; TimeUtc = if ($valid) { $time } else { $null }
                        ClientIP = $row['c-ip']; HttpStatus = $row['sc-status']; Reason = $row['s-reason']
                        Indicators = $indicators -join '; '; RawLine = $line
                    })
                }
            } catch { $issues.Add("Cannot read HTTPERR log $($file.FullName): $($_.Exception.Message)") }
            finally { if ($reader) { $reader.Dispose() } }
        }
        if ($status -eq 'Checked' -and $rows -eq 0 -and $issues.Count -eq 0) { $status = 'Empty' }
    } catch {
        if ($_.FullyQualifiedErrorId -match '^PathNotFound,' -and $_.Exception -is [System.Management.Automation.ItemNotFoundException]) {
            $status = 'NoFiles'
        }
        else {
            $status = 'Unknown'
            $issues.Add("Cannot enumerate HTTPERR logs in ${directory}: $($_.Exception.Message)")
        }
    }
    [pscustomobject]@{ Status = $status; Directories = @($directory); FilesScanned = $scanned; RowsExamined = $rows; OldestEntryUtc = $oldest; NewestEntryUtc = $newest; Findings = @($findings.ToArray()); Issues = @($issues.ToArray()) }
}

function Get-TSxPersistenceEvidence {
    param([Parameter(Mandatory)][datetime]$StartTime)

    $findings = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    foreach ($eventSpec in @(@{ Log = 'Security'; Id = 4697 }, @{ Log = 'System'; Id = 7045 })) {
        $logName = $eventSpec.Log
        $eventId = $eventSpec.Id
        try {
            $log = Get-WinEvent -ListLog $logName -ErrorAction Stop
            if (-not $log.IsEnabled) { $issues.Add("${logName} log is disabled; service installation history may be missing.") }
            if ($log.RecordCount -gt 0) {
                $oldest = Get-WinEvent -LogName $logName -Oldest -MaxEvents 1 -ErrorAction Stop
                if ($null -eq $oldest -or $null -eq $oldest.TimeCreated) { $issues.Add("Cannot determine the oldest retained event in ${logName}.") }
                elseif ($oldest.TimeCreated -gt $StartTime) { $issues.Add("${logName} oldest retained event is $($oldest.TimeCreated); earlier history may be missing.") }
            } else { $issues.Add("${logName} has no retained events; service installation history is unavailable.") }
        } catch { $issues.Add("Cannot inspect ${logName} log retention: $($_.Exception.Message)") }
        try {
            Get-WinEvent -FilterHashtable @{ LogName = $logName; Id = $eventId; StartTime = $StartTime } -ErrorAction Stop | ForEach-Object {
                $event = $_
                try {
                    $xml = [xml]$event.ToXml()
                    $data = @{}
                    foreach ($node in $xml.SelectNodes("/*[local-name()='Event']/*[local-name()='EventData']/*[local-name()='Data']")) {
                        $name = $node.GetAttribute('Name')
                        if ($name) { $data[$name] = $node.InnerText }
                    }
                    $serviceName = $data['ServiceName']
                    if ([string]::IsNullOrWhiteSpace($serviceName) -or $null -eq $event.TimeCreated) { throw 'Service name or event timestamp is missing.' }
                    $details = @()
                    foreach ($name in @('ServiceFileName', 'ImagePath', 'ServiceType', 'ServiceStartType', 'StartType', 'ServiceAccount', 'AccountName', 'SubjectDomainName', 'SubjectUserName')) {
                        if ($data.ContainsKey($name) -and $data[$name]) { $details += "${name}: $($data[$name])" }
                    }
                    $findings.Add([pscustomobject]@{
                        TimeCreated = $event.TimeCreated; Item = $serviceName
                        Source = "${logName} event ${eventId}, record $($event.RecordId)"
                        Details = $details -join '; '; Kind = 'ServiceInstalled'
                    })
                } catch { $issues.Add("Cannot parse ${logName} event ${eventId}: $($_.Exception.Message)") }
            }
        } catch {
            if ($_.FullyQualifiedErrorId -notmatch '^NoMatchingEventsFound') { $issues.Add("Cannot read ${logName} event ${eventId}: $($_.Exception.Message)") }
        }
    }

    if ([string]::IsNullOrWhiteSpace($env:windir)) {
        $issues.Add('Cannot locate applicationHost.config: windir is not set.')
        return [pscustomobject]@{ Findings = @($findings.ToArray()); Issues = @($issues.ToArray()) }
    }
    $configPath = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
    $roots = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $modulePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $seenFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $seenDirectories = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $extensions = @('.config', '.asp', '.aspx', '.ascx', '.ashx', '.asmx', '.asax', '.cshtml', '.vbhtml', '.php', '.jsp', '.jspx', '.js', '.dll', '.exe', '.ps1', '.vbs', '.bat', '.cmd')
    try {
        $configFile = Get-Item -LiteralPath $configPath -Force -ErrorAction Stop
        if ($configFile.LastWriteTime -ge $StartTime) {
            $findings.Add([pscustomobject]@{
                TimeCreated = $configFile.LastWriteTime; Item = $configFile.FullName
                Source = 'IIS configuration file timestamp'; Details = 'Configuration file modified; the specific changes and their cause are unknown.'; Kind = 'IISConfigModified'
            })
        }
    } catch { $issues.Add("Cannot inspect IIS configuration file ${configPath}: $($_.Exception.Message)") }
    $stream = $null
    $reader = $null
    try {
        $stream = [IO.File]::Open($configPath, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $settings = [Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $reader = [Xml.XmlReader]::Create($stream, $settings)
        $config = [Xml.XmlDocument]::new()
        $config.XmlResolver = $null
        $config.Load($reader)
        foreach ($vdir in $config.SelectNodes('/configuration/system.applicationHost/sites/site/application/virtualDirectory')) {
            $path = $vdir.GetAttribute('physicalPath')
            if (-not $path) {
                $defaults = @(
                    $vdir.ParentNode.SelectSingleNode('virtualDirectoryDefaults'),
                    $vdir.ParentNode.ParentNode.SelectSingleNode('applicationDefaults/virtualDirectoryDefaults'),
                    $vdir.ParentNode.ParentNode.SelectSingleNode('virtualDirectoryDefaults'),
                    $vdir.ParentNode.ParentNode.ParentNode.SelectSingleNode('siteDefaults/applicationDefaults/virtualDirectoryDefaults'),
                    $vdir.ParentNode.ParentNode.ParentNode.SelectSingleNode('siteDefaults/virtualDirectoryDefaults')
                )
                foreach ($default in $defaults) {
                    if ($null -ne $default -and $default.GetAttribute('physicalPath')) { $path = $default.GetAttribute('physicalPath'); break }
                }
            }
            if (-not $path) { $issues.Add("IIS virtual directory '$($vdir.GetAttribute('path'))' has no discoverable physical path."); continue }
            $path = [Environment]::ExpandEnvironmentVariables($path)
            if ($path -match '%[^%]+%' -or -not [IO.Path]::IsPathRooted($path)) { $issues.Add("Cannot resolve IIS virtual directory physical path: $path"); continue }
            [void]$roots.Add($path)
        }
        foreach ($module in $config.SelectNodes('/configuration/system.webServer/globalModules/add[@image] | /configuration/system.webServer/modules/add[@image] | /configuration/location/system.webServer/globalModules/add[@image] | /configuration/location/system.webServer/modules/add[@image]')) {
            $path = [Environment]::ExpandEnvironmentVariables($module.GetAttribute('image'))
            if (-not $path -or $path -match '%[^%]+%' -or -not [IO.Path]::IsPathRooted($path)) { $issues.Add("Cannot resolve IIS module image for '$($module.GetAttribute('name'))': $path"); continue }
            [void]$modulePaths.Add($path)
        }
        if ($roots.Count -eq 0) { $issues.Add('No IIS site or application physical roots could be discovered in applicationHost.config.') }
    } catch { $issues.Add("Cannot read or parse IIS configuration ${configPath}: $($_.Exception.Message)") }
    finally {
        if ($reader) { $reader.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
    foreach ($path in $modulePaths) {
        try {
            $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if ($file.PSIsContainer) { throw 'Module image is a directory.' }
            if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $issues.Add("IIS module image is a reparse point and was not inspected: $path"); continue }
            if ($file.LastWriteTime -ge $StartTime) {
                $findings.Add([pscustomobject]@{
                    TimeCreated = $file.LastWriteTime; Item = $file.FullName; Source = 'IIS configured module image timestamp'
                    Details = 'Module image modified; this does not establish when the module was configured or whether the change is malicious.'; Kind = 'IISModuleModified'
                })
            }
        } catch { $issues.Add("Cannot inspect IIS module image ${path}: $($_.Exception.Message)") }
    }
    foreach ($root in $roots) {
        try {
            $directory = Get-Item -LiteralPath $root -Force -ErrorAction Stop
            if (-not $directory.PSIsContainer) { throw 'Physical root is not a directory.' }
            if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $issues.Add("IIS physical root is a reparse point and was not traversed: $root"); continue }
        } catch { $issues.Add("Cannot inspect IIS physical root ${root}: $($_.Exception.Message)"); continue }
        $pending = [System.Collections.Generic.Stack[string]]::new()
        $pending.Push($directory.FullName)
        while ($pending.Count -gt 0) {
            $dir = $pending.Pop()
            if (-not $seenDirectories.Add($dir)) { continue }
            Write-TSxProgress -Id 1 -Activity 'Reviewing IIS persistence indicators' -Status $dir
            try {
                foreach ($entry in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)) {
                    if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $issues.Add("Reparse point was not inspected in IIS physical root: $($entry.FullName)"); continue }
                    if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
                    elseif ($extensions -contains $entry.Extension -and $entry.LastWriteTime -ge $StartTime -and $seenFiles.Add($entry.FullName)) {
                        $findings.Add([pscustomobject]@{
                            TimeCreated = $entry.LastWriteTime; Item = $entry.FullName; Source = 'IIS physical root file timestamp'
                            Details = 'Recent web code or configuration file modification; review in context, as changes may be legitimate.'; Kind = 'WebRootModified'
                        })
                    }
                }
            } catch { $issues.Add("Cannot enumerate IIS physical directory ${dir}: $($_.Exception.Message)") }
        }
    }
    Write-TSxProgress -Id 1 -Activity 'Reviewing IIS persistence indicators' -Completed
    [pscustomobject]@{ Findings = @($findings.ToArray()); Issues = @($issues.ToArray()) }
}

function Get-TSxCoverage {
    param($Report)

    $gaps = [System.Collections.Generic.List[string]]::new()
    foreach ($log in @($Report.EventLogs) + @($Report.FollowUp.EventLogs)) {
        foreach ($issue in $log.Issues) { $gaps.Add("$($log.Log): $issue") }
    }
    foreach ($source in @('IisLogs', 'HttpErr', 'LoadedSystemWeb', 'Persistence')) {
        foreach ($issue in $Report.$source.Issues) { $gaps.Add("${source}: $issue") }
    }
    foreach ($source in @('IisLogs', 'HttpErr')) {
        $data = $Report.$source
        if ($source -eq 'HttpErr' -and $data.PSObject.Properties['Status'] -and $data.Status -in @('NoFiles', 'Empty')) { continue }
        if (-not $data.PSObject.Properties['OldestEntryUtc'] -or -not $data.OldestEntryUtc) {
            $gaps.Add("${source}: no readable timestamp range is available.")
        } elseif ($data.OldestEntryUtc -gt $Report.SearchStart.ToUniversalTime()) {
            $gaps.Add("${source}: oldest retained row is newer than the requested start time.")
        }
    }
    foreach ($issue in $Report.PlatformIssues) { $gaps.Add($issue) }
    if ($Report.LiveProcessIssue) { $gaps.Add($Report.LiveProcessIssue) }
    [pscustomobject]@{
        Status = if ($gaps.Count -gt 0) { 'Limited' } else { 'Observed data only' }
        Gaps = @($gaps.ToArray())
        Meaning = 'No clean bill of health: missing/deleted events, unlogged activity, and pre-window ancestry cannot be excluded.'
        Limitations = @(
            'Historical auditing, HTTPERR retention and continuous request logging cannot be verified from retained records alone.'
            'Process ancestry outside the search window or absent from retained events is unknown; Security PID links are best-effort.'
            'Only visible mapped System.Web modules are checked; hidden mappings, modified code and unobservable CLR assemblies cannot be excluded.'
            'When performed, service review depends on auditing and retention. File timestamps are not change history; deleted, replaced or timestamp-altered files and earlier changes may be missed.'
            'When performed, IIS persistence discovery is limited to applicationHost.config and referenced native module images; delegated configuration, managed modules and removed registrations may be missed.'
        )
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
        }
        catch { $issues.Add("Cannot check $($check.Path): $($_.Exception.Message)") }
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
    }
    catch { $issues.Add("Cannot check ${path}: $($_.Exception.Message)") }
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
    }
    catch { $issues.Add("Cannot read IIS log configuration ${ConfigPath}: $($_.Exception.Message)") }
    finally { if ($reader) { $reader.Dispose() } }
    [pscustomobject]@{ Paths = @($paths | Select-Object -Unique); Issues = @($issues.ToArray()) }
}

function ConvertFrom-TSxRequestEncoding {
    param([string]$Request)

    $decoded = [System.Net.WebUtility]::UrlDecode($Request)
    return [regex]::Replace($decoded, '(?i)%u([0-9a-f]{4})', {
            param($match)
            $code = [convert]::ToInt32($match.Groups[1].Value, 16)
            if ($code -ge 0xd800 -and $code -le 0xdfff) { return $match.Value }
            [string][char]$code
        })
}

function Test-TSxShellRequest {
    param([string]$Request)

    $decoded = $Request
    if ($decoded.Contains('%') -or $decoded.Contains('+')) {
        $decoded = ConvertFrom-TSxRequestEncoding (ConvertFrom-TSxRequestEncoding $decoded)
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

function Test-TSxNemesIISRequest {
    param([string]$Request)

    # Adapted from the Microsoft Front Door WAF rule; match decoded Unicode, not UTF-8 byte sequences.
    $pattern = '[\x22\x93\x94\u201c\u201d]\s*,\s*(?>\d+)(?:u?[sil]|[%&])?\s*\)\s*[\x00\x0a\x0d\x85\u2028\u2029]'
    $decoded = $Request
    $legacyDecoded = $Request
    for ($i = 0; $i -le 2; $i++) {
        if ($decoded.Normalize([System.Text.NormalizationForm]::FormKC) -match $pattern) { return $true }
        if ($legacyDecoded -cne $decoded -and $legacyDecoded.Normalize([System.Text.NormalizationForm]::FormKC) -match $pattern) { return $true }
        if ($i -lt 2) {
            if (-not ($decoded.Contains('%') -or $decoded.Contains('+') -or $legacyDecoded.Contains('%') -or $legacyDecoded.Contains('+'))) { break }
            $decoded = ConvertFrom-TSxRequestEncoding $decoded
            # Keep a separate interpretation for the WAF's legacy single-byte characters.
            $legacyDecoded = [regex]::Replace($legacyDecoded, '(?i)%9[34]|%85', {
                    param($match)
                    [string][char][convert]::ToInt32($match.Value.Substring(1), 16)
                })
            $legacyDecoded = ConvertFrom-TSxRequestEncoding $legacyDecoded
        }
    }
    return $false
}

function Get-TSxIisLogEvidence {
    param([string[]]$Directories, [datetime]$StartTime)

    $findings = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[string]]::new()
    $seenFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $files = [System.Collections.Generic.List[object]]::new()
    $filesScanned = 0
    $oldest = $null
    $newest = $null
    $rows = 0
    $cutoff = $StartTime.ToUniversalTime()
    foreach ($directory in $Directories) {
        Write-TSxProgress -Id 1 -Activity 'Scanning IIS logs' -Status "Enumerating $directory"
        try {
            $directoryFiles = @(Get-ChildItem -LiteralPath $directory -Filter '*.log' -File -Recurse -ErrorAction Stop)
            if ($directoryFiles.Count -eq 0) { $issues.Add("No IIS log files found in ${directory}.") }
            foreach ($file in $directoryFiles) {
                if ($seenFiles.Add($file.FullName)) { $files.Add($file) }
            }
        }
        catch {
            $issues.Add("Cannot enumerate IIS logs in ${directory}: $($_.Exception.Message)")
            continue
        }
    }
    if ($files.Count -gt 0) {
        $fileIndex = 0
        foreach ($file in $files) {
            $fileIndex++
            $percent = [int][Math]::Floor(100 * ($fileIndex - 1) / $files.Count)
            Write-TSxProgress -Id 1 -Activity 'Scanning IIS logs' -Status "File $fileIndex of $($files.Count): $($file.FullName)" -PercentComplete $percent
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
                    if ($lineNumber % 10000 -eq 0) {
                        Write-TSxProgress -Id 1 -Activity 'Scanning IIS logs' -Status "File $fileIndex of $($files.Count): $($file.FullName) - $lineNumber lines" -PercentComplete $percent
                    }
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
                    $timestamp = [datetime]::MinValue
                    $validTime = [datetime]::TryParseExact(
                        "$($row['date']) $($row['time'])", 'yyyy-MM-dd HH:mm:ss',
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal,
                        [ref]$timestamp)
                    $rows++
                    if ($validTime) {
                        if (-not $oldest -or $timestamp -lt $oldest) { $oldest = $timestamp }
                        if (-not $newest -or $timestamp -gt $newest) { $newest = $timestamp }
                    } elseif (-not $invalidRowReported) {
                        $issues.Add("Unknown timestamps in $($file.FullName); the requested time range could not be applied to every row.")
                        $invalidRowReported = $true
                    }
                    if ($validTime -and $timestamp -lt $cutoff) { continue }
                    $request = "$($row['cs-uri-stem']) $($row['cs-uri-query'])"
                    $shellMatch = Test-TSxShellRequest -Request $request
                    $nemesMatch = Test-TSxNemesIISRequest -Request "$($row['cs-uri-stem'])?$($row['cs-uri-query'])"
                    if (-not $shellMatch -and -not $nemesMatch) { continue }
                    if (-not $validTime) { $issues.Add("Cannot determine the UTC timestamp of suspicious entry $($file.FullName):$lineNumber.") }
                    $indicators = @(
                        if ($shellMatch) { 'Command or process reference' }
                        if ($nemesMatch) { 'CVE-2026-142748 exploit pattern' }
                    )
                    $findings.Add([pscustomobject]@{
                            Path = $file.FullName; LineNumber = $lineNumber
                            TimeUtc = if ($validTime) { $timestamp } else { $null }
                            ClientIP = $row['c-ip']; Method = $row['cs-method']
                            UriStem = $row['cs-uri-stem']; UriQuery = $row['cs-uri-query']
                            HttpStatus = $row['sc-status']; Indicators = $indicators -join '; '; RawLine = $line
                        })
                }
            }
            catch { $issues.Add("Cannot read IIS log $($file.FullName): $($_.Exception.Message)") }
            finally { if ($reader) { $reader.Dispose() } }
            $percent = [int][Math]::Floor(100 * $fileIndex / $files.Count)
            Write-TSxProgress -Id 1 -Activity 'Scanning IIS logs' -Status "Processed $fileIndex of $($files.Count) files" -PercentComplete $percent
        }
    }
    Write-TSxProgress -Id 1 -Activity 'Scanning IIS logs' -Completed
    [pscustomobject]@{
        Directories = @($Directories); FilesScanned = $filesScanned
        RowsExamined = $rows; OldestEntryUtc = $oldest; NewestEntryUtc = $newest
        Issues = @($issues.ToArray()); Findings = @($findings.ToArray())
    }
}

function Format-TSxDateTime {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string] -and [string]::IsNullOrEmpty($Value)) { return '' }
    if ($Value -isnot [datetime]) { throw 'Timestamp must be a DateTime value.' }
    return $Value.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

function Write-TSxNemesIISSummary {
    param([Parameter(Mandatory)]$Report)

    $shellFound = $Report.ShellStatus -eq 'SuspiciousDirectChildFound'
    $requestFound = $Report.IisLogs.Findings.Count -gt 0
    $additionalFinding = $Report.HttpErr.Findings.Count -gt 0 -or @($Report.LoadedSystemWeb.Files | Where-Object Status -eq 'OlderModuleReported').Count -gt 0
    $updated = $Report.ExposureStatus -eq 'UpdatedOnDiskVerifyRestart'
    $color = if ($shellFound -or $requestFound -or $additionalFinding -or $Report.ExposureStatus -eq 'PotentiallyVulnerable' -or $Report.IisPlatform.Legacy -eq $true) { 'Red' }
    elseif (-not $updated -or $Report.ShellStatus -ne 'NoDirectChildFoundNotProofOfSafety' -or $Report.Coverage.Status -eq 'Limited' -or $Report.Persistence.Findings.Count -gt 0) { 'Yellow' }
    else { 'Cyan' }

    Write-Host ''
    Write-Host '============================================================' -ForegroundColor $color
    Write-Host " NEMESIIS - RESULTS FOR $($Report.ComputerName)" -ForegroundColor $color
    Write-Host '============================================================' -ForegroundColor $color

    Write-Host "IIS: Version $(if ($Report.IisPlatform.Version) { $Report.IisPlatform.Version } else { $Report.IisPlatform.VersionStatus }); W3SVC service: $($Report.IisPlatform.ServiceStatus)."
    Write-Host "ASP.NET FRAMEWORK IIS FEATURES: $($Report.AspNetFeatures.Status)."
    foreach ($feature in $Report.AspNetFeatures.Features) { Write-Host "  $($feature.Name): $($feature.State)" }
    if ($Report.IisPlatform.Legacy -eq $true) {
        Write-Host 'WARNING: IIS 8.5 or older is a legacy platform. Upgrade Windows Server and IIS; this tool has no fixed-version assessment for this platform.' -ForegroundColor Red
        Write-Host 'Verify available security updates and support against the Microsoft advisory.'
    }
    Write-Host ''
    switch ($Report.ExposureStatus) {
        'UpdatedOnDiskVerifyRestart' {
            Write-Host 'UPDATE: The checked files on disk contain the security update.' -ForegroundColor $color
            Write-Host 'Important: Make sure the server was restarted after the update.'
            Write-Host 'Read the loaded-module results below. Unreadable modules remain unknown.'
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
            Write-Host 'RESTART: A restart is pending. Restart the server as soon as possible.' -ForegroundColor Yellow
            Write-Host 'A pending restart is not proof of an attack.'
            foreach ($reason in $Report.PendingReboot.Reasons) { Write-Host "  $reason" }
        }
        'No' { Write-Host 'RESTART: No pending restart was detected in the checked Windows settings.' }
        default { Write-Host 'RESTART: The pending restart status could not be determined.' -ForegroundColor Yellow }
    }
    foreach ($issue in $Report.PendingReboot.Issues) { Write-Host "  Restart check warning: $issue" }

    Write-Host ''
    if ($shellFound) {
        Write-Host 'PROCESS: An executable in an IIS process chain was found.' -ForegroundColor $color
        Write-Host 'This may be normal activity or a security incident. Contact your security team immediately.'
        Write-Host 'Installing an update does not remove an existing compromise.'
        foreach ($log in $Report.EventLogs) {
            foreach ($finding in $log.Findings) {
                Write-Host "  Log: $($finding.Source), record ID: $($finding.RecordId), time: $(Format-TSxDateTime $finding.TimeCreated)"
                Write-Host "  Process: $($finding.Image)"
                if ($finding.PSObject.Properties['ProcessChain']) { Write-Host "  Chain: $($finding.ProcessChain)" }
                if ($finding.CommandLine) { Write-Host "  Command: $($finding.CommandLine)" }
            }
        }
        foreach ($finding in $Report.LiveShells) {
            Write-Host "  Running now: $($finding.Image), process ID: $($finding.ProcessId), started: $(Format-TSxDateTime $finding.TimeCreated)"
            if ($finding.CommandLine) { Write-Host "  Command: $($finding.CommandLine)" }
            if ($finding.PSObject.Properties['ProcessChain']) { Write-Host "  Chain: $($finding.ProcessChain)" }
        }

    }
    elseif ($Report.ShellStatus -eq 'NoDirectChildFoundNotProofOfSafety') {
        Write-Host 'PROCESS: No executable in an observed IIS process chain was found.' -ForegroundColor $color
        Write-Host "The search began at $(Format-TSxDateTime $Report.SearchStart). No findings do not prove the server is clean."
        Write-Host 'Missing ancestors or process events can hide indirect execution.'
    }
    else {
        Write-Host 'SHELL: The check could not be completed. Shell activity is unknown.' -ForegroundColor $color
    }

    if ($requestFound) {
        Write-Host ''
        Write-Host 'IIS LOG: A suspicious request or possible CVE-2026-142748 exploitation attempt was found.' -ForegroundColor Red
        Write-Host 'This is a possible attack. The request and HTTP status alone do not prove that the command ran.'
        Write-Host 'Contact your security team immediately and investigate the server and related logs.'
        foreach ($finding in $Report.IisLogs.Findings) {
            Write-Host "  UTC: $(Format-TSxDateTime $finding.TimeUtc), client: $($finding.ClientIP), HTTP status: $($finding.HttpStatus)"
            Write-Host "  Indicators: $($finding.Indicators)"
            Write-Host "  Log: $($finding.Path), line: $($finding.LineNumber)"
            if ($finding.HttpStatus -eq '200') {
                Write-Host '  HTTP 200 means the server returned success; it does not confirm the command executed.'
            }
        }
    }
    Write-Host ''
    Write-Host "COVERAGE: $($Report.Coverage.Status). $($Report.Coverage.Meaning)"
    if ($Report.Coverage.Status -eq 'Limited') { Write-Host 'Incomplete evidence is not an attack finding. Review the gaps separately.' }
    foreach ($gap in @($Report.Coverage.Gaps | Select-Object -First 5)) { Write-Host "  Gap: $gap" }
    if ($Report.Coverage.Gaps.Count -gt 5) { Write-Host "  $($Report.Coverage.Gaps.Count - 5) more gaps. See the log or CSV for complete details." }
    foreach ($log in $Report.EventLogs) {
        if ($log.PSObject.Properties['Availability'] -and $log.Availability -eq 'NotPresent') {
            Write-Host 'INFO: Sysmon is not present; its process history is unavailable.'
        }
    }
    if ($Report.HttpErr.PSObject.Properties['Status'] -and $Report.HttpErr.Status -in @('NoFiles', 'Empty')) {
        Write-Host 'INFO: No HTTPERR entries were available; this does not prove that no errors occurred.'
    }
    Write-Host "LOADED ASP.NET: $($Report.LoadedSystemWeb.WorkersExamined) IIS workers examined."
    if ($Report.LoadedSystemWeb.PSObject.Properties['Status'] -and $Report.LoadedSystemWeb.Status -eq 'NoRunningWorkers') {
        Write-Host '  No IIS workers are running now; loaded ASP.NET versions could not be checked.'
    }
    foreach ($file in $Report.LoadedSystemWeb.Files) {
        Write-Host "  Worker $($file.ProcessId): $($file.Version), minimum $($file.FixedVersion), $($file.Status) - $($file.Path)"
        if ($file.Status -eq 'OlderModuleReported') { Write-Host '  An older module was reported. Restart the affected server after patching and verify again.' -ForegroundColor Red }
    }
    foreach ($finding in $Report.HttpErr.Findings) {
        Write-Host "HTTPERR: UTC $(Format-TSxDateTime $finding.TimeUtc), client $($finding.ClientIP), HTTP $($finding.HttpStatus), reason $($finding.Reason)" -ForegroundColor Red
        Write-Host "  $($finding.Path):$($finding.LineNumber) - $($finding.Indicators)"
        Write-Host '  This request was rejected by HTTP.sys; it does not prove execution.'
    }
    foreach ($finding in $Report.Persistence.Findings) {
        $label = switch ($finding.Kind) {
            'ServiceInstalled' { 'New service' }
            'IISConfigModified' { 'IIS configuration changed' }
            'IISModuleModified' { 'IIS module file changed' }
            'WebRootModified' { 'Web code or configuration changed' }
            default { $finding.Kind }
        }
        Write-Host "PERSISTENCE REVIEW: $label - $($finding.Item)" -ForegroundColor Yellow
        Write-Host "  $(Format-TSxDateTime $finding.TimeCreated) - $($finding.Source)"
        Write-Host "  $($finding.Details)"
        Write-Host '  A change is not proof of malicious persistence; verify with the system owner.'
    }
    if ($Report.FollowUp.Status -eq 'Checked') {
        Write-Host ''
        Write-Host "ACCOUNTS AND SCHEDULED TASKS: Local logs from $(Format-TSxDateTime $Report.FollowUp.SearchStart) until now."
        foreach ($kind in @('Account', 'ScheduledTask')) {
            $label = if ($kind -eq 'Account') { 'Accounts created' } else { 'Scheduled tasks created' }
            $matches = @($Report.FollowUp.EventLogs | Where-Object Kind -eq $kind | ForEach-Object { $_.Findings })
            Write-Host "  ${label}: $($matches.Count) log events."
            foreach ($finding in $matches) {
                $nameField = if ($kind -eq 'Account') { 'TargetUserName' } else { 'TaskName' }
                $property = $finding.EventData.PSObject.Properties[$nameField]
                $name = if ($property -and $property.Value) { $property.Value } else { '(name missing from event)' }
                Write-Host "    $name - time: $(Format-TSxDateTime $finding.TimeCreated), log: $($finding.Source), record ID: $($finding.RecordId)"
            }
        }
        Write-Host 'The same task may appear in multiple logs. These events do not prove who created it.'
        Write-Host 'Check domain controller logs separately for domain accounts.'
    }
    elseif ($Report.FollowUp.Status -eq 'NotRunNoInitialFinding') {
        Write-Host 'FOLLOW-UP: Services, persistence, accounts and scheduled tasks were not checked because no initial indicator was found.'
        Write-Host 'Missing or incomplete evidence can hide indicators; this is not proof of safety.'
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
            }
            catch { $issues.Add("Cannot enumerate ${base}: $($_.Exception.Message)") }
        }
    }
    catch { $issues.Add("Platform assessment failed: $($_.Exception.Message)") }

    $status = if ($null -eq $iis -or $build -eq 0) { 'Unknown' }
    elseif (-not $iis) { 'IISNotDetected' }
    elseif (@($files | Where-Object Status -eq 'BelowFixedVersion').Count -gt 0) { 'PotentiallyVulnerable' }
    elseif ($files.Count -eq 0 -or $issues.Count -gt 0 -or @($files | Where-Object Status -eq 'Unknown').Count -gt 0) { 'Unknown' }
    else { 'UpdatedOnDiskVerifyRestart' }

    $iisPlatform = Get-TSxIisPlatform -ServiceInstalled $iis
    $aspNetFeatures = Get-TSxAspNetFeatures
    foreach ($issue in @($iisPlatform.Issues) + @($aspNetFeatures.Issues)) { $issues.Add($issue) }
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
    $httpErr = Get-TSxHttpErrEvidence -StartTime $Since
    $loadedSystemWeb = Get-TSxLoadedSystemWeb -Build $build
    $pendingReboot = Get-TSxPendingReboot
    $findingCount = @($eventLogs | ForEach-Object { $_.Findings }).Count + $live.Count
    $followUpStart = $Since
    $followUpLogs = @()
    $persistence = [pscustomobject]@{ Findings = @(); Issues = @() }
    $needsFollowUp = $findingCount -gt 0 -or $iisLogs.Findings.Count -gt 0 -or $httpErr.Findings.Count -gt 0
    if ($needsFollowUp) {
        $persistence = Get-TSxPersistenceEvidence -StartTime $Since
        $followUpLogs = @(
            Get-TSxAuditEvents -LogName 'Security' -EventId 4720 -StartTime $followUpStart -Kind Account
            Get-TSxAuditEvents -LogName 'Security' -EventId 4698 -StartTime $followUpStart -Kind ScheduledTask
            Get-TSxAuditEvents -LogName 'Microsoft-Windows-TaskScheduler/Operational' -EventId 106 -StartTime $followUpStart -Kind ScheduledTask
        )
    }

    $report = [pscustomobject]@{
        ComputerName        = $env:COMPUTERNAME
        CheckedAt           = Get-Date
        CVE                 = 'CVE-2026-142748'
        OSBuild             = $build
        IISServiceInstalled = $iis
        IisPlatform         = $iisPlatform
        AspNetFeatures      = $aspNetFeatures
        ExposureStatus      = $status
        SystemWebFiles      = @($files.ToArray())
        PlatformIssues      = @($issues.ToArray())
        SearchStart         = $Since
        ShellStatus         = if ($findingCount -gt 0) { 'SuspiciousDirectChildFound' } else { 'NoDirectChildFoundNotProofOfSafety' }
        EventLogs           = $eventLogs
        LiveShells          = $live
        LiveProcessIssue    = $liveIssue
        IisLogs             = $iisLogs
        PendingReboot       = $pendingReboot
        HttpErr             = $httpErr
        LoadedSystemWeb     = $loadedSystemWeb
        Persistence         = $persistence
        FollowUp            = [pscustomobject]@{
            Status      = if ($needsFollowUp) { 'Checked' } else { 'NotRunNoInitialFinding' }
            SearchStart = if ($needsFollowUp) { $followUpStart } else { $null }
            EventLogs   = $followUpLogs
        }
    }
    $report | Add-Member -NotePropertyName Coverage -NotePropertyValue (Get-TSxCoverage -Report $report)
    $report
}

function New-TSxFailureReport {
    param([string]$Server, [datetime]$StartTime, [string]$Message, [ValidateSet('Local', 'Remote')][string]$Scope)

    [pscustomobject]@{
        ComputerName = $Server; CheckedAt = Get-Date; CVE = 'CVE-2026-142748'
        OSBuild = $null; IISServiceInstalled = $null; ExposureStatus = 'Unknown'
        IisPlatform = [pscustomobject]@{ Version = $null; VersionStatus = 'Unknown'; ServiceStatus = 'Unknown'; Legacy = $null; Issues = @() }
        AspNetFeatures = [pscustomobject]@{ Status = 'Unknown'; Features = @(); Issues = @() }
        SystemWebFiles = @(); PlatformIssues = @("$Scope check failed: $Message")
        SearchStart = $StartTime; ShellStatus = 'Unknown'; EventLogs = @()
        LiveShells = @(); LiveProcessIssue = $null
        PendingReboot = [pscustomobject]@{ Status = 'Unknown'; Reasons = @(); Issues = @("$Scope restart status was not checked.") }
        IisLogs       = [pscustomobject]@{ Directories = @(); FilesScanned = 0; RowsExamined = 0; OldestEntryUtc = $null; NewestEntryUtc = $null; Issues = @("$Scope IIS logs were not checked."); Findings = @() }
        FollowUp      = [pscustomobject]@{ Status = 'NotRun'; SearchStart = $null; EventLogs = @() }
        HttpErr = [pscustomobject]@{ Directories = @(); FilesScanned = 0; RowsExamined = 0; OldestEntryUtc = $null; NewestEntryUtc = $null; Findings = @(); Issues = @("$Scope HTTPERR logs were not checked.") }
        LoadedSystemWeb = [pscustomobject]@{ WorkersExamined = 0; Files = @(); Issues = @("$Scope loaded modules were not checked.") }
        Persistence = [pscustomobject]@{ Findings = @(); Issues = @("$Scope persistence was not checked.") }
        Coverage = [pscustomobject]@{ Status = 'Limited'; Gaps = @($Message); Meaning = "$Scope collection failed; no safety conclusion is possible." }
    }
}

function New-TSxRemoteFailureReport {
    param([string]$Server, [datetime]$StartTime, [string]$Message)

    New-TSxFailureReport -Server $Server -StartTime $StartTime -Message $Message -Scope 'Remote'
}

function Get-TSxReports {
    param([string[]]$ComputerName, [datetime]$Since, [string]$ScriptPath)
    if ($ComputerName) {
        $scriptText = Get-Content -LiteralPath $ScriptPath -Raw -ErrorAction Stop
        foreach ($server in $ComputerName) {
            try {
                $remoteResults = @(Invoke-Command -ComputerName $server -ErrorAction Stop -ScriptBlock {
                        param($Source)
                        & ([scriptblock]::Create($Source)) -InternalRemote
                    } -ArgumentList $scriptText)
                if ($remoteResults.Count -ne 1 -or -not $remoteResults[0].PSObject.Properties['ExposureStatus']) {
                    throw "The remote check returned $($remoteResults.Count) reports instead of one valid report."
                }
                $remoteResults[0]
            }
            catch {
                New-TSxRemoteFailureReport -Server $server -StartTime $Since -Message $_.Exception.Message
            }
        }
    }
    else {
        Invoke-TSxLocalAssessment -Since $Since
    }
}

function ConvertTo-TSxExcelText {
    param([AllowEmptyString()][string]$Text)

    if ($Text -match '^[\s]*[=+\-@]') { return "'$Text" }
    return $Text
}

function ConvertTo-TSxReportRows {
    param([object[]]$Reports)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($report in $Reports) {
        $requestFound = $report.IisLogs.Findings.Count -gt 0 -or $report.HttpErr.Findings.Count -gt 0
        $processFound = $report.ShellStatus -eq 'SuspiciousDirectChildFound'
        $persistenceFound = $report.Persistence.Findings.Count -gt 0
        $olderLoaded = @($report.LoadedSystemWeb.Files | Where-Object Status -eq 'OlderModuleReported').Count -gt 0
        $result = if ($processFound -or $requestFound) { 'INVESTIGATE' }
        elseif ($report.IisPlatform.Legacy -eq $true) { 'UPGRADE REQUIRED' }
        elseif ($report.ExposureStatus -eq 'PotentiallyVulnerable') { 'UPDATE REQUIRED' }
        elseif ($olderLoaded) { 'RESTART AND VERIFY' }
        elseif ($report.ExposureStatus -ne 'UpdatedOnDiskVerifyRestart' -or $report.ShellStatus -eq 'Unknown') { 'UNKNOWN' }
        elseif ($persistenceFound) { 'REVIEW CHANGES' }
        elseif ($report.Coverage.Status -eq 'Limited') { 'INCOMPLETE CHECK' }
        elseif ($report.ExposureStatus -eq 'UpdatedOnDiskVerifyRestart' -and $report.ShellStatus -eq 'NoDirectChildFoundNotProofOfSafety') { 'UPDATED ON DISK' }
        else { 'UNKNOWN' }
        $update = switch ($report.ExposureStatus) {
            'UpdatedOnDiskVerifyRestart' { 'Updated on disk; verify restart' }
            'PotentiallyVulnerable' { 'One or more files are outdated' }
            'IISNotDetected' { 'IIS service not found' }
            default { 'Unknown' }
        }
        $shell = switch ($report.ShellStatus) {
            'SuspiciousDirectChildFound' { 'IIS process chain found' }
            'NoDirectChildFoundNotProofOfSafety' { 'Not found; not proof of safety' }
            default { 'Unknown' }
        }
        $action = if ($processFound -or $requestFound) { 'Contact security team, investigate, and install the update if needed.' }
        elseif ($result -eq 'UPGRADE REQUIRED') { 'Upgrade Windows Server and IIS; verify available updates against the Microsoft advisory.' }
        elseif ($report.ExposureStatus -eq 'PotentiallyVulnerable') { 'Install the security update and restart.' }
        elseif ($olderLoaded) { 'Restart after patching; an older IIS module was reported. Verify again.' }
        elseif ($result -eq 'REVIEW CHANGES') { 'Review the observed changes with the system owner; they may be legitimate.' }
        elseif ($result -eq 'UPDATED ON DISK') { 'Verify restart and review logging gaps.' }
        else { 'Investigate why the check could not determine the status.' }
        if ($persistenceFound -and $result -ne 'REVIEW CHANGES') { $action += ' Review the observed changes with the system owner.' }
        if ($report.Coverage.Status -eq 'Limited' -and $result -ne 'INCOMPLETE CHECK') { $action += ' Review coverage gaps.' }
        if ($report.PendingReboot.Status -eq 'Yes') { $action += ' Arrange the pending server restart.' }
        if ($report.IisPlatform.Legacy -eq $true -and $result -ne 'UPGRADE REQUIRED') { $action += ' Upgrade legacy Windows Server and IIS; verify available updates against the Microsoft advisory.' }

        $evidence = [System.Collections.Generic.List[object]]::new()
        $evidence.Add([pscustomobject]@{
                Type = 'Summary'; Time = $report.CheckedAt; Item = $report.CVE; Source = ''
                Details = "OS build: $($report.OSBuild); IIS service installed: $($report.IISServiceInstalled); search start: $(Format-TSxDateTime $report.SearchStart); follow-up: $($report.FollowUp.Status); follow-up start: $(Format-TSxDateTime $report.FollowUp.SearchStart)"
            })
        if ($report.IisPlatform.Legacy -eq $true) {
            $evidence.Add([pscustomobject]@{ Type = 'Legacy IIS warning'; Time = ''; Item = "IIS $($report.IisPlatform.Version)"; Source = 'Windows registry'; Details = 'Upgrade Windows Server and IIS; no fixed-version assessment is available for this platform. Verify available updates against the Microsoft advisory.' })
        }
        foreach ($feature in $report.AspNetFeatures.Features) {
            $evidence.Add([pscustomobject]@{ Type = 'ASP.NET IIS feature'; Time = ''; Item = $feature.Name; Source = 'Windows optional features'; Details = "State: $($feature.State)" })
        }
        foreach ($reason in $report.PendingReboot.Reasons) {
            $evidence.Add([pscustomobject]@{ Type = 'Pending restart'; Time = ''; Item = ''; Source = 'Windows registry'; Details = $reason })
        }
        foreach ($issue in $report.PendingReboot.Issues) {
            $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = 'Pending restart'; Source = 'Windows registry'; Details = $issue })
        }
        foreach ($file in $report.SystemWebFiles) {
            $evidence.Add([pscustomobject]@{ Type = 'System.Web file'; Time = ''; Item = $file.Path; Source = 'Disk'; Details = "Version: $($file.Version); fixed version: $($file.FixedVersion); status: $($file.Status)" })
        }
        foreach ($file in $report.LoadedSystemWeb.Files) {
            $evidence.Add([pscustomobject]@{ Type = 'Loaded ASP.NET module'; Time = ''; Item = $file.Path; Source = "IIS worker $($file.ProcessId)"; Details = "Mapped PE resource version: $($file.Version); fixed version: $($file.FixedVersion); status: $($file.Status). Version metadata does not establish code integrity." })
        }
        if ($report.LoadedSystemWeb.PSObject.Properties['Status'] -and $report.LoadedSystemWeb.Status -eq 'NoRunningWorkers') {
            $evidence.Add([pscustomobject]@{ Type = 'Loaded ASP.NET coverage'; Time = ''; Item = 'No running IIS workers'; Source = ''; Details = 'Loaded ASP.NET versions could not be checked.' })
        }
        foreach ($gap in $report.Coverage.Gaps) {
            $evidence.Add([pscustomobject]@{ Type = 'Coverage gap'; Time = ''; Item = $report.Coverage.Status; Source = ''; Details = $gap })
        }
        if ($report.Coverage.PSObject.Properties['Limitations']) {
            foreach ($limitation in $report.Coverage.Limitations) {
                $evidence.Add([pscustomobject]@{ Type = 'Coverage limitation'; Time = ''; Item = ''; Source = ''; Details = $limitation })
            }
        }
        foreach ($finding in $report.HttpErr.Findings) {
            $evidence.Add([pscustomobject]@{ Type = 'Suspicious HTTPERR request'; Time = $finding.TimeUtc; Item = "Client: $($finding.ClientIP); HTTP: $($finding.HttpStatus); reason: $($finding.Reason)"; Source = "$($finding.Path), line $($finding.LineNumber)"; Details = "$($finding.Indicators); rejected request, not execution proof. $($finding.RawLine)" })
        }
        $httpRange = "Rows examined: $($report.HttpErr.RowsExamined); oldest UTC: $(Format-TSxDateTime $report.HttpErr.OldestEntryUtc); newest UTC: $(Format-TSxDateTime $report.HttpErr.NewestEntryUtc)."
        $httpStatus = if ($report.HttpErr.PSObject.Properties['Status']) { "Status: $($report.HttpErr.Status). " } else { '' }
        $evidence.Add([pscustomobject]@{ Type = 'HTTPERR coverage'; Time = ''; Item = "$($report.HttpErr.FilesScanned) files scanned"; Source = $report.HttpErr.Directories -join '; '; Details = "$httpStatus$httpRange $($report.HttpErr.Issues -join '; ')" })
        foreach ($finding in $report.Persistence.Findings) {
            $evidence.Add([pscustomobject]@{ Type = $finding.Kind; Time = $finding.TimeCreated; Item = $finding.Item; Source = $finding.Source; Details = $finding.Details })
        }
        foreach ($log in $report.EventLogs + $report.FollowUp.EventLogs) {
            $availability = if ($log.PSObject.Properties['Availability']) { "Availability: $($log.Availability); " } else { '' }
            $evidence.Add([pscustomobject]@{ Type = 'Event log coverage'; Time = $log.OldestRetainedEvent; Item = "Event ID $($log.EventId)"; Source = $log.Log; Details = "${availability}Enabled: $($log.Enabled); events examined: $($log.EventsExamined); time is the oldest retained event" })
            foreach ($issue in $log.Issues) {
                $evidence.Add([pscustomobject]@{ Type = 'Warning'; Time = ''; Item = "Event ID $($log.EventId)"; Source = $log.Log; Details = $issue })
            }
            if ($log.PSObject.Properties['EventParseIssues']) {
                foreach ($issue in $log.EventParseIssues) {
                    $evidence.Add([pscustomobject]@{ Type = 'Event parse error'; Time = ''; Item = "Event ID $($log.EventId)"; Source = $log.Log; Details = $issue })
                }
            }
            foreach ($finding in $log.Findings) {
                if ($log.Kind -eq 'Shell') {
                    $chain = if ($finding.PSObject.Properties['ProcessChain']) { $finding.ProcessChain } else { '' }
                    $evidence.Add([pscustomobject]@{ Type = 'IIS process chain'; Time = $finding.TimeCreated; Item = $finding.Image; Source = "$($finding.Source), record $($finding.RecordId)"; Details = "Chain: $chain; parent: $($finding.ParentImage); user: $($finding.User); command: $($finding.CommandLine)" })
                }
                else {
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
            $evidence.Add([pscustomobject]@{ Type = 'Running IIS process chain'; Time = $finding.TimeCreated; Item = $finding.Image; Source = "Process ID $($finding.ProcessId)"; Details = "Chain: $($finding.ProcessChain); parent: $($finding.ParentImage); parent process ID: $($finding.ParentProcessId); command: $($finding.CommandLine)" })
        }
        $iisRange = "Rows examined: $($report.IisLogs.RowsExamined); oldest UTC: $(Format-TSxDateTime $report.IisLogs.OldestEntryUtc); newest UTC: $(Format-TSxDateTime $report.IisLogs.NewestEntryUtc)."
        $evidence.Add([pscustomobject]@{ Type = 'IIS log coverage'; Time = ''; Item = "$($report.IisLogs.FilesScanned) files scanned"; Source = $report.IisLogs.Directories -join '; '; Details = "Only accessible W3C log files were checked. $iisRange" })
        foreach ($finding in $report.IisLogs.Findings) {
            $evidence.Add([pscustomobject]@{ Type = 'Suspicious IIS request'; Time = $finding.TimeUtc; Item = "Client: $($finding.ClientIP); HTTP: $($finding.HttpStatus); indicators: $($finding.Indicators)"; Source = "$($finding.Path), line $($finding.LineNumber)"; Details = $finding.RawLine })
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
                $isSummary = $entry.Type -eq 'Summary' -and $part -eq 0
                $rows.Add([pscustomobject]@{
                        Server = ConvertTo-TSxExcelText ([string]$report.ComputerName)
                        Result = if ($isSummary) { $result } else { '' }
                        Update = if ($isSummary) { $update } else { '' }
                        Shell = if ($isSummary) { $shell } else { '' }
                        IISVersion = if ($isSummary) { if ($report.IisPlatform.Version) { $report.IisPlatform.Version } else { $report.IisPlatform.VersionStatus } } else { '' }
                        IISService = if ($isSummary) { $report.IisPlatform.ServiceStatus } else { '' }
                        AspNetFramework = if ($isSummary) { $report.AspNetFeatures.Status } else { '' }
                        PendingReboot = if ($isSummary) { $report.PendingReboot.Status } else { '' }
                        Coverage = if ($isSummary) { $report.Coverage.Status } else { '' }
                        Type          = if ($parts -gt 1) { "$($entry.Type) (part $($part + 1) of $parts)" } else { $entry.Type }
                        Time = Format-TSxDateTime $entry.Time; Item = ConvertTo-TSxExcelText ([string]$entry.Item); Source = ConvertTo-TSxExcelText ([string]$entry.Source)
                        Details = ConvertTo-TSxExcelText ($details.Substring($offset, $length))
                        Action = if ($isSummary) { $action } else { '' }
                    })
            }
        }
    }
    $rows.ToArray()
}

function Export-TSxReports {
    param([object[]]$Reports, [string]$Path)

    ConvertTo-TSxReportRows -Reports $Reports | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -UseCulture -ErrorAction Stop
}

if ($InternalRemote) {
    Invoke-TSxLocalAssessment -Since $Since
    return
}

$scriptVersion = '1.0.0.22'
$scriptName = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
$logPath = Join-Path $PSScriptRoot ($scriptName + '.log')
$reports = @()
if (Test-Path -LiteralPath $logPath -PathType Container) {
    throw "Cannot create log file: $logPath is a directory."
}
Start-Transcript -LiteralPath $logPath -Force -ErrorAction Stop | Out-Null
try {
    Write-Host "${scriptName} version $scriptVersion"
    Write-Host "Log: $logPath"
    Write-Host "Search start: $(Format-TSxDateTime $Since)"
    Write-Host "Targets: $(if ($ComputerName) { $ComputerName -join ', ' } else { 'local computer' })"
    $collectionError = $null
    try {
        $reports = @(Get-TSxReports -ComputerName $ComputerName -Since $Since -ScriptPath $PSCommandPath)
        if ($reports.Count -eq 0) { throw 'No assessment reports were returned.' }
    }
    catch {
        $collectionError = $_
        $scope = if ($ComputerName) { 'Remote' } else { 'Local' }
        $targets = if ($ComputerName) { $ComputerName } else { @($env:COMPUTERNAME) }
        $reports = @(foreach ($target in $targets) {
            New-TSxFailureReport -Server $target -StartTime $Since -Message $collectionError.Exception.Message -Scope $scope
        })
    }
    $csvPath = Join-Path $PSScriptRoot ($scriptName + '.csv')
    Export-TSxReports -Reports $reports -Path $csvPath
    Write-Host "Report saved to: $csvPath"
    if ($collectionError) { throw $collectionError }
    if ($CsvOutput) {
        foreach ($result in $reports) {
            if ($result.IisPlatform.Legacy -eq $true) {
                Write-Host "WARNING: $($result.ComputerName) runs legacy IIS $($result.IisPlatform.Version). Upgrade Windows Server and IIS; see the report and Microsoft advisory." -ForegroundColor Red
            }
        }
    }
    else {
        foreach ($result in $reports) {
            Write-TSxNemesIISSummary -Report $result
        }
    }
}
catch {
    Write-Host "ERROR: $($_ | Out-String)"
    throw
}
finally {
    Stop-Transcript -ErrorAction Stop | Out-Null
    if ($reports.Count -gt 0) {
        Add-Content -LiteralPath $logPath -Value "`r`nComplete detailed results (CSV):" -Encoding UTF8 -ErrorAction Stop
        ConvertTo-TSxReportRows -Reports $reports | ConvertTo-Csv -NoTypeInformation -UseCulture |
            Add-Content -LiteralPath $logPath -Encoding UTF8 -ErrorAction Stop
    }
}