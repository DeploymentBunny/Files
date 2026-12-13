<#
.SYNOPSIS
    Checks .NET Framework System.Web and Windows IIS update status.
.DESCRIPTION
    Compares .NET Framework System.Web versions against the known fixed versions
    for CVE-2026-142748 and Windows builds for CVE-2026-105519, not against
    the latest .NET or Windows release. Run in 64-bit
    PowerShell as administrator for the best coverage. Returns one flat overview
    object per computer, or file and issue details with -Detailed. Remote checks
    use PowerShell Remoting and the current credentials.
.PARAMETER ComputerName
    One or more remote Windows computers. Omit to check the local computer.
.PARAMETER Detailed
    Return detailed summary, file and issue rows instead of one overview row.
.EXAMPLE
    .\Test-TSxIisCveUpdates.ps1 | Format-List
.EXAMPLE
    .\Test-TSxIisCveUpdates.ps1 -ComputerName SERVER01,SERVER02
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,
    [switch]$Detailed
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
    if ($Version.Minor -in 6, 7 -and $Build -in 14393, 17763) { return '4.7.4152.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -lt 9000 -and $Build -in 14393, 17763, 19044, 19045, 20348) { return '4.8.4813.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -in 19044, 19045, 20348, 22631, 26100, 26200, 28000) { return '4.8.9366.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -eq 26300) { return '4.8.10011.0' }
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
            // Read the mapped PE resource, not the current file at the module path.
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
                }
                catch {
                    $issues.Add("Cannot read mapped System.Web version for worker $($worker.Id), $($module.FileName): $($_.Exception.Message)")
                    $files.Add([pscustomobject]@{ ProcessId = $worker.Id; Path = $module.FileName; Version = ''; FixedVersion = ''; Status = 'Unknown' })
                }
            }
        }
        catch { $issues.Add("Cannot inspect IIS worker $($worker.Id) modules (including possible cross-bitness restrictions): $($_.Exception.Message)") }
        finally { $worker.Dispose() }
    }
    if ($workers.Count -eq 0 -and $status -eq 'Checked') { $status = 'NoRunningWorkers' }
    [pscustomobject]@{ Status = $status; WorkersExamined = $workers.Count; Files = @($files.ToArray()); Issues = @($issues.ToArray()) }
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

function Get-TSx105519PatchAssessment {
    param([int]$Build, [int]$UBR, [object]$IISInstalled, [string]$ProductType, [string]$RebootStatus)
    $minimum = $null
    $standardMinimum = $null
    if ($ProductType -in @('WinNT', 'ServerNT', 'LanmanNT')) {
        switch ($Build) {
            14393 { $minimum = 9784 }
            17763 { $minimum = 9625 }
            19044 { if ($ProductType -eq 'WinNT') { $minimum = 7943 } }
            19045 { if ($ProductType -eq 'WinNT') { $minimum = 7943 } }
            20348 { if ($ProductType -ne 'WinNT') { $minimum = 6019 } }
            26100 {
                if ($ProductType -eq 'WinNT') { $minimum = 10187; $standardMinimum = 10251 }
                else { $minimum = 33922; $standardMinimum = 34034 }
            }
            26200 { if ($ProductType -eq 'WinNT') { $minimum = 10187; $standardMinimum = 10251 } }
            26300 { if ($ProductType -eq 'WinNT') { $minimum = 10187; $standardMinimum = 10251 } }
            28000 { if ($ProductType -eq 'WinNT') { $minimum = 3782 } }
        }
    }
    if ($null -eq $IISInstalled) { $status = 'Unknown' }
    elseif (-not $IISInstalled) { $status = 'IISNotDetected' }
    elseif ($Build -in @(7600,7601,9200,9600)) { $status = 'LegacyNotAssessed' }
    elseif ($null -eq $minimum -or $UBR -lt 0) { $status = 'Unknown' }
    elseif ($UBR -lt $minimum) { $status = 'BelowFixedBuild' }
    elseif ($null -ne $standardMinimum -and $UBR -lt $standardMinimum) { $status = 'HotpatchBuildVerifyUpdate' }
    elseif ($RebootStatus -eq 'Yes') { $status = 'BuildUpdatedRestartPending' }
    else { $status = 'BuildUpdatedVerifyRestart' }
    [pscustomobject]@{
        Status = $status; OSBuild = $Build; UBR = $UBR; ProductType = $ProductType
        MinimumUBR = $minimum; StandardMinimumUBR = $standardMinimum
        Note = 'Build comparison includes hotpatch thresholds and does not prove the applicable update is installed or active. Verify servicing and restart requirements with Microsoft; no log findings prove safety.'
    }
}

function Invoke-TSxDotNetUpdateAssessment {
    if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
        throw 'Run this script in 64-bit PowerShell to avoid filesystem and registry redirection.'
    }

    $issues = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[object]]::new()
    $windowsIssues = [System.Collections.Generic.List[string]]::new()
    $build = 0
    $ubr = -1
    $productType = ''
    $iis = $null
    try {
        $os = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $build = [int]$os.CurrentBuildNumber
        if ($build -le 0) { throw 'Invalid Windows build number.' }
        $ubrProperty = $os.PSObject.Properties['UBR']
        if (-not $ubrProperty -or $null -eq $ubrProperty.Value -or
            -not [int]::TryParse([string]$ubrProperty.Value, [ref]$ubr) -or $ubr -lt 0) {
            $ubr = -1
            $windowsIssues.Add('Cannot determine Windows build revision (UBR).')
        }
    }
    catch {
        $build = 0
        $ubr = -1
        $message = "Cannot determine Windows build: $($_.Exception.Message)"
        $issues.Add($message)
        $windowsIssues.Add($message)
    }
    try {
        $product = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\ProductOptions' -ErrorAction Stop
        $property = $product.PSObject.Properties['ProductType']
        if (-not $property -or [string]$property.Value -notin @('WinNT', 'ServerNT', 'LanmanNT')) {
            throw 'Windows product type is missing or invalid.'
        }
        $productType = [string]$property.Value
    }
    catch { $windowsIssues.Add("Cannot determine Windows product type: $($_.Exception.Message)") }
    try { $iis = Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\W3SVC' -ErrorAction Stop }
    catch { $windowsIssues.Add("Cannot check IIS service registration: $($_.Exception.Message)") }
    $reboot = Get-TSxPendingReboot
    foreach ($issue in $reboot.Issues) { $windowsIssues.Add($issue) }
    $patch = Get-TSx105519PatchAssessment -Build $build -UBR $ubr -IISInstalled $iis -ProductType $productType -RebootStatus $reboot.Status

    foreach ($root in @('Framework', 'Framework64')) {
        foreach ($runtime in @('v2.0.50727', 'v4.0.30319')) {
            $path = Join-Path $env:windir "Microsoft.NET\$root\$runtime\System.Web.dll"
            try {
                if (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop) {
                    $files.Add((Get-TSxWebFileAssessment -Path $path -Build $build))
                }
            }
            catch { $issues.Add("Cannot assess ${path}: $($_.Exception.Message)") }
        }
    }
    foreach ($relative in @(
        'assembly\GAC_32\System.Web', 'assembly\GAC_64\System.Web', 'assembly\GAC_MSIL\System.Web',
        'Microsoft.NET\assembly\GAC_32\System.Web', 'Microsoft.NET\assembly\GAC_64\System.Web',
        'Microsoft.NET\assembly\GAC_MSIL\System.Web'
    )) {
        $base = Join-Path $env:windir $relative
        try {
            if (-not (Test-Path -LiteralPath $base -PathType Container -ErrorAction Stop)) { continue }
            Get-ChildItem -LiteralPath $base -Filter 'System.Web.dll' -File -Recurse -ErrorAction Stop | ForEach-Object {
                $path = $_.FullName
                try { $files.Add((Get-TSxWebFileAssessment -Path $path -Build $build)) }
                catch { $issues.Add("Cannot assess ${path}: $($_.Exception.Message)") }
            }
        }
        catch { $issues.Add("Cannot enumerate ${base}: $($_.Exception.Message)") }
    }
    $diskStatus = if (@($files | Where-Object Status -eq 'BelowFixedVersion').Count -gt 0) { 'PotentiallyVulnerable' }
    elseif ($build -eq 0 -or $files.Count -eq 0 -or $issues.Count -gt 0 -or @($files | Where-Object Status -eq 'Unknown').Count -gt 0) { 'Unknown' }
    else { 'UpdatedOnDiskVerifyRestart' }

    [pscustomobject]@{
        ComputerName = $env:COMPUTERNAME
        WindowsBuild = if ($build -gt 0) { $build } else { $null }
        Vulnerability = 'CVE-2026-142748'
        Disk = [pscustomobject]@{ Status = $diskStatus; Files = @($files.ToArray()); Issues = @($issues.ToArray()) }
        LoadedSystemWeb = Get-TSxLoadedSystemWeb -Build $build
        Windows = [pscustomobject]@{
            Status = $patch.Status; Files = @(); Issues = @($windowsIssues.ToArray())
            Version = if ($build -gt 0 -and $ubr -ge 0) { "$build.$ubr" } else { $null }
            FixedVersion = if ($null -ne $patch.MinimumUBR) { "$build.$($patch.MinimumUBR)" } else { $null }
            StandardFixedVersion = if ($null -ne $patch.StandardMinimumUBR) { "$build.$($patch.StandardMinimumUBR)" } else { $null }
            ProductType = $productType; RestartStatus = $reboot.Status
            RestartReasons = @($reboot.Reasons); Note = $patch.Note
        }
    }
}

function ConvertTo-TSxDotNetUpdateRows {
    param([object]$Report)

    foreach ($check in @('Disk', 'LoadedSystemWeb', 'Windows')) {
        $assessment = $Report.$check
        $status = $assessment.Status
        $workers = if ($check -eq 'LoadedSystemWeb') { $assessment.WorkersExamined } else { $null }
        if ($check -eq 'LoadedSystemWeb' -and $status -eq 'Checked') {
            $status = if (@($assessment.Files | Where-Object Status -eq 'OlderModuleReported').Count -gt 0) { 'OlderModuleReported' }
            elseif ($assessment.Issues.Count -gt 0 -or $assessment.Files.Count -eq 0 -or
                @($assessment.Files | Where-Object Status -eq 'Unknown').Count -gt 0) { 'Unknown' }
            else { 'UpdatedModuleReported' }
        }
        $common = @{
            ComputerName = $Report.ComputerName; WindowsBuild = $Report.WindowsBuild
            Vulnerability = if ($check -eq 'Windows') { 'CVE-2026-105519' } else { $Report.Vulnerability }
        }
        $summarizeDisk = $check -eq 'Disk' -and $status -eq 'UpdatedOnDiskVerifyRestart'
        $summaryDetails = if ($summarizeDisk) { "All $($assessment.Files.Count) discovered files are updated. Verify restart." }
        elseif ($check -eq 'Windows') {
            "Build: $($assessment.Version); minimum: $($assessment.FixedVersion); standard minimum: $($assessment.StandardFixedVersion); product: $($assessment.ProductType); restart pending: $($assessment.RestartStatus); reasons: $($assessment.RestartReasons -join '; '). $($assessment.Note)"
        }
        else { $null }
        [pscustomobject]@{
            ComputerName = $common.ComputerName; Check = $check; Type = 'Summary'; Status = $status
            Version = if ($check -eq 'Windows') { $assessment.Version } else { $null }
            FixedVersion = if ($check -eq 'Windows') { $assessment.FixedVersion } else { $null }
            StandardFixedVersion = if ($check -eq 'Windows') { $assessment.StandardFixedVersion } else { $null }
            RestartStatus = if ($check -eq 'Windows') { $assessment.RestartStatus } else { $null }
            ProcessId = $null; Path = $null; Details = $summaryDetails
            WindowsBuild = $common.WindowsBuild; WorkersExamined = $workers; Vulnerability = $common.Vulnerability
        }
        $filesToReport = if ($summarizeDisk) { @() } else { $assessment.Files }
        foreach ($file in $filesToReport) {
            $details = "Version: $($file.Version); fixed: $($file.FixedVersion); path: $($file.Path)"
            if ($check -eq 'LoadedSystemWeb') { $details = "PID: $($file.ProcessId); $details" }
            [pscustomobject]@{
                ComputerName = $common.ComputerName; Check = $check; Type = 'File'; Status = $file.Status
                Version = $file.Version; FixedVersion = $file.FixedVersion
                StandardFixedVersion = $null; RestartStatus = $null
                ProcessId = if ($check -eq 'LoadedSystemWeb') { $file.ProcessId } else { $null }
                Path = $file.Path; Details = $details; WindowsBuild = $common.WindowsBuild
                WorkersExamined = $workers; Vulnerability = $common.Vulnerability
            }
        }
        foreach ($issue in $assessment.Issues) {
            [pscustomobject]@{
                ComputerName = $common.ComputerName; Check = $check; Type = 'Issue'; Status = 'Unknown'
                Version = $null; FixedVersion = $null; ProcessId = $null; Path = $null; Details = $issue
                StandardFixedVersion = $null; RestartStatus = $null
                WindowsBuild = $common.WindowsBuild; WorkersExamined = $workers; Vulnerability = $common.Vulnerability
            }
        }
    }
}

function ConvertTo-TSxDotNetOverview {
    param([object[]]$Rows)

    $disk = @($Rows | Where-Object { $_.Check -eq 'Disk' -and $_.Type -eq 'Summary' })[0]
    $loaded = @($Rows | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'Summary' })[0]
    $windows = @($Rows | Where-Object { $_.Check -eq 'Windows' -and $_.Type -eq 'Summary' })[0]
    $issues = @($Rows | Where-Object Type -eq 'Issue')
    [pscustomobject]@{
        ComputerName = $disk.ComputerName
        DiskStatus = $disk.Status
        LoadedStatus = $loaded.Status
        WindowsStatus = $windows.Status
        RestartStatus = $windows.RestartStatus
        IssueCount = $issues.Count
        IssueDetails = (@($issues | Select-Object -ExpandProperty Details -Unique) -join '; ')
        WorkersExamined = $loaded.WorkersExamined
        WindowsBuild = $disk.WindowsBuild
        WindowsVersion = $windows.Version
        WindowsFixedVersion = $windows.FixedVersion
        WindowsStandardFixedVersion = $windows.StandardFixedVersion
        Vulnerability = $disk.Vulnerability
        WindowsVulnerability = $windows.Vulnerability
    }
}

function Get-TSxDotNetUpdateReports {
    param([string[]]$ComputerName, [string]$ScriptPath, [switch]$Detailed)

    $source = Get-Content -LiteralPath $ScriptPath -Raw -ErrorAction Stop
    foreach ($server in $ComputerName) {
        try {
            $reports = @(Invoke-Command -ComputerName $server -ErrorAction Stop -ScriptBlock {
                param($Source)
                & ([scriptblock]::Create($Source)) -Detailed
            } -ArgumentList $source)
            $properties = @('ComputerName', 'Check', 'Type', 'Status', 'Version', 'FixedVersion', 'StandardFixedVersion', 'RestartStatus',
                'ProcessId', 'Path', 'Details', 'WindowsBuild', 'WorkersExamined', 'Vulnerability')
            if ($reports.Count -lt 3 -or @($reports | Where-Object {
                $row = $_
                @($properties | Where-Object { -not $row.PSObject.Properties[$_] }).Count -gt 0
            }).Count -gt 0 -or
                @($reports | Where-Object { $_.Check -eq 'Disk' -and $_.Type -eq 'Summary' }).Count -ne 1 -or
                @($reports | Where-Object { $_.Check -eq 'LoadedSystemWeb' -and $_.Type -eq 'Summary' }).Count -ne 1 -or
                @($reports | Where-Object { $_.Check -eq 'Windows' -and $_.Type -eq 'Summary' }).Count -ne 1) {
                throw 'The remote check did not return valid disk, loaded-module and Windows results.'
            }
            $reports = @($reports | Select-Object -Property $properties)
        }
        catch {
            $message = "Remote check failed: $($_.Exception.Message)"
            $failure = [pscustomobject]@{
                ComputerName = $server
                WindowsBuild = $null
                Vulnerability = 'CVE-2026-142748'
                Disk = [pscustomobject]@{ Status = 'Unknown'; Files = @(); Issues = @($message) }
                LoadedSystemWeb = [pscustomobject]@{ Status = 'Unknown'; WorkersExamined = 0; Files = @(); Issues = @($message) }
                Windows = [pscustomobject]@{
                    Status = 'Unknown'; Files = @(); Issues = @($message); Version = $null; FixedVersion = $null
                    StandardFixedVersion = $null; ProductType = ''; RestartStatus = 'Unknown'; RestartReasons = @()
                    Note = 'Windows update assessment was not run.'
                }
            }
            $reports = @(ConvertTo-TSxDotNetUpdateRows -Report $failure)
        }
        if ($Detailed) { $reports }
        else { ConvertTo-TSxDotNetOverview -Rows $reports }
    }
}

$rows = if ($ComputerName) {
    Get-TSxDotNetUpdateReports -ComputerName $ComputerName -ScriptPath $PSCommandPath -Detailed:$Detailed
}
else {
    $report = Invoke-TSxDotNetUpdateAssessment
    $localRows = @(ConvertTo-TSxDotNetUpdateRows -Report $report)
    if ($Detailed) { $localRows }
    else { ConvertTo-TSxDotNetOverview -Rows $localRows }
}
foreach ($row in $rows) {
    $columns = if ($Detailed) { @('ComputerName', 'Check', 'Status', 'Details') }
    else { @('ComputerName', 'DiskStatus', 'LoadedStatus', 'WindowsStatus') }
    $display = [System.Management.Automation.PSPropertySet]::new(
        'DefaultDisplayPropertySet', [string[]]$columns
    )
    $row | Add-Member -MemberType MemberSet -Name PSStandardMembers -Value $display -Force -ErrorAction Stop
    $row
}