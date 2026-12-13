#Requires -Version 5.1

<#
.SYNOPSIS
    Windows OS, .NET Framework and NemesIIS patch assessment.

.DESCRIPTION
    Collects:
      - Windows version and build
      - Latest OS cumulative update installation event
      - Latest .NET Framework update installation event
      - System.Web.dll versions
      - Last system boot
      - Reboot status after updates
      - Pending reboot indicators

    Compatible with Windows PowerShell 5.1 and PowerShell 7.x.

    Compares Windows builds for CVE-2026-105519 and System.Web.dll versions
    for CVE-2026-142748, not the latest available updates. A matching build or
    file version alone does not establish that the fix is active.
    Overall status also compares the latest detected Windows and .NET update
    events with the last boot and checks pending restart indicators.

    Read-only. No system changes are performed.
.PARAMETER AsObject
    Return the detailed assessment as a structured object without displaying
    diagnostic details. By default a compact summary object is returned.
.PARAMETER ComputerName
    Check one or more remote computers. Omit this parameter to check locally.
    Computer names can also be piped in by value or through a ComputerName property.
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,
    [switch]$AsObject,
    [switch]$RemoteExecution
)

process {
$ErrorActionPreference = 'Stop'
$scriptVersion = '1.0.0.2'
if (-not $RemoteExecution) {
    Write-Host "$([IO.Path]::GetFileNameWithoutExtension($PSCommandPath)) version $scriptVersion"
}

# --------------------------------------------------
# Helper: Extract KB number
# --------------------------------------------------

function Get-KBNumber {
    param([string]$Message)

    if ($Message -match 'KB\d{6,8}') {
        return $Matches[0]
    }

    return 'Unknown'
}

# --------------------------------------------------
# Helper: Update status
# --------------------------------------------------

function Get-UpdateStatus {
    param(
        [string]$Type,
        $Update,
        [AllowNull()]$LastBoot
    )

    if ($null -eq $Update) {
        return [PSCustomObject]@{
            Type        = $Type
            KB          = 'Unknown'
            InstalledOn = $null
            LastBoot    = $LastBoot
            Status      = 'INCONCLUSIVE'
            Description = 'No matching installation event found'
        }
    }

    $validBoot = $LastBoot -is [datetime] -and $LastBoot -gt [datetime]::MinValue
    $validUpdateTime = $Update.TimeCreated -is [datetime] -and $Update.TimeCreated -gt [datetime]::MinValue
    $Status = if (-not $validBoot -or -not $validUpdateTime) {
        'INCONCLUSIVE'
    }
    elseif ($LastBoot -gt $Update.TimeCreated) {
        'RESTART OBSERVED'
    }
    else {
        'NO RESTART OBSERVED'
    }

    [PSCustomObject]@{
        Type        = $Type
        KB          = Get-KBNumber -Message $Update.Message
        InstalledOn = $Update.TimeCreated
        LastBoot    = $LastBoot
        Status      = $Status
        Description = $Update.Message
    }
}

function Get-TSxOverallPatchAssessment {
    param($WindowsAssessment, [string]$NemesIISStatus, [object[]]$PatchReport,
        [string]$PendingReboot, [object[]]$PendingRebootErrors)

    $reasons = [System.Collections.Generic.List[string]]::new()
    $updateRequired = $WindowsAssessment.Status -eq 'UPDATE REQUIRED' -or $NemesIISStatus -eq 'UPDATE REQUIRED'
    if ($WindowsAssessment.Status -eq 'UPDATE REQUIRED') { $reasons.Add('Windows build is below the security update threshold.') }
    if ($NemesIISStatus -eq 'UPDATE REQUIRED') { $reasons.Add('At least one checked System.Web.dll is below the security update threshold.') }

    $inconclusive = $false
    if ($WindowsAssessment.Status -ne 'BUILD MEETS THRESHOLD - VERIFY UPDATE' -and $WindowsAssessment.Status -ne 'UPDATE REQUIRED') {
        $inconclusive = $true
        $reasons.Add("Windows build assessment requires verification: $($WindowsAssessment.Status).")
    }
    if ($NemesIISStatus -notin @('UPDATED ON DISK - VERIFY RESTART', 'UPDATE REQUIRED')) {
        $inconclusive = $true
        $reasons.Add("System.Web.dll assessment is incomplete: $NemesIISStatus.")
    }

    $restartRequired = $PendingReboot -eq 'YES'
    if ($restartRequired) { $reasons.Add('Pending restart indicators were found.') }
    elseif ($PendingReboot -ne 'NO INDICATORS FOUND') {
        $inconclusive = $true
        $reasons.Add('Pending restart status could not be determined.')
    }
    if (@($PendingRebootErrors).Count -gt 0) {
        $inconclusive = $true
        $reasons.Add('One or more pending restart checks failed.')
    }

    foreach ($type in @('Windows OS', '.NET Framework')) {
        $matches = @($PatchReport | Where-Object Type -eq $type)
        if ($matches.Count -ne 1 -or $matches[0].Status -notin @('RESTART OBSERVED', 'NO RESTART OBSERVED')) {
            $inconclusive = $true
            $reasons.Add("Cannot establish restart timing for the latest detected $type update.")
        }
        elseif ($matches[0].Status -eq 'NO RESTART OBSERVED') {
            $restartRequired = $true
            $reasons.Add("The last boot was not after the latest detected $type update.")
        }
    }
    $status = if ($updateRequired) { 'UPDATE REQUIRED' }
    elseif ($restartRequired) { 'RESTART REQUIRED' }
    elseif ($inconclusive) { 'INCONCLUSIVE' }
    else { 'OK' }
    if ($status -eq 'OK') { $reasons.Add('The checked versions meet their thresholds and the last boot was after both detected update events; no pending restart indicators were found.') }
    [pscustomobject]@{ Status = $status; Reasons = @($reasons.ToArray()) }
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
    if ($Version.Minor -in 6, 7 -and $Build -in 14393, 17763) { return '4.7.4152.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -lt 9000 -and $Build -in 14393, 17763, 19044, 19045, 20348) { return '4.8.4813.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -in 19044, 19045, 20348, 22631, 26100, 26200, 28000) { return '4.8.9366.0' }
    if ($Version.Minor -eq 8 -and $Version.Build -ge 9000 -and $Build -eq 26300) { return '4.8.10011.0' }
    return $null
}

function Get-TSxWindowsPatchAssessment {
    param([int]$Build, [int]$UBR, [string]$ProductType)

    $minimum = $null
    $standard = $null
    if ($ProductType -in @('WinNT', 'ServerNT', 'LanmanNT')) {
        switch ($Build) {
            14393 { $minimum = 9784 }
            17763 { $minimum = 9625 }
            19044 { if ($ProductType -eq 'WinNT') { $minimum = 7943 } }
            19045 { if ($ProductType -eq 'WinNT') { $minimum = 7943 } }
            20348 { if ($ProductType -ne 'WinNT') { $minimum = 6019 } }
            26100 {
                if ($ProductType -eq 'WinNT') { $minimum = 10187; $standard = 10251 }
                else { $minimum = 33922; $standard = 34034 }
            }
            26200 { if ($ProductType -eq 'WinNT') { $minimum = 10187; $standard = 10251 } }
            26300 { if ($ProductType -eq 'WinNT') { $minimum = 10187; $standard = 10251 } }
            28000 { if ($ProductType -eq 'WinNT') { $minimum = 3782 } }
        }
    }
    $status = if ($null -eq $minimum -or $UBR -lt 0) { 'INCONCLUSIVE' }
    elseif ($UBR -lt $minimum) { 'UPDATE REQUIRED' }
    elseif ($null -ne $standard -and $UBR -lt $standard) { 'VERIFY HOTPATCH' }
    else { 'BUILD MEETS THRESHOLD - VERIFY UPDATE' }
    [pscustomobject]@{
        Status = $status
        MinimumBuild = if ($null -ne $minimum) { "$Build.$minimum" } else { $null }
        StandardBuild = if ($null -ne $standard) { "$Build.$standard" } else { $null }
        ProductType = $ProductType
    }
}

function Get-TSxSystemWebAssessment {
    param([string]$Path, [int]$Build)

    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction Stop)) {
            return [pscustomobject]@{ Path = $Path; FileVersion = 'NOT FOUND'; ProductVersion = ''; LastWriteTime = $null; FixedVersion = $null; Status = 'NOT FOUND'; Error = $null }
        }
        $file = Get-Item -LiteralPath $Path -ErrorAction Stop
        $info = $file.VersionInfo
        $version = [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart)
        $fixed = Get-TSxFixedSystemWebVersion -Build $Build -Version $version
        $status = if (-not $fixed) { 'INCONCLUSIVE' }
        elseif ($version -lt [version]$fixed) { 'UPDATE REQUIRED' }
        else { 'UPDATED ON DISK - VERIFY RESTART' }
        [pscustomobject]@{
            Path = $Path; FileVersion = "$version"; ProductVersion = $info.ProductVersion
            LastWriteTime = $file.LastWriteTime; FixedVersion = $fixed; Status = $status; Error = $null
        }
    }
    catch {
        [pscustomobject]@{ Path = $Path; FileVersion = 'UNKNOWN'; ProductVersion = ''; LastWriteTime = $null; FixedVersion = $null; Status = 'INCONCLUSIVE'; Error = $_.Exception.Message }
    }
}

# --------------------------------------------------
# 1. Operating System Information
# --------------------------------------------------

$targets = if ($ComputerName) { @($ComputerName) } else { @($env:COMPUTERNAME) }
foreach ($target in $targets) {
    if (-not $RemoteExecution -and $target -notin @('.', 'localhost', $env:COMPUTERNAME)) {
        try {
            $source = Get-Content -LiteralPath $PSCommandPath -Raw -ErrorAction Stop
            Invoke-Command -ComputerName $target -ErrorAction Stop -ScriptBlock {
                param([string]$ScriptSource, [bool]$ReturnObject)
                & ([scriptblock]::Create($ScriptSource)) -AsObject:$ReturnObject -RemoteExecution
            } -ArgumentList @($source, [bool]$AsObject)
        }
        catch {
            Write-Error -Message "Remote check failed for '$target': $($_.Exception.Message)" -ErrorAction Continue
        }
        continue
    }

$OS = Get-CimInstance -ClassName Win32_OperatingSystem

$Registry = Get-ItemProperty `
    -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

$UBR = -1
if (-not $Registry.PSObject.Properties['UBR'] -or $null -eq $Registry.UBR -or
    -not [int]::TryParse([string]$Registry.UBR, [ref]$UBR) -or $UBR -lt 0) {
    $UBR = -1
    Write-Warning 'Windows build revision (UBR) is unavailable; the OS update assessment is inconclusive.'
}
$Build = 0
if (-not [int]::TryParse([string]$Registry.CurrentBuildNumber, [ref]$Build) -or $Build -le 0) {
    $Build = 0
    Write-Warning 'Windows build number is unavailable; update assessments are inconclusive.'
}
$ProductType = ''
try {
    $Product = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\ProductOptions' -ErrorAction Stop
    if ($Product.ProductType -notin @('WinNT', 'ServerNT', 'LanmanNT')) { throw 'Windows product type is missing or invalid.' }
    $ProductType = [string]$Product.ProductType
}
catch { Write-Warning "Cannot determine Windows product type: $($_.Exception.Message)" }
$WindowsAssessment = Get-TSxWindowsPatchAssessment -Build $Build -UBR $UBR -ProductType $ProductType
$FullBuild = if ($Build -gt 0 -and $UBR -ge 0) { "$Build.$UBR" } elseif ($Build -gt 0) { "$Build (revision unknown)" } else { 'Unknown' }
$LastBoot = $OS.LastBootUpTime

# --------------------------------------------------
# 2. Windows Update Installation Events
# --------------------------------------------------

try {
    $Events = @(
        Get-WinEvent -FilterHashtable @{
            LogName      = 'System'
            ProviderName = 'Microsoft-Windows-WindowsUpdateClient'
            Id           = 19
        } -ErrorAction Stop
    )
}
catch {
    Write-Warning "Unable to retrieve Windows Update events: $_"
    $Events = @()
}

# --------------------------------------------------
# 3. Latest OS Cumulative Update
# --------------------------------------------------

$OSUpdate = $Events |
    Where-Object {
        $_.Message -match 'Cumulative Update' -and
        $_.Message -match 'Windows' -and
        $_.Message -notmatch '\.NET'
    } |
    Sort-Object TimeCreated -Descending |
    Select-Object -First 1

# --------------------------------------------------
# 4. Latest .NET Framework Update
# --------------------------------------------------

$NETUpdate = $Events |
    Where-Object {
        $_.Message -match '\.NET Framework' -and
        $_.Message -match 'Update'
    } |
    Sort-Object TimeCreated -Descending |
    Select-Object -First 1

# --------------------------------------------------
# 5. Patch Installation and Reboot Status
# --------------------------------------------------

$PatchReport = @(
    Get-UpdateStatus `
        -Type 'Windows OS' `
        -Update $OSUpdate `
        -LastBoot $LastBoot

    Get-UpdateStatus `
        -Type '.NET Framework' `
        -Update $NETUpdate `
        -LastBoot $LastBoot
)

# --------------------------------------------------
# 6. System.Web.dll Version Information
# --------------------------------------------------

$DllPaths = @(
    "$env:windir\Microsoft.NET\Framework\v4.0.30319\System.Web.dll"
    "$env:windir\Microsoft.NET\Framework64\v4.0.30319\System.Web.dll"
    "$env:windir\Microsoft.NET\Framework\v2.0.50727\System.Web.dll"
    "$env:windir\Microsoft.NET\Framework64\v2.0.50727\System.Web.dll"
)

$DllResults = @(foreach ($Path in $DllPaths) {
    Get-TSxSystemWebAssessment -Path $Path -Build $Build
})
$NemesIISStatus = if (@($DllResults | Where-Object Status -eq 'UPDATE REQUIRED').Count -gt 0) { 'UPDATE REQUIRED' }
elseif (@($DllResults | Where-Object Status -eq 'INCONCLUSIVE').Count -gt 0 -or
    @($DllResults | Where-Object Status -eq 'UPDATED ON DISK - VERIFY RESTART').Count -eq 0) { 'INCONCLUSIVE' }
else { 'UPDATED ON DISK - VERIFY RESTART' }

# --------------------------------------------------
# 7. Pending Reboot Detection
# --------------------------------------------------

$PendingRebootIndicators = @()
$PendingRebootErrors = @()

$CBSRebootPending =
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'

$WindowsUpdateRebootRequired =
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'

foreach ($check in @(
    @{ Path = $CBSRebootPending; Name = 'CBS RebootPending' }
    @{ Path = $WindowsUpdateRebootRequired; Name = 'Windows Update RebootRequired' }
)) {
    try {
        if (Test-Path -LiteralPath $check.Path -ErrorAction Stop) { $PendingRebootIndicators += $check.Name }
    }
    catch { $PendingRebootErrors += "Cannot check $($check.Path): $($_.Exception.Message)" }
}

$SessionManagerPath =
    'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'

try {
    $SessionManager = Get-ItemProperty -LiteralPath $SessionManagerPath -ErrorAction Stop
    foreach ($name in @('PendingFileRenameOperations', 'PendingFileRenameOperations2')) {
        $property = $SessionManager.PSObject.Properties[$name]
        if ($property -and @($property.Value | Where-Object { $_ }).Count -gt 0) { $PendingRebootIndicators += $name }
    }
}
catch { $PendingRebootErrors += "Cannot check ${SessionManagerPath}: $($_.Exception.Message)" }

$PendingReboot = if ($PendingRebootIndicators.Count -gt 0) {
    'YES'
}
else {
    if ($PendingRebootErrors.Count -gt 0) { 'INCONCLUSIVE' } else { 'NO INDICATORS FOUND' }
}

$OverallAssessment = Get-TSxOverallPatchAssessment -WindowsAssessment $WindowsAssessment `
    -NemesIISStatus $NemesIISStatus -PatchReport $PatchReport -PendingReboot $PendingReboot `
    -PendingRebootErrors $PendingRebootErrors

foreach ($issue in $PendingRebootErrors) { Write-Warning $issue }

$versionStatus = if ($WindowsAssessment.Status -eq 'UPDATE REQUIRED' -or $NemesIISStatus -eq 'UPDATE REQUIRED') { 'UPDATE REQUIRED' }
elseif ($WindowsAssessment.Status -eq 'BUILD MEETS THRESHOLD - VERIFY UPDATE' -and $NemesIISStatus -eq 'UPDATED ON DISK - VERIFY RESTART') { 'OK' }
else { 'UNKNOWN' }
$restartStatus = if (@($PatchReport | Where-Object Status -eq 'NO RESTART OBSERVED').Count -gt 0) { 'NO' }
elseif (@($PatchReport | Where-Object Status -eq 'RESTART OBSERVED').Count -eq 2) { 'YES' }
else { 'UNKNOWN' }

$Result = [PSCustomObject]@{
    ComputerName   = $env:COMPUTERNAME
    OSAndDllVersions = $versionStatus
    RestartedAfterUpdates = $restartStatus
    OverallStatus = $OverallAssessment.Status
    ScriptVersion  = $scriptVersion
    OS             = $OS.Caption
    Build          = $FullBuild
    LastBoot       = $LastBoot
    PatchStatus    = $PatchReport
    WindowsAssessment = $WindowsAssessment
    DllVersions    = $DllResults
    PendingReboot  = $PendingReboot
    RebootReasons  = $PendingRebootIndicators
    RebootErrors   = $PendingRebootErrors
    NemesIISStatus = $NemesIISStatus
    OverallAssessment = $OverallAssessment
}

if ($AsObject) {
    $Result
    continue
}

if ($OverallAssessment.Status -ne 'OK') {
    Write-Host ''
    Write-Host 'DETAILS:'
    foreach ($reason in $OverallAssessment.Reasons) { Write-Host "  $reason" }
    Write-Host "  Computer: $($env:COMPUTERNAME); OS build: $FullBuild; minimum: $($WindowsAssessment.MinimumBuild); standard minimum: $($WindowsAssessment.StandardBuild)"
    Write-Host "  Windows build assessment: $($WindowsAssessment.Status); product type: $ProductType"
    foreach ($file in $DllResults) {
        Write-Host "  DLL: $($file.Path); version: $($file.FileVersion); minimum: $($file.FixedVersion); status: $($file.Status)"
        if ($file.Error) { Write-Host "    Error: $($file.Error)" }
    }
    Write-Host "  Last boot: $LastBoot; pending restart: $PendingReboot"
    foreach ($patch in $PatchReport) {
        Write-Host "  Update: $($patch.Type); KB: $($patch.KB); installed: $($patch.InstalledOn); restart: $($patch.Status)"
    }
    foreach ($indicator in $PendingRebootIndicators) { Write-Host "  Pending restart indicator: $indicator" }
    Write-Host '  Details are limited to checked files, build, detected events and restart indicators.'
}

[PSCustomObject]@{
    ComputerName = $env:COMPUTERNAME
    OSAndDllVersions = $versionStatus
    RestartedAfterUpdates = $restartStatus
    OverallStatus = $OverallAssessment.Status
}
}
}