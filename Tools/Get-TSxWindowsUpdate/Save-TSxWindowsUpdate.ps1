<#
.SYNOPSIS
    Downloads one or more Windows updates from Microsoft Update Catalog.

.DESCRIPTION
    Accepts update objects from the catalog list script, resolves downloadable files for each UpdateId,
    selects the best file for the requested architecture, and downloads to a target folder.

.PARAMETER InputObject
    Pipeline input object containing at least UpdateId, and optionally KB, Architecture, and Title.

.PARAMETER Path
    Destination folder for downloaded updates.

.PARAMETER Force
    Overwrites existing destination files and recreates the log file content for the current execution.

.PARAMETER UiProgress
    Emits progress updates as information records for UI wrappers.

.PARAMETER NoProgress
    Suppresses native PowerShell progress output for standalone usage.

.PARAMETER UseLegacyTranser
    Forces the legacy HTTP transfer path instead of BITS.

.PARAMETER TempPath
    Directory for temporary working files. Defaults to the system temp directory.

.EXAMPLE
    Get-TSxWindowsUpdateList.ps1 -OperatingSystem 'Windows 11 24H2' -LatestOnly |
        .\Save-TSxWindowsUpdate.ps1 -Path 'C:\Temp\Updates' -Verbose -WhatIf

.NOTES
    FileName:    Save-TSxWindowsUpdate.ps1
    Version:     1.2.24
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
    Resolves catalog download links and downloads selected update files to disk.
#>
#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
    [ValidateNotNull()]
    [psobject]$InputObject,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [Parameter()]
    [switch]$Force,

    [Parameter()]
    [switch]$UiProgress,

    [Parameter()]
    [switch]$NoProgress,

    [Parameter()]
    [switch]$UseLegacyTranser,

    [Parameter()]
    [string]$TempPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop
Import-Module -Name (Join-Path $PSScriptRoot 'Modules\TSxWindowsUpdateUtility\TSxWindowsUpdateUtility.psd1') -Force -ErrorAction Stop
Assert-TSxCliEnvironment

$script:TempPath = Resolve-TSxTempPath -Path $TempPath
$script:LogRootPath = Join-Path -Path $env:TEMP -ChildPath 'Get-TSxWindowsUpdate'
$script:LogFilePath = Join-Path -Path $script:LogRootPath -ChildPath ('{0}.log' -f [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath))

$scriptName = Split-Path -Path $PSCommandPath -Leaf
Start-TSxLog -FilePath $script:LogFilePath -Force:$Force
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('{0} started' -f $scriptName)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Download path: {0}' -f $Path)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Force: {0}' -f $Force.IsPresent)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('UiProgress: {0}' -f $UiProgress.IsPresent)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('NoProgress: {0}' -f $NoProgress.IsPresent)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('UseLegacyTranser: {0}' -f $UseLegacyTranser.IsPresent)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Log root path: {0}' -f $script:LogRootPath)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Log path: {0}' -f $script:LogFilePath)

$tsxExecutionContext = Get-TSxExecutionContext
$isIseHost = $tsxExecutionContext -eq 'ISE'
$isWrapperHost = $tsxExecutionContext -eq 'Wrapper'
$effectiveUiProgress = [bool]($UiProgress -or $isWrapperHost -or ($isIseHost -and -not $NoProgress))
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Host: {0}' -f $host.Name)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('ExecutionContext: {0}' -f $tsxExecutionContext)
Write-TSxLog -LogFilePath $script:LogFilePath -Message ('EffectiveUiProgress: {0}' -f $effectiveUiProgress)

if ($effectiveUiProgress) {
    # Ensure nested Write-Information calls are emitted so UI wrappers can capture them.
    $InformationPreference = 'Continue'
}

if (-not (Test-Path -Path $Path)) {
    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Creating download directory: {0}' -f $Path)
    if ($PSCmdlet.ShouldProcess($Path, 'Create download directory')) {
        $null = New-Item -Path $Path -ItemType Directory -Force
    }
}

$allInputObjects = New-Object System.Collections.Generic.List[object]
$pipelineInputObjects = @($input)
if ($pipelineInputObjects.Count -gt 0) {
    foreach ($pipelineInputObject in $pipelineInputObjects) {
        $allInputObjects.Add($pipelineInputObject)
    }
}
elseif ($PSBoundParameters.ContainsKey('InputObject')) {
    $allInputObjects.Add($InputObject)
}

if ($allInputObjects.Count -eq 0) {
    throw 'No input objects were provided. Pipe objects from Get-TSxWindowsUpdateList.ps1 or pass -InputObject.'
}

foreach ($currentInputObject in $allInputObjects) {
    if (-not $currentInputObject.PSObject.Properties['UpdateId']) {
        throw 'Pipeline object is missing required property: UpdateId.'
    }

    $updateId = [string]$currentInputObject.UpdateId
    if ([string]::IsNullOrWhiteSpace($updateId)) {
        throw 'Pipeline object has an empty UpdateId value.'
    }

    $kb = if ($currentInputObject.PSObject.Properties['KB']) { [string]$currentInputObject.KB } else { $null }
    $architecture = if ($currentInputObject.PSObject.Properties['Architecture'] -and -not [string]::IsNullOrWhiteSpace([string]$currentInputObject.Architecture)) {
        [string]$currentInputObject.Architecture
    }
    else {
        Get-TSxDefaultArchitecture
    }

    if ($architecture -notin @('x64', 'arm64', 'x86')) {
        throw ('Unsupported architecture value "{0}" on pipeline object. Expected x64, arm64 or x86.' -f $architecture)
    }

    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Processing UpdateId {0} (Architecture: {1}, KB: {2})' -f $updateId, $architecture, $kb)

    $downloadFiles = @(Get-TSxCatalogDownloadFiles -UpdateId $updateId)
    if (-not $downloadFiles) {
        throw ('No files returned from catalog for UpdateId {0}.' -f $updateId)
    }

    $selectedFile = Get-TSxPreferredCatalogFile -Files $downloadFiles -KB $kb -Architecture $architecture
    $destinationPath = Join-Path -Path $Path -ChildPath $selectedFile.FileName
    $sourceTitle = if ($currentInputObject.PSObject.Properties['Title']) { [string]$currentInputObject.Title } else { $null }
    $updateDisplayName = if (-not [string]::IsNullOrWhiteSpace($sourceTitle)) { $sourceTitle } else { $selectedFile.FileName }

    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Selected update: {0} (UpdateId: {1})' -f $updateDisplayName, $updateId)
    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Selected file: {0}' -f $selectedFile.FileName)
    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Source URL: {0}' -f $selectedFile.Url)
    Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Destination: {0}' -f $destinationPath)

    if ((Test-Path -Path $destinationPath) -and -not $Force) {
        Write-TSxLog -LogFilePath $script:LogFilePath -Level 'WARN' -Message ('Skipping existing file (use -Force to overwrite): {0}' -f $destinationPath)
        $downloadResult = [pscustomobject]@{
            PSTypeName      = 'TSx.WindowsUpdate.DownloadResult'
            UpdateId        = $updateId
            KB              = $kb
            Architecture    = $architecture
            SourceTitle     = $sourceTitle
            FileName        = $selectedFile.FileName
            Path            = $destinationPath
            Format          = [System.IO.Path]::GetExtension($destinationPath).TrimStart('.').ToUpperInvariant()
            DownloadUrl     = $selectedFile.Url
            DestinationPath = $destinationPath
            LogPath         = $script:LogFilePath
            WasDownloaded   = $false
            WasSkipped      = $true
            WasWhatIf       = $false
            Forced          = $false
        }
        $downloadResult
        continue
    }

    if ((Test-Path -Path $destinationPath) -and $Force) {
        Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Force enabled, removing existing file: {0}' -f $destinationPath)
        if ($PSCmdlet.ShouldProcess($destinationPath, 'Remove existing destination file')) {
            Remove-Item -Path $destinationPath -Force
        }
    }

    $downloadApproved = $PSCmdlet.ShouldProcess($destinationPath, ('Download {0} (UpdateId: {1})' -f $updateDisplayName, $updateId))
    if ($downloadApproved) {
        $emitNativeProgress = (-not $effectiveUiProgress) -and (-not $NoProgress)
        Invoke-TSxFileDownload -Url $selectedFile.Url -DestinationPath $destinationPath -UpdateId $updateId -UpdateName $updateDisplayName -UiProgress:$effectiveUiProgress -EmitNativeProgress:$emitNativeProgress -UseLegacyTranser:$UseLegacyTranser -InformationAction Continue
        Write-TSxLog -LogFilePath $script:LogFilePath -Message ('Download completed: {0}' -f $destinationPath)
    }
    elseif (-not $WhatIfPreference) {
        continue
    }

    $downloadResult = [pscustomobject]@{
        PSTypeName      = 'TSx.WindowsUpdate.DownloadResult'
        UpdateId        = $updateId
        KB              = $kb
        Architecture    = $architecture
        SourceTitle     = $sourceTitle
        FileName        = $selectedFile.FileName
        Path            = $destinationPath
        Format          = [System.IO.Path]::GetExtension($destinationPath).TrimStart('.').ToUpperInvariant()
        DownloadUrl     = $selectedFile.Url
        DestinationPath = $destinationPath
        LogPath         = $script:LogFilePath
        WasDownloaded   = [bool]$downloadApproved
        WasSkipped      = $false
        WasWhatIf       = [bool]($WhatIfPreference -and -not $downloadApproved)
        Forced          = [bool]$Force
    }
    $downloadResult
}
