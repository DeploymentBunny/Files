<#
.SYNOPSIS
    Inventories explicit ASP.NET Framework machineKey values present in IIS application configuration.
.DESCRIPTION
    Reads configuration without changing it or displaying secret key values.
    Explicit keys are identified by SHA-256 fingerprints. Auto-generated
    keys cannot be verified from configuration and are not listed as keys.
    ASP.NET does not record a key-generation timestamp in machineKey configuration.
    Each invocation appends its version, run number and results to a log
    with the same name as this script.
.EXAMPLE
    .\Get-TSxMachinekey.ps1
.EXAMPLE
    Invoke-Command -ComputerName WEB01,WEB02 -ScriptBlock { & 'C:\Tools\Get-TSxMachinekey.ps1' }
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest

function Get-TSxKeyDescription {
    param([AllowNull()][AllowEmptyString()][string]$ConfiguredKey)

    if ($ConfiguredKey -match '^AutoGenerate(?:\s*,\s*(?:IsolateApps|IsolateByAppId))*$') {
        return [pscustomobject]@{
            Mode = 'AutoGenerate'; KeyId = $null; Status = 'Unknown'
            Details = 'AutoGenerate is a setting, not proof that a runtime key exists; its value cannot be verified from configuration.'
        }
    }
    if ([string]::IsNullOrWhiteSpace($ConfiguredKey) -or
        $ConfiguredKey -notmatch '^[0-9a-fA-F]+$' -or $ConfiguredKey.Length % 2 -ne 0) {
        return [pscustomobject]@{
            Mode = 'Unknown'; KeyId = $null; Status = 'Unknown'
            Details = 'The configured key value is missing or not a recognized hexadecimal key.'
        }
    }

    $bytes = [byte[]]::new($ConfiguredKey.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($ConfiguredKey.Substring($i * 2, 2), 16)
    }
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $fingerprint = [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') }
    finally {
        $hash.Dispose()
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
    [pscustomobject]@{
        Mode = 'Explicit'; KeyId = "SHA256:$fingerprint"; Status = 'PresentInConfiguration'
        Details = 'Key material exists in effective configuration; use by a running worker is not verified.'
    }
}

function Get-TSxIisApplications {
    $systemDirectory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
    $assemblyPath = Join-Path $env:windir "$systemDirectory\inetsrv\Microsoft.Web.Administration.dll"
    if (-not (Test-Path -LiteralPath $assemblyPath -PathType Leaf)) {
        throw 'IIS management assembly was not found. Run on a server with IIS management components installed.'
    }
    try { Add-Type -Path $assemblyPath -ErrorAction Stop }
    catch { throw "Cannot load the IIS management assembly ($($_.Exception.GetType().Name))." }

    try { $manager = New-Object Microsoft.Web.Administration.ServerManager -ErrorAction Stop }
    catch { throw "Cannot open IIS configuration ($($_.Exception.GetType().Name)). Run elevated and verify IIS access." }
    try {
        foreach ($site in $manager.Sites) {
            foreach ($application in $site.Applications) {
                $pool = $manager.ApplicationPools[$application.ApplicationPoolName]
                $issue = $null
                $runtime = $null
                $bitness = $null
                if ($null -eq $pool) {
                    $issue = 'The application pool could not be found.'
                }
                else {
                    $runtime = [string]$pool.ManagedRuntimeVersion
                    $bitness = if ([Environment]::Is64BitOperatingSystem -and -not $pool.Enable32BitAppOnWin64) { 64 } else { 32 }
                    $processBitness = if ([Environment]::Is64BitProcess) { 64 } else { 32 }
                    if ($runtime -ne 'v4.0') {
                        $issue = 'Only CLR v4.0 IIS application pools are assessed; this pool requires separate investigation.'
                    }
                    elseif ($bitness -ne $processBitness) {
                        $issue = "Run this inventory in $bitness-bit Windows PowerShell to assess this application pool."
                    }
                }
                [pscustomobject]@{
                    Site = $site.Name; Application = $application.Path; AppPool = $application.ApplicationPoolName
                    Runtime = $runtime; Bitness = $bitness; Issue = $issue
                }
            }
        }
    }
    finally { $manager.Dispose() }
}

function Get-TSxEffectiveMachineKey {
    param([string]$Site, [string]$Application)

    $configuration = [System.Web.Configuration.WebConfigurationManager]::OpenWebConfiguration($Application, $Site)
    $section = $configuration.GetSection('system.web/machineKey')
    if ($null -eq $section) { throw 'The machineKey section is unavailable.' }
    $section
}

function Get-TSxMachineKeyInventory {
    [CmdletBinding()]
    param()

    $applications = @(Get-TSxIisApplications)
    if ($applications.Count -eq 0) {
        Write-Warning 'No IIS applications were found.'
        return
    }
    $autoGenerateCount = 0
    foreach ($application in $applications) {
        $section = $null
        $issue = $application.Issue
        if (-not $issue) {
            try { $section = Get-TSxEffectiveMachineKey -Site $application.Site -Application $application.Application }
            catch {
                $issue = "Cannot read effective ASP.NET configuration ($($_.Exception.GetType().Name)); verify configuration access and protected-section permissions."
            }
        }
        if ($issue) {
            Write-Warning "$($application.Site)$($application.Application): $issue No keys can be verified for this application."
            continue
        }
        $unverified = [System.Collections.Generic.List[string]]::new()
        foreach ($kind in @('Validation', 'Decryption')) {
            $source = $null
            $algorithm = $null
            try {
                $property = if ($kind -eq 'Validation') { 'validationKey' } else { 'decryptionKey' }
                $configuredKey = if ($kind -eq 'Validation') { $section.ValidationKey } else { $section.DecryptionKey }
                $algorithm = if ($kind -eq 'Validation') { [string]$section.Validation } else { [string]$section.Decryption }
                $source = $section.ElementInformation.Properties[$property].Source
                $key = Get-TSxKeyDescription -ConfiguredKey $configuredKey
            }
            catch {
                $unverified.Add("$kind key configuration cannot be read ($($_.Exception.GetType().Name)).")
                continue
            }
            if ($key.Mode -eq 'AutoGenerate') {
                $autoGenerateCount++
                continue
            }
            if ($key.Status -ne 'PresentInConfiguration') {
                $unverified.Add("${kind}: $($key.Details)")
                continue
            }
            [pscustomobject]@{
                ComputerName = $env:COMPUTERNAME; Site = $application.Site; Application = $application.Application
                AppPool = $application.AppPool; Runtime = $application.Runtime; Bitness = $application.Bitness
                KeyType = $kind; Mode = $key.Mode; KeyId = $key.KeyId; Algorithm = $algorithm
                GeneratedAt = $null; GenerationTimeStatus = 'NotRecorded'
                ConfigurationSource = $source; Status = $key.Status; Details = $key.Details
            }
        }
        if ($unverified.Count -gt 0) {
            Write-Warning "$($application.Site)$($application.Application): $($unverified -join ' ') Unverified keys are not listed."
        }
    }
    if ($autoGenerateCount -gt 0) {
        Write-Warning "$autoGenerateCount AutoGenerate settings were found. Generated keys cannot be verified from configuration and are not listed."
    }
}

$scriptVersion = '1.0.0.1'
if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
    throw 'Run this script from a file on the target server so its log can be written beside it.'
}
$scriptName = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
$logPath = Join-Path $PSScriptRoot ($scriptName + '.log')
$pathHash = [Security.Cryptography.SHA256]::Create()
try {
    $pathBytes = [Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($logPath).ToUpperInvariant())
    $lockName = 'Global\TSxMachinekey-' + [BitConverter]::ToString($pathHash.ComputeHash($pathBytes)).Replace('-', '')
}
finally { $pathHash.Dispose() }
$mutex = [Threading.Mutex]::new($false, $lockName)
$lockHeld = $false
try {
    try { $lockHeld = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $lockHeld = $true }
    if (-not $lockHeld) { throw "Another invocation is using the log: $logPath" }

    $runNumber = [long]0
    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        foreach ($line in [IO.File]::ReadLines($logPath)) {
            if ($line -match '^TSX-RUN: ([0-9]+)$') {
                $previousRun = [long]0
                if (-not [long]::TryParse($Matches[1], [ref]$previousRun)) {
                    throw 'The previous run number in the log is invalid.'
                }
                if ($previousRun -gt $runNumber) { $runNumber = $previousRun }
            }
        }
    }
    if ($runNumber -eq [long]::MaxValue) { throw 'The run number in the log has reached its limit.' }
    $runNumber++
    $results = @()
    $writer = [IO.StreamWriter]::new($logPath, $true, [Text.Encoding]::UTF8)
    $writer.AutoFlush = $true
    try {
        $versionMessage = "$scriptName version $scriptVersion+run.$runNumber"
        $writer.WriteLine("Started: $((Get-Date).ToString('o'))")
        $writer.WriteLine($versionMessage)
        $writer.WriteLine("TSX-RUN: $runNumber")
        $writer.WriteLine("Log: $logPath")
        Write-Host $versionMessage
        Write-Host "Log: $logPath"
        Add-Type -AssemblyName System.Web -ErrorAction Stop
        $warnings = @()
        $results = @(Get-TSxMachineKeyInventory -WarningVariable warnings)
        foreach ($warning in $warnings) { $writer.WriteLine("WARNING: $warning") }
        $countMessage = "Explicit keys in configuration: $($results.Count)"
        $writer.WriteLine($countMessage)
        Write-Host $countMessage
        if ($results.Count -gt 0) {
            $writer.WriteLine('Detailed inventory (CSV):')
            foreach ($line in @($results | ConvertTo-Csv -NoTypeInformation)) { $writer.WriteLine($line) }
        }
    }
    catch {
        $message = "Inventory failed ($($_.Exception.GetType().Name)). Verify IIS management components, permissions and configuration."
        $writer.WriteLine("ERROR: $message")
        Write-Host "ERROR: $message"
        throw $message
    }
    finally {
        $writer.Dispose()
    }
    $results
}
finally {
    if ($lockHeld) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
