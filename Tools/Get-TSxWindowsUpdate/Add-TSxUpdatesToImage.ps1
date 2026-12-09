<#
.SYNOPSIS
	Injects MSU updates into an offline WIM or VHDX image.

.DESCRIPTION
	Mounts an image in place and injects one or more update packages (.msu/.cab) into the offline image using DISM.
	Supports WIM servicing through Mount-WindowsImage / Add-WindowsPackage / Dismount-WindowsImage,
	and VHDX servicing through Mount-VHD plus Add-WindowsPackage against the offline Windows volume.

.PARAMETER Image
	Path to the image file (.wim or .vhdx) to service in place.

.PARAMETER UpdatePath
	Path to a folder containing .msu/.cab files, or a direct path to a single .msu/.cab file.

.PARAMETER Index
	WIM index to service. Only used when the image is a .wim file. Default: 1.

.PARAMETER ScratchDirectory
	Optional scratch path used by DISM cmdlets.

.PARAMETER TempPath
	Directory for temporary servicing files. Defaults to the system temp directory.

.EXAMPLE
	.\Add-TSxUpdatesToImage.ps1 -Image C:\Images\install.wim -UpdatePath C:\Updates -Index 1 -Verbose

.EXAMPLE
	.\Add-TSxUpdatesToImage.ps1 -Image C:\Images\server.vhdx -UpdatePath C:\Updates -Verbose

.NOTES
	FileName:    Add-TSxUpdatesToImage.ps1
	Version:     1.0.8
	Author:      Mikael Nystrom
	Contact:     @mikael_nystrom
	Created:     2026-05-22
	Updated:     2026-11-27
	Twitter:     @mikael_nystrom

	Disclaimer:
	This script is provided "AS IS" with no warranties, confers no rights and
	is not supported by the author.
.LINK
	https://www.deploymentbunny.com

.FUNCTIONALITY
	Serves as an offline image servicing front end for injecting MSU/CAB updates into WIM and VHDX images.
#>
#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
	[Parameter(ValueFromPipeline = $true)]
	[psobject]$InputObject,

	[Parameter()]
	[ValidateNotNullOrEmpty()]
	[string]$Image,

	[Parameter(Mandatory = $true)]
	[ValidateNotNull()]
	[object[]]$UpdatePath,

	[Parameter()]
	[ValidateRange(1, 999)]
	[int]$Index = 1,

	[Parameter()]
	[string]$ScratchDirectory,

	[Parameter()]
	[string]$TempPath
)

Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop
Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxWindowsUpdateUtility\TSxWindowsUpdateUtility.psd1') -Force -ErrorAction Stop

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Assert-TSxCliEnvironment

$script:TempPath = Resolve-TSxTempPath -Path $TempPath
$script:LogRootPath = Join-Path $env:TEMP 'Get-TSxWindowsUpdate'
$script:LogFilePath = Join-Path $script:LogRootPath 'Add-TSxUpdatesToImage.log'

Start-TSxLog -FilePath $script:LogFilePath

if ($MyInvocation.ExpectingInput) {
	$pipelineInputObjects = @($input)
	if ($pipelineInputObjects.Count -gt 1) {
		throw 'Pipe one image path at a time to Add-TSxUpdatesToImage.'
	}
	if ($pipelineInputObjects.Count -eq 1) {
		$InputObject = $pipelineInputObjects[0]
	}
}

if ([string]::IsNullOrWhiteSpace($Image) -and $InputObject) {
	if ($InputObject -is [string]) {
		$Image = $InputObject
	}
	else {
		foreach ($name in @('Path', 'WIMFile', 'FullName')) {
			$property = $InputObject.PSObject.Properties[$name]
			if ($property -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) {
				$Image = [string]$property.Value
				break
			}
		}
	}
}
if ([string]::IsNullOrWhiteSpace($Image)) {
	throw 'Provide an image path with -Image or through the pipeline.'
}
if (-not $UpdatePath -or $UpdatePath.Count -eq 0) {
	throw 'UpdatePath is required. Pass a package path, folder, or download results with -UpdatePath.'
}

Write-TSxLog -LogFilePath $script:LogFilePath -Message ("Script start. Image={0}; UpdatePath={1}; Index={2}; TempPath={3}; WhatIf={4}" -f $Image, ($UpdatePath -join ';'), $Index, $script:TempPath, $WhatIfPreference)

Assert-TSxAdministrator

if ([string]::IsNullOrWhiteSpace($ScratchDirectory)) {
	$ScratchDirectory = $script:TempPath
}

$imageItem = Get-Item -Path $Image -ErrorAction Stop
$imageExtension = $imageItem.Extension.ToLowerInvariant()
if ($imageExtension -notin @('.wim', '.vhdx')) {
	throw "Unsupported image type '$imageExtension'. Only .wim and .vhdx are supported."
}

$resolvedUpdatePaths = New-Object System.Collections.Generic.List[string]
foreach ($updateItem in $UpdatePath) {
	if ($updateItem -is [string]) {
		$resolvedUpdatePaths.Add($updateItem)
	}
	else {
		$wasDownloadedProperty = $updateItem.PSObject.Properties['WasDownloaded']
		$wasSkippedProperty = $updateItem.PSObject.Properties['WasSkipped']
		if ($wasDownloadedProperty -and $wasSkippedProperty -and
			-not $wasDownloadedProperty.Value -and -not $wasSkippedProperty.Value) {
			throw 'An update was not downloaded; refusing to apply a WhatIf or unapproved result.'
		}
		$pathProperty = $updateItem.PSObject.Properties['Path']
		if (-not $pathProperty -or [string]::IsNullOrWhiteSpace([string]$pathProperty.Value)) {
			$pathProperty = $updateItem.PSObject.Properties['DestinationPath']
		}
		if (-not $pathProperty -or [string]::IsNullOrWhiteSpace([string]$pathProperty.Value)) {
			throw 'An update object must have a Path or DestinationPath property.'
		}
		$resolvedUpdatePaths.Add([string]$pathProperty.Value)
	}
}

$packages = New-Object System.Collections.Generic.List[object]
foreach ($updatePathItem in $resolvedUpdatePaths | Select-Object -Unique) {
	foreach ($package in (Get-TSxMsuFiles -Path $updatePathItem)) {
		$packages.Add($package)
	}
}
if ($packages.Count -eq 0) {
	throw 'No supported update packages were resolved from UpdatePath.'
}
$packages = @($packages | Sort-Object -Property FullName -Unique)
Write-TSxLog -LogFilePath $script:LogFilePath -Message "Discovered $($packages.Count) MSU package(s) to inject."

if ($ScratchDirectory) {
	if (-not (Test-Path -Path $ScratchDirectory)) {
		if ($PSCmdlet.ShouldProcess($ScratchDirectory, 'Create scratch directory')) {
			$null = New-Item -Path $ScratchDirectory -ItemType Directory -Force
		}
	}

	try {
		$resolvedScratchPath = (Resolve-Path -Path $ScratchDirectory -ErrorAction Stop).Path
		$scratchRoot = Split-Path -Path $resolvedScratchPath -Qualifier
		$minimumScratchFreeBytes = [int64]10GB

		if (-not [string]::IsNullOrWhiteSpace($scratchRoot)) {
			$driveName = $scratchRoot.TrimEnd(':', '\')
			$scratchDrive = Get-PSDrive -Name $driveName -ErrorAction Stop
			$freeBytes = [int64]$scratchDrive.Free

			if ($freeBytes -lt $minimumScratchFreeBytes) {
				$freeGb = [math]::Round(($freeBytes / 1GB), 2)
				$minGb = [math]::Round(($minimumScratchFreeBytes / 1GB), 0)
				$warningMessage = ('ScratchDirectory "{0}" has only {1} GB free. At least {2} GB is recommended for offline servicing. Low free space can cause DISM failures or unstable servicing behavior.' -f $resolvedScratchPath, $freeGb, $minGb)
				Write-Warning $warningMessage
				Write-TSxLog -LogFilePath $script:LogFilePath -Level 'WARN' -Message $warningMessage
			}
			else {
				Write-TSxLog -LogFilePath $script:LogFilePath -Message ('ScratchDirectory free space check passed: {0} GB available at {1}.' -f [math]::Round(($freeBytes / 1GB), 2), $resolvedScratchPath)
			}
		}
	}
	catch {
		$spaceCheckWarning = ('Unable to validate free space for ScratchDirectory "{0}". Continue with caution. Error: {1}' -f $ScratchDirectory, $_.Exception.Message)
		Write-Warning $spaceCheckWarning
		Write-TSxLog -LogFilePath $script:LogFilePath -Level 'WARN' -Message $spaceCheckWarning
	}
}

$resolvedImage = $imageItem.FullName

if ($imageExtension -eq '.vhdx') {
	Import-TSxWindowsModule -Name Hyper-V
	if (-not (Get-Command -Name Mount-VHD -ErrorAction SilentlyContinue)) {
		throw 'Mount-VHD is not available. Install/enable Hyper-V management tools to service VHDX images.'
	}
}

if (-not $PSCmdlet.ShouldProcess($resolvedImage, 'Inject MSU packages into image')) {
	return
}

if ($imageExtension -eq '.wim') {
	Import-TSxWindowsModule -Name Dism
	Add-TSxPackagesToWim -ImagePath $resolvedImage -ImageIndex $Index -Packages $packages -ScratchPath $ScratchDirectory -TempPath $script:TempPath
}
elseif ($imageExtension -eq '.vhdx') {
	Import-TSxWindowsModule -Name Dism
	Add-TSxPackagesToVhdx -ImagePath $resolvedImage -Packages $packages -ScratchPath $ScratchDirectory -TempPath $script:TempPath
}

Write-TSxLog -LogFilePath $script:LogFilePath -Message "Completed successfully. Patched image: $resolvedImage"
Write-Output $resolvedImage
