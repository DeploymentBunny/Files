<#
.SYNOPSIS
Lists Windows ESD entries from local Microsoft catalog XML files.

.DESCRIPTION
Parses catalog XML files from the bundled Catalogs folder or a supplied path,
normalizes operating system metadata, and returns filterable ESD download entries.

.PARAMETER AsJson
Outputs the resulting entries as JSON instead of PowerShell objects.

.PARAMETER CatalogPath
Optional path to catalog XML files.

.PARAMETER Architecture
Optional architecture filter, for example amd64 or arm64.

.PARAMETER Language
Optional language filter matching language code or language name.

.PARAMETER Version
Optional version filter matching OS version, build, or build version.

.PARAMETER OSLicense
Optional activation channel filter, for example Retail or Volume.

.PARAMETER NoProgress
Suppresses host progress output.

.PARAMETER OSName
Optional operating system name filter, for example Windows 10 or Windows 11.

.EXAMPLE
.\Show-TSxESDFiles.ps1 -Architecture amd64 -Language en-us

.NOTES
	FileName:    Show-TSxESDFiles.ps1
	Version:     1.2.11
	Author:      Mikael Nystrom
	Contact:     deploymentbunny@outlook.com
	Created:     2026-04-23
	Updated:     2026-11-26
	Twitter:     @mikael_nystrom

	Disclaimer:
	This script is provided "AS IS" with no warranties, confers no rights and
	is not supported by the author.
.LINK
	https://www.deploymentbunny.com
#>
#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
	[switch]$AsJson,
	[string]$CatalogPath,
	[ValidateSet('amd64', 'arm64')]
	[string]$Architecture,
	[string]$Version,
	[string]$Language,
	[ValidateSet('Windows 10', 'Windows 11')]
	[string]$OSName,
	[ValidateSet('Volume', 'Retail')]
	[string]$OSLicense,
	[switch]$NoProgress
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Script:LogRootPath = Join-Path $env:TEMP 'Get-TSxWIMfileFromInternet'
$Script:LogFilePath = Join-Path $Script:LogRootPath ("{0}.log" -f [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath))

Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop

Write-TSxLog -LogFilePath $Script:LogFilePath -Message "Script start. AsJson=$($AsJson.IsPresent); CatalogPath=$CatalogPath; OSName=$OSName" -WriteVerbose

function Write-TSxProgress {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[int]$Id,

		[Parameter(Mandatory = $true)]
		[string]$Activity,

		[Parameter(Mandatory = $true)]
		[string]$Status,

		[int]$PercentComplete = -1
	)

	if ($NoProgress) {
		return
	}

	if ($PercentComplete -ge 0) {
		Write-Progress -Id $Id -Activity $Activity -Status $Status -PercentComplete $PercentComplete
	}
	else {
		Write-Progress -Id $Id -Activity $Activity -Status $Status
	}
}

function Complete-TSxProgress {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[int]$Id,

		[Parameter(Mandatory = $true)]
		[string]$Activity
	)

	if ($NoProgress) {
		return
	}

	Write-Progress -Id $Id -Activity $Activity -Completed
}

# Catalog XML files (MCT format) ship alongside this script in the Catalogs subfolder.
# To use a different set of XML files, supply -CatalogPath.
$Script:DefaultCatalogPath = Join-Path $PSScriptRoot 'Catalogs'
$Script:FallbackCatalogPath = Join-Path (Join-Path $env:TEMP 'Get-TSxWIMfileFromInternet') 'Catalog'

function Get-OSDCloudCatalogXmlSource {
	[CmdletBinding()]
	param(
		[string]$CatalogPath
	)

	# 1 — explicit path supplied by caller
	if ($CatalogPath) {
		if (-not (Test-Path -Path $CatalogPath)) {
			throw "CatalogPath not found: $CatalogPath"
		}
		return [PSCustomObject]@{ Mode = 'Local'; Path = $CatalogPath }
	}

	# 2 — bundled Catalogs subfolder (default)
	if (Test-Path -Path $Script:DefaultCatalogPath) {
		Write-Verbose "Using bundled catalogs from: $Script:DefaultCatalogPath"
		return [PSCustomObject]@{ Mode = 'Local'; Path = $Script:DefaultCatalogPath }
	}

	# 3 — fallback catalog location used by earlier Update script versions
	if (Test-Path -Path $Script:FallbackCatalogPath) {
		Write-TSxLog -LogFilePath $Script:LogFilePath -Level 'WARN' -Message "Bundled Catalogs folder not found, using fallback path: $Script:FallbackCatalogPath" -WriteVerbose
		return [PSCustomObject]@{ Mode = 'Local'; Path = $Script:FallbackCatalogPath }
	}

	throw "No catalog path was found. Expected '$Script:DefaultCatalogPath'. Run Update-TSxESDCatalogs.ps1 to download catalog files."
}

function ConvertTo-OSDCloudOperatingSystemName {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[string]$OSBuild
	)

	switch ($OSBuild) {
		'19045' { return [PSCustomObject]@{ OperatingSystem = 'Windows 10 22H2'; OSName = 'Windows 10'; OSVersion = '22H2' } }
		'22000' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 21H2'; OSName = 'Windows 11'; OSVersion = '21H2' } }
		'22621' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 22H2'; OSName = 'Windows 11'; OSVersion = '22H2' } }
		'22631' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 23H2'; OSName = 'Windows 11'; OSVersion = '23H2' } }
		'26100' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 24H2'; OSName = 'Windows 11'; OSVersion = '24H2' } }
		'26200' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 25H2'; OSName = 'Windows 11'; OSVersion = '25H2' } }
		'26300' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 26H2'; OSName = 'Windows 11'; OSVersion = '26H2' } }
		'28000' { return [PSCustomObject]@{ OperatingSystem = 'Windows 11 26H1'; OSName = 'Windows 11'; OSVersion = '26H1' } }
		default { return $null }
	}
}

function Get-NodePropertyValue {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[object]$Node,

		[Parameter(Mandatory = $true)]
		[string[]]$Names
	)

	foreach ($name in $Names) {
		$prop = $Node.PSObject.Properties[$name]
		if ($prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') {
			return "$($prop.Value)"
		}
	}

	return $null
}

function Test-FilterMatch {
	[CmdletBinding()]
	param(
		[string]$Value,
		[string]$Filter
	)

	if (-not $Filter) {
		return $true
	}

	if (-not $Value) {
		return $false
	}

	return $Value -like "*$Filter*"
}

function Get-CollectionCount {
	[CmdletBinding()]
	param(
		[object]$InputObject
	)

	if ($null -eq $InputObject) {
		return 0
	}

	if ($InputObject -is [System.Collections.ICollection]) {
		return $InputObject.Count
	}

	return @($InputObject).Count
}

function Get-OSDCloudCatalogNodes {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory = $true)]
		[string]$Path
	)

	$nodes = New-Object System.Collections.Generic.List[object]

	$xmlFiles = Get-ChildItem -Path $Path -Filter '*.xml' -File -Recurse | Sort-Object FullName
	Write-TSxLog -LogFilePath $Script:LogFilePath -Message "Discovered $(Get-CollectionCount -InputObject $xmlFiles) catalog XML file(s) in path: $Path"
	$totalXmlFiles = Get-CollectionCount -InputObject $xmlFiles
	$fileIndex = 0
	foreach ($file in $xmlFiles) {
		$fileIndex++
		$xmlPercentComplete = if ($totalXmlFiles -gt 0) { [int](($fileIndex / $totalXmlFiles) * 100) } else { 0 }
		Write-TSxProgress -Id 1100 -Activity 'Loading ESD catalogs' -Status ("Reading {0} ({1}/{2})" -f $file.Name, $fileIndex, $totalXmlFiles) -PercentComplete $xmlPercentComplete
		$xml = [xml](Get-Content -Path $file.FullName -Raw)
		$fileNodes = $xml.MCT.Catalogs.Catalog.PublishedMedia.Files.File
		if (-not $fileNodes) { continue }
		foreach ($node in ($fileNodes | Sort-Object FileName)) {
			$nodes.Add($node)
		}
	}
	Complete-TSxProgress -Id 1100 -Activity 'Loading ESD catalogs'

	return $nodes
}

function Get-OSDCloudEsdFiles {
	[CmdletBinding()]
	param(
		[string]$CatalogPath
	)

	$source = Get-OSDCloudCatalogXmlSource -CatalogPath $CatalogPath
	$catalogNodes = Get-OSDCloudCatalogNodes -Path $source.Path

	$results = New-Object System.Collections.Generic.List[object]
	$seenIds = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
	$totalCatalogNodes = Get-CollectionCount -InputObject $catalogNodes
	$catalogNodeIndex = 0

	foreach ($node in $catalogNodes) {
		$catalogNodeIndex++
		$nodePercentComplete = if ($totalCatalogNodes -gt 0) { [int](($catalogNodeIndex / $totalCatalogNodes) * 100) } else { 0 }
		Write-TSxProgress -Id 1101 -Activity 'Processing ESD entries' -Status ("Processing entry {0}/{1}" -f $catalogNodeIndex, $totalCatalogNodes) -PercentComplete $nodePercentComplete
		$fileName = Get-NodePropertyValue -Node $node -Names @('FileName', 'Filename')
		if (-not $fileName) { continue }
		if ($fileName -notmatch '(?i)\.esd$') { continue }

		$languageCode = Get-NodePropertyValue -Node $node -Names @('LanguageCode', 'Language')
		$languageName = Get-NodePropertyValue -Node $node -Names @('Language', 'LanguageCode')
		$architectureValue = Get-NodePropertyValue -Node $node -Names @('Architecture')
		$sizeValue = Get-NodePropertyValue -Node $node -Names @('Size')
		$sha1Value = Get-NodePropertyValue -Node $node -Names @('Sha1', 'SHA1')
		$sha256Value = Get-NodePropertyValue -Node $node -Names @('Sha256', 'SHA256')
		$filePathValue = Get-NodePropertyValue -Node $node -Names @('FilePath', 'Url', 'URL')

		$osBuild = $null
		try {
			$osBuild = $fileName.Substring(0, 5)
		}
		catch {
			continue
		}

		$osInfo = ConvertTo-OSDCloudOperatingSystemName -OSBuild $osBuild
		if (-not $osInfo) { continue }

		$osArchitecture = $null
		if ($architectureValue -match 'x64') {
			$osArchitecture = 'amd64'
		}
		elseif ($architectureValue -match 'arm64') {
			$osArchitecture = 'arm64'
		}
		else {
			continue
		}

		$osActivation = $null
		if ($fileName -match 'clientconsumer_ret') {
			$osActivation = 'Retail'
		}
		elseif ($fileName -match 'CLIENTBUSINESS_VOL') {
			$osActivation = 'Volume'
		}
		else {
			continue
		}

		$osBuildVersion = ($fileName -split '\.', 3)[0..1] -join '.'
		$id = "$($osInfo.OperatingSystem) $osArchitecture $osActivation $languageCode $osBuildVersion"
		if (-not $seenIds.Add($id)) { continue }

		$results.Add([PSCustomObject]@{
			Format          = 'ESD'
			SourceUrl       = $filePathValue
			Id             = $id
			OperatingSystem = $osInfo.OperatingSystem
			OSName         = $osInfo.OSName
			OSVersion      = $osInfo.OSVersion
			OSArchitecture = $osArchitecture
			OSActivation   = $osActivation
			OSLanguageCode = $languageCode
			OSLanguage     = $languageName
			OSBuild        = $osBuild
			OSBuildVersion = $osBuildVersion
			Size           = $sizeValue
			Sha1           = $sha1Value
			Sha256         = $sha256Value
			FileName       = $fileName
			FilePath       = $filePathValue
			CatalogSource  = $source.Mode
		})
	}

	Write-TSxLog -LogFilePath $Script:LogFilePath -Message "Catalog parsing complete. Collected $($results.Count) ESD record(s) before final sort."
	Complete-TSxProgress -Id 1101 -Activity 'Processing ESD entries'
	$results |
		Sort-Object -Property FileName -Unique |
		Sort-Object -Property @{ Expression = { $_.OperatingSystem }; Descending = $true }, OSArchitecture, OSActivation, OSLanguageCode
}

function Test-ExecutionPrerequisites {
	[CmdletBinding()]
	param()

	if ($PSVersionTable.PSVersion.Major -notin @(5, 7) -or
		($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -ne 1)) {
		throw 'This script requires Windows PowerShell 5.1 or PowerShell 7.'
	}
}

try {
	Test-ExecutionPrerequisites
	$downloads = Get-OSDCloudEsdFiles -CatalogPath $CatalogPath
	Write-TSxLog -LogFilePath $Script:LogFilePath -Message "Loaded $(Get-CollectionCount -InputObject $downloads) ESD record(s) before filtering."

	if ($Architecture -or $Language -or $Version -or $OSName -or $OSLicense) {
		$downloads = $downloads | Where-Object {
			$architectureMatch = Test-FilterMatch -Value $_.OSArchitecture -Filter $Architecture
			$languageMatch = (Test-FilterMatch -Value $_.OSLanguageCode -Filter $Language) -or (Test-FilterMatch -Value $_.OSLanguage -Filter $Language)
			$versionMatch = (Test-FilterMatch -Value $_.OSVersion -Filter $Version) -or (Test-FilterMatch -Value $_.OSBuild -Filter $Version) -or (Test-FilterMatch -Value $_.OSBuildVersion -Filter $Version)
			$osNameMatch = Test-FilterMatch -Value $_.OSName -Filter $OSName
			$licenseMatch = Test-FilterMatch -Value $_.OSActivation -Filter $OSLicense
			$architectureMatch -and $languageMatch -and $versionMatch -and $osNameMatch -and $licenseMatch
		}
		Write-TSxLog -LogFilePath $Script:LogFilePath -Message "Applied filters. Remaining $(Get-CollectionCount -InputObject $downloads) ESD record(s)."
	}

	if ($AsJson) {
		Write-TSxLog -LogFilePath $Script:LogFilePath -Message 'Rendering output as JSON.'
		if (-not $downloads) {
			'[]'
		}
		else {
			$downloads | ConvertTo-Json -Depth 3
		}
	}
	else {
		$downloads
	}
} catch {
	Write-TSxLog -LogFilePath $Script:LogFilePath -Level 'ERROR' -Message "Unhandled error: $($_.Exception.Message)" -WriteVerbose
	throw
} finally {
	Write-TSxLog -LogFilePath $Script:LogFilePath -Message 'Script end.' -WriteVerbose
}

