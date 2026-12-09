<#
.SYNOPSIS
Converts a WIM image to a bootable virtual disk.

.DESCRIPTION
Creates and partitions a new virtual disk (VHD/VHDX), applies a selected image
from a WIM file, and configures boot support based on the selected disk layout
(BIOS, UEFI, or COMBO).

The script can optionally:
- Copy an SxS source folder into the mounted image
- Enable optional Windows features (with SxS source)
- Add CAB packages from a folder
- Copy extra content into the image

The script requires local administrator privileges.

.PARAMETER Sourcefile
Path to the source WIM file. May be omitted when a path is piped in.

.PARAMETER InputObject
Optional piped WIM path or object with a Path property. The destination path and disk layout remain required.

.PARAMETER DestinationFile
Path to the destination virtual disk file (for example, .vhdx).

.PARAMETER Disklayout
Partition and boot layout: UEFI, BIOS, or COMBO.
COMBO uses a layout that supports both BIOS and UEFI boot.

.PARAMETER Index
WIM image index to apply.

.PARAMETER SizeInMB
Virtual disk size in MB. For example, 120000 is approximately 120 GB.

.PARAMETER SXSFolderCopy
If specified, copies PathtoSXSFolder to the mounted image under Sources\SXS.

.PARAMETER PathtoSXSFolder
Path to a Side-by-Side (SxS) source folder.
Required when Features is specified.

.PARAMETER PathtoExtraFolder
If defined, this folder is copied into the mounted image under Tools.

.PARAMETER PathtoPackagesFolder
If defined, all .cab packages in this folder are added to the mounted image.

.PARAMETER Features
Array of optional Windows features to enable on the mounted image.
When this parameter is used, PathtoSXSFolder must also be specified.

.PARAMETER OSVersion
Used for legacy image handling when building W7 or W2K8R2 images
("w7", "w2k8r2").

.PARAMETER DISMExe
Optional path or command name for DISM.exe.

.PARAMETER VHDType
Virtual disk allocation type: EXPANDABLE or FIXED.

.PARAMETER RemoveOldVHD
If specified, removes an existing destination virtual disk before creating a new one.

.PARAMETER TempPath
Directory for transient working files. Logs remain under %TEMP%.

.EXAMPLE
.\Convert-TSxWIM2VHD.ps1 -Sourcefile C:\IMF\TS001.WIM -DestinationFile C:\IMF\TS001.vhdx -Disklayout UEFI -Index 1 -SizeInMB 120000

.NOTES
    Requires:  Windows PowerShell 5.1 or PowerShell 7 on Windows.
               Must be run from an elevated session.
               DISM.exe (or a custom path supplied via -DISMExe), DISM and Storage
               must be available. Hyper-V management tools are required for
               virtual disk creation.
               -Features requires -PathtoSXSFolder to be specified and the path must exist.
               -SXSFolderCopy requires -PathtoSXSFolder when the SXS content is needed.

    Version: 1.0.2
    Date: 2026-05-18

    Author - Mikael Nystrom
    Twitter: @mikael_nystrom

    Disclaimer:
    This script is provided "AS IS" with no warranties, confers no rights and
    is not supported by the author.
#>

#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
Param(
    [Parameter(ValueFromPipeline = $true)]
    [psobject]
    $InputObject,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]
    $Sourcefile,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]
    $DestinationFile,

    [Parameter(Mandatory = $true)]
    [ValidateSet("BIOS", "UEFI", "COMBO")]
    [string]
    $Disklayout,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 999)]
    [int]
    $Index = 1,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1024, 4194304)]
    [int]
    $SizeInMB = 120000,

    [Parameter(Mandatory = $false)]
    [switch]
    $SXSFolderCopy,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]
    $PathtoSXSFolder,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]
    $PathtoExtraFolder,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]
    $PathtoPackagesFolder,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string[]]
    $Features,

    [Parameter(Mandatory = $false)]
    [ValidateSet("w7", "w2k8r2")]
    [string]
    $OSVersion,

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]
    $DISMExe = "dism.exe",

    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [ValidateSet('EXPANDABLE', 'FIXED')]
    [string]
    $VHDType = 'EXPANDABLE',

    [switch]$RemoveOldVHD,

    [Parameter()]
    [string]$TempPath
)

if ($PSVersionTable.PSVersion.Major -notin @(5, 7) -or
    ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -ne 1)) {
    throw 'This script requires Windows PowerShell 5.1 or PowerShell 7.'
}
$moduleParameters = @{ ErrorAction = 'Stop' }
if ($PSVersionTable.PSVersion.Major -eq 7) { $moduleParameters.UseWindowsPowerShell = $true }
Import-Module -Name Dism @moduleParameters
Import-Module -Name Storage @moduleParameters

if ($PSBoundParameters['Verbose']) {
    $VerbosePreference = "Continue"
}

function Write-TSxStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    Write-Host "[Convert-TSxWIM2VHD] $Message" -ForegroundColor Green
    Write-TSxLog -LogFilePath $Script:TSxLogFile -Message $Message
}

if (-not (Get-Command -Name New-VHD -ErrorAction SilentlyContinue)) {
    Import-Module -Name Hyper-V @moduleParameters
}

if (-not (Get-Command -Name New-VHD -ErrorAction SilentlyContinue)) {
    throw 'New-VHD is unavailable. Install Hyper-V management tools.'
}

function New-TSxVHD {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$VHDFile,

        [Parameter(Mandatory = $true)]
        [int]$VHDSizeinMB,

        [Parameter(Mandatory = $true)]
        [ValidateSet('EXPANDABLE', 'FIXED')]
        [string]$VHDType
    )

    $sizeBytes = [int64]$VHDSizeinMB * 1MB
    if ($VHDType -eq 'FIXED') {
        New-VHD -Path $VHDFile -SizeBytes $sizeBytes -Fixed -ErrorAction Stop | Out-Null
    }
    else {
        New-VHD -Path $VHDFile -SizeBytes $sizeBytes -Dynamic -ErrorAction Stop | Out-Null
    }
}

function Invoke-TSxExe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,

        [Parameter(Mandatory = $false)]
        [string]$Arguments,

        [Parameter(Mandatory = $false)]
        [int[]]$SuccessfulReturnCode = @(0)
    )

    Write-Verbose "Executing: $Executable $Arguments"
    $stdOutFile = Join-Path $Script:TempPath ('{0}.stdout.tmp' -f [guid]::NewGuid().ToString('N'))
    $stdErrFile = Join-Path $Script:TempPath ('{0}.stderr.tmp' -f [guid]::NewGuid().ToString('N'))
    New-Item -Path $stdOutFile -ItemType File -Force -ErrorAction Stop | Out-Null
    New-Item -Path $stdErrFile -ItemType File -Force -ErrorAction Stop | Out-Null

    try {
        $proc = Start-Process -FilePath $Executable -ArgumentList $Arguments -NoNewWindow -PassThru -Wait -ErrorAction Stop -RedirectStandardOutput $stdOutFile -RedirectStandardError $stdErrFile
        $stdOut = Get-Content -Path $stdOutFile -Raw -ErrorAction SilentlyContinue
        $stdErr = Get-Content -Path $stdErrFile -Raw -ErrorAction SilentlyContinue

        if ($VerbosePreference -ne 'SilentlyContinue') {
            foreach ($line in (($stdOut -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
                Write-Verbose "[$Executable] $line"
            }
            foreach ($line in (($stdErr -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
                Write-Verbose "[$Executable][stderr] $line"
            }
        }

        if ($proc.ExitCode -notin $SuccessfulReturnCode) {
            $details = @($stdErr, $stdOut) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            if ($details.Count -gt 0) {
                throw "Command failed: $Executable $Arguments (ExitCode=$($proc.ExitCode)). $($details -join ' ')"
            }

            throw "Command failed: $Executable $Arguments (ExitCode=$($proc.ExitCode))."
        }
    }
    finally {
        Remove-Item -Path $stdOutFile -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $stdErrFile -Force -ErrorAction SilentlyContinue
    }
}

# Logging
$Script:ToolName = 'Convert-TSxWIM2VHD'
$Script:LogFolder = Join-Path $env:TEMP 'Convert-TSxWIMToVHD'
$Script:TSxLogFile = Join-Path $Script:LogFolder "$Script:ToolName.log"
$Script:DismLogFile = Join-Path $Script:LogFolder "$Script:ToolName.dism.log"

Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop

if ($MyInvocation.ExpectingInput) {
    $pipelineInputObjects = @($input)
    if ($pipelineInputObjects.Count -gt 1) {
        throw 'Pipe one WIM path at a time to Convert-TSxWIM2VHD.'
    }
    if ($pipelineInputObjects.Count -eq 1) {
        $InputObject = $pipelineInputObjects[0]
    }
}
elseif ($PSBoundParameters.ContainsKey('InputObject')) {
    $InputObject = $PSBoundParameters['InputObject']
}

if ([string]::IsNullOrWhiteSpace($Sourcefile) -and $InputObject) {
    if ($InputObject -is [string]) {
        $Sourcefile = $InputObject
    }
    else {
        foreach ($name in @('Path', 'WIMFile', 'FullName')) {
            $property = $InputObject.PSObject.Properties[$name]
            if ($property -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) {
                $Sourcefile = [string]$property.Value
                break
            }
        }
    }
}
if ([string]::IsNullOrWhiteSpace($Sourcefile)) {
    throw 'Provide a WIM path with -Sourcefile or through the pipeline.'
}
if (-not (Test-Path -LiteralPath $Sourcefile -PathType Leaf)) {
    throw "Source WIM file not found: $Sourcefile"
}

if ($InputObject -and -not $PSBoundParameters.ContainsKey('Index') -and $InputObject.PSObject.Properties['ImageIndex'] -and $InputObject.ImageIndex) {
    $Index = [int]$InputObject.ImageIndex
}

Write-TSxStatus -Message "Starting conversion. Layout=$Disklayout, Index=$Index, Type=$VHDType"
Write-TSxStatus -Message "Source: $Sourcefile"
Write-TSxStatus -Message "Destination: $DestinationFile"

if ($PSBoundParameters.ContainsKey('Features')) {
    if (-not $PSBoundParameters.ContainsKey('PathtoSXSFolder') -or [string]::IsNullOrWhiteSpace($PathtoSXSFolder)) {
        throw "-Features requires -PathtoSXSFolder to be specified."
    }

    if (-not (Test-Path -Path $PathtoSXSFolder)) {
        throw "-PathtoSXSFolder path '$PathtoSXSFolder' does not exist."
    }
}


if ((Test-Path -LiteralPath $DestinationFile -PathType Leaf) -and -not $RemoveOldVHD) {
    throw "$DestinationFile already exists. Use -RemoveOldVHD to replace it."
}

$destinationDirectory = Split-Path -Path ([System.IO.Path]::GetFullPath($DestinationFile)) -Parent
if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
    throw "Destination directory does not exist: $destinationDirectory"
}

$selectedImage = Get-WindowsImage -ImagePath $Sourcefile -Index $Index -ErrorAction Stop
$minimumImageSize = [int64]$selectedImage.ImageSize + 1GB
if ([int64]$SizeInMB * 1MB -lt $minimumImageSize) {
    throw ('SizeInMB ({0}) is too small for selected WIM index {1}; at least {2} MB is required.' -f $SizeInMB, $Index, [math]::Ceiling($minimumImageSize / 1MB))
}

$requiredFreeBytes = if ($VHDType -eq 'FIXED') { [int64]$SizeInMB * 1MB } else { $minimumImageSize }
$destinationRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($DestinationFile))
try {
    $destinationDrive = New-Object System.IO.DriveInfo -ArgumentList $destinationRoot
    if (-not $destinationDrive.IsReady) {
        throw "Destination drive is not ready: $destinationRoot"
    }
    if ($destinationDrive.AvailableFreeSpace -lt $requiredFreeBytes) {
        throw ('Insufficient free space on {0}: {1} GB available, {2} GB required.' -f $destinationRoot, [math]::Round(($destinationDrive.AvailableFreeSpace / 1GB), 2), [math]::Ceiling($requiredFreeBytes / 1GB))
    }
}
catch {
    if ($_.Exception.Message -like 'Insufficient free space*' -or $_.Exception.Message -like 'Destination drive is not ready*') {
        throw
    }
    Write-Warning ('Unable to validate free space for destination "{0}". Error: {1}' -f $destinationRoot, $_.Exception.Message)
}

if (-not $PSCmdlet.ShouldProcess($DestinationFile, 'Create virtual disk from WIM image')) {
    return
}

$Script:TempPath = if ([string]::IsNullOrWhiteSpace($TempPath)) { [System.IO.Path]::GetTempPath() } else { [System.IO.Path]::GetFullPath($TempPath) }
if (Test-Path -LiteralPath $Script:TempPath -PathType Leaf) {
    throw "TempPath must be a directory, not a file: $Script:TempPath"
}
if (-not (Test-Path -LiteralPath $Script:TempPath -PathType Container)) {
    New-Item -Path $Script:TempPath -ItemType Directory -Force -ErrorAction Stop | Out-Null
}

if (Test-Path -LiteralPath $DestinationFile -PathType Leaf) {
    Write-Warning "$DestinationFile exists and -RemoveOldVHD is set to $RemoveOldVHD, trying to remove"
    Remove-Item -Path $DestinationFile -Force -ErrorAction Stop
}

Write-TSxStatus -Message 'Creating and preparing virtual disk'

#Apply WIM to VHD(x)
Switch ($Disklayout) {
    BIOS {
        $VHDFile = $DestinationFile
        $Null = New-TSxVHD -VHDFile $VHDFile -VHDSizeinMB $SizeinMB -VHDType $VHDType
        $Null = Mount-DiskImage -ImagePath $VHDFile
        $VHDDisk = Get-DiskImage -ImagePath $VHDFile | Get-Disk
        $VHDDiskNumber = [string]$VHDDisk.Number
        Write-Verbose "Disknumber is now $VHDDiskNumber"

        # Format VHDx
        $Null = Initialize-Disk -Number $VHDDiskNumber -PartitionStyle MBR
        Write-Verbose "Initialize disk as MBR"
        $VHDDrive = New-Partition -DiskNumber $VHDDiskNumber -UseMaximumSize -IsActive
        $Null = $VHDDrive | Format-Volume -FileSystem NTFS -NewFileSystemLabel OSDisk -Confirm:$false
        $Null = Add-PartitionAccessPath -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive.PartitionNumber -AssignDriveLetter
        $VHDDrive = Get-Partition -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive.PartitionNumber
        $VHDVolume = [string]$VHDDrive.DriveLetter + ":"
        Write-Verbose "OSDrive Driveletter is now = $VHDVolume"
        $VHDVolumeBoot = [string]$VHDDrive.DriveLetter + ":"
        Write-Verbose "OSBoot Driveletter is now = $VHDVolumeBoot"

        #Apply Image
        Start-Sleep -Seconds 5
        $Exe = $DISMExe
        $Arguments = " /apply-Image /ImageFile:""$SourceFile"" /index:$Index /ApplyDir:$VHDVolume\"
        $Null = Expand-WindowsImage -ImagePath $SourceFile -ApplyPath $VHDVolume -Index $Index -LogPath $Script:DismLogFile
    }
    UEFI {
        $VHDFile = $DestinationFile
        $Null = New-TSxVHD -VHDFile $VHDFile -VHDSizeinMB $SizeinMB -VHDType $VHDType
        $Null = Mount-DiskImage -ImagePath $VHDFile
        $VHDDisk = Get-DiskImage -ImagePath $VHDFile | Get-Disk
        $VHDDiskNumber = [string]$VHDDisk.Number
        Write-Verbose "Disknumber is now $VHDDiskNumber"

        # Format VHDx
        $Null = Initialize-Disk -Number $VHDDiskNumber -PartitionStyle GPT
        $VHDDrive1 = New-Partition -DiskNumber $VHDDiskNumber -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -Size 499MB
        $Null = $VHDDrive1 | Format-Volume -FileSystem FAT32 -NewFileSystemLabel System -Confirm:$false
        $null = New-Partition -DiskNumber $VHDDiskNumber -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' -Size 128MB
        $VHDDrive3 = New-Partition -DiskNumber $VHDDiskNumber -GptType '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -UseMaximumSize
        $Null = $VHDDrive3 | Format-Volume -FileSystem NTFS -NewFileSystemLabel OSDisk -Confirm:$false
        $Null = Add-PartitionAccessPath -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive1.PartitionNumber -AssignDriveLetter
        $Null = $VHDDrive1 = Get-Partition -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive1.PartitionNumber
        $Null = Add-PartitionAccessPath -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive3.PartitionNumber -AssignDriveLetter
        $VHDDrive3 = Get-Partition -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive3.PartitionNumber
        $VHDVolume = [string]$VHDDrive3.DriveLetter + ":"
        Write-Verbose "OSDrive Driveletter is now = $VHDVolume"
        $VHDVolumeBoot = [string]$VHDDrive1.DriveLetter + ":"
        Write-Verbose "OSBoot Driveletter is now = $VHDVolumeBoot"

        #Apply Image
        Start-Sleep -Seconds 5
        $Exe = $DISMExe
        $Arguments = " /apply-Image /ImageFile:""$SourceFile"" /index:$Index /ApplyDir:$VHDVolume\"
        $Null = Expand-WindowsImage -ImagePath $SourceFile -ApplyPath $VHDVolume -Index $Index -LogPath $Script:DismLogFile
    }
    COMBO {
        $VHDFile = $DestinationFile
        $Null = New-TSxVHD -VHDFile $VHDFile -VHDSizeinMB $SizeinMB -VHDType $VHDType
        $Null = Mount-DiskImage -ImagePath $VHDFile
        $VHDDisk = Get-DiskImage -ImagePath $VHDFile | Get-Disk
        $VHDDiskNumber = [string]$VHDDisk.Number
        Write-Verbose "Disknumber is now $VHDDiskNumber"

        # Format VHDx
        $Null = Initialize-Disk -Number $VHDDiskNumber -PartitionStyle MBR
        Write-Verbose "Initialize disk as MBR"
        $VHDDrive1 = New-Partition -DiskNumber $VHDDiskNumber -Size 499MB -IsActive
        $Null = $VHDDrive1 | Format-Volume -FileSystem FAT32 -NewFileSystemLabel BootDisk -Confirm:$false
        $VHDDrive3 = New-Partition -DiskNumber $VHDDiskNumber -UseMaximumSize
        $Null = $VHDDrive3 | Format-Volume -FileSystem NTFS -NewFileSystemLabel OSDisk -Confirm:$false
        $Null = Add-PartitionAccessPath -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive1.PartitionNumber -AssignDriveLetter
        $VHDDrive1 = Get-Partition -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive1.PartitionNumber
        $Null = Add-PartitionAccessPath -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive3.PartitionNumber -AssignDriveLetter
        $VHDDrive3 = Get-Partition -DiskNumber $VHDDiskNumber -PartitionNumber $VHDDrive3.PartitionNumber
        $VHDVolume = [string]$VHDDrive3.DriveLetter + ":"
        $VHDVolumeBoot = [string]$VHDDrive1.DriveLetter + ":"
        Write-Verbose "OSDrive Driveletter is now = $VHDVolume"

        #Apply Image
        Start-Sleep -Seconds 5
        $Exe = $DISMExe
        $Arguments = " /apply-Image /ImageFile:""$SourceFile"" /index:$Index /ApplyDir:$VHDVolume\"
        $Null = Expand-WindowsImage -ImagePath $SourceFile -ApplyPath $VHDVolume -Index $Index -LogPath $Script:DismLogFile
    }
}

#Apply BCD to VHD(x)
Write-TSxStatus -Message 'Applying boot configuration'
Switch ($Disklayout) {
    BIOS {
        Switch ($OSVersion) {
            W7 {
                # Apply BootFiles
                $Exe = "bcdboot"
                $Arguments = "$VHDVolume\Windows /s $VHDVolume"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments
            }
            W2K8R2 {
                # Apply BootFiles
                $Exe = "bcdboot.exe"
                $Arguments = "$VHDVolume\Windows /s $VHDVolume"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments
            }
            Default {
                # Apply BootFiles
                Write-Verbose "Creating the BCD"
                $Exe = "bcdboot.exe"
                $Arguments = "$VHDVolume\Windows /s $VHDVolume /f BIOS"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments

                Write-Verbose "Fixing the BCD store on $($VHDVolumeBoot) for VMM"
                $Exe = "bcdedit.exe"
                $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{bootmgr`} device locate"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments

                $Exe = "bcdedit.exe"
                $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{default`} device locate"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments

                $Exe = "bcdedit.exe"
                $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{default`} osdevice locate"
                $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments
            }
        }
    }
    UEFI {
        # Apply BootFiles
        $Exe = "bcdboot"
        $Arguments = "$VHDVolume\Windows /s $VHDVolumeBoot /f UEFI"
        $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments

        # Change ID on FAT32 Partition, since we cannot assign the correct ID at creationtime depending on a "feature" in Windows
        $DiskPartTextFile = Join-Path $Script:TempPath ("diskpart-{0}.txt" -f [guid]::NewGuid().ToString('N'))
        $Null = Set-Content $DiskPartTextFile "select disk $VHDDiskNumber"
        $Null = Add-Content $DiskPartTextFile "Select Partition 2"
        $Null = Add-Content $DiskPartTextFile "Set ID=c12a7328-f81f-11d2-ba4b-00a0c93ec93b OVERRIDE"
        $Null = Add-Content $DiskPartTextFile "GPT Attributes=0x8000000000000000"
        $Exe = "diskpart.exe"
        $Arguments = "/s $DiskPartTextFile"
        $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments
        Remove-Item -Path $DiskPartTextFile -Force -ErrorAction SilentlyContinue
    }
    COMBO {
        # Apply BootFiles
        Write-Verbose "Creating the BCD"
        $Exe = "bcdboot.exe"
        $Arguments = "$VHDVolume\Windows /s $VHDVolumeBoot /f ALL"
        Invoke-TSxExe -Executable $Exe -Arguments $Arguments

        Write-Verbose "Fixing the BCD store on $($VHDVolumeBoot) for VMM"
        $Exe = "bcdedit.exe"
        $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{bootmgr`} device locate"
        Invoke-TSxExe -Executable $Exe -Arguments $Arguments

        $Exe = "bcdedit.exe"
        $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{default`} device locate"
        Invoke-TSxExe -Executable $Exe -Arguments $Arguments

        $Exe = "bcdedit.exe"
        $Arguments = "/store $($VHDVolumeBoot)boot\bcd /set `{default`} osdevice locate"
        Invoke-TSxExe -Executable $Exe -Arguments $Arguments
    }
}

#Copy SXS Folders to VHD(X)
Write-TSxStatus -Message 'Applying optional customizations'
If ($SXSFolderCopy) {
    If ($PathtoSXSFolder -like '') {
        Write-Verbose "No SXS folder specified"
    }
    elseif (-not (Test-Path -Path $PathtoSXSFolder)) {
        Write-Warning "$PathtoSXSFolder does not exist!"
    }
    else {
        Write-Verbose "Execute Copy-Item $PathtoSXSFolder $VHDVolume\Sources\SXS -Force -Recurse"
        $Null = Copy-Item $PathtoSXSFolder $VHDVolume\Sources\SXS -Force -Recurse
    }
}

#Copy Extra Folders to VHD(X)
If ($PathtoExtraFolder -like '') {
    Write-Verbose "No Extra folder specified"
}
else {
    if (Test-Path $PathtoExtraFolder) {
        Write-Verbose "Execute Copy-Item $PathtoExtraFolder $VHDVolume\Tools -Force -Recurse"
        $Null = Copy-Item $PathtoExtraFolder $VHDVolume\Tools -Force -Recurse
    }
    else {
        Write-Warning "$PathtoExtraFolder does not exist!"
    }
}

#Enable features
If ($Features) {
    Foreach ($Feature in $Features) {
        # $Null = Enable-WindowsOptionalFeature -FeatureName $Feature -Source $PathtoSXSFolder -Path $VHDVolume -All -LimitAccess
        $Exe = $DISMExe
        $Arguments = "/Image:$VHDVolume /Enable-Feature /FeatureName:$Feature /All /Source:$PathtoSXSFolder /LimitAccess /LogPath:`"$Script:DismLogFile`""
        $Null = Invoke-TSxExe -Executable $Exe -Arguments $Arguments
    }
}

#Apply packges to VHD(X)
If ($PathtoPackagesFolder -like '') {
    Write-Verbose "No Packages folder specified"
}
else {
    if (Test-Path $PathtoPackagesFolder) {
        Write-Verbose "Searching for packages"
        $Packges = Get-Childitem -Path $PathtoPackagesFolder -Filter *.cab
        foreach ($Packge in $Packges) {
            $Null = Add-WindowsPackage -Path $VHDVolume -PackagePath $Packge.Fullname -LogPath $Script:DismLogFile
        }
    }
    else {
        Write-Warning "$PathtoPackagesFolder does not exist!"
    }
}

# Dismount VHDX
Write-TSxStatus -Message 'Finalizing and dismounting virtual disk'
$Null = Dismount-DiskImage -ImagePath $VHDFile
Write-TSxStatus -Message "Completed WIM conversion to '$VHDFile'."
return $VHDFile
