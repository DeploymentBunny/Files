<#
.SYNOPSIS
    Reads IIS W3C logs into PowerShell objects.
.DESCRIPTION
    Reads files or directories recursively. Each object contains the fields from
    the applicable W3C #Fields header, ReportSource and Indicators.
    The request detection rules are included so this script can run independently.
    By default, only suspicious requests are returned.
    For suspicious requests, literal Exec/Run arguments are extracted when
    possible, along with text referring to HttpContext.Current.Response.
    These excerpts do not prove that any code was executed.
.PARAMETER Path
    One or more IIS log files or directories. Directories are searched for *.log.
.PARAMETER SuspiciousOnly
    Explicitly select the default suspicious-request filter.
    Unlike the detector, this script does not apply a date or file creation cutoff.
.PARAMETER AllRows
    Return all IIS log rows without applying the suspicious-request filter.
.EXAMPLE
    .\Find-TSxSuspiciousIISRequest.ps1 -Path C:\inetpub\logs\LogFiles |
        Out-GridView -PassThru | Select-Object -ExpandProperty 'c-ip'
.EXAMPLE
    .\Find-TSxSuspiciousIISRequest.ps1 -Path C:\logs\u_ex261209.log -AllRows
#>
[CmdletBinding(DefaultParameterSetName = 'Suspicious')]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string[]]$Path,
    [Parameter(ParameterSetName = 'Suspicious')]
    [switch]$SuspiciousOnly,
    [Parameter(ParameterSetName = 'All')]
    [switch]$AllRows
)

Set-StrictMode -Version Latest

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

function Get-TSxRequestedCommands {
    param([string[]]$RequestParts)

    $commands = [System.Collections.Generic.List[string]]::new()
    $found = $false
    $unsupported = $false
    foreach ($part in $RequestParts) {
        if (-not $part -or $part -eq '-') { continue }
        $text = ConvertFrom-TSxRequestEncoding $part
        foreach ($call in [regex]::Matches($text, '(?i)\.(?:Exec|Run)\s*\(')) {
            $found = $true
            $position = $call.Index + $call.Length
            $value = [System.Text.StringBuilder]::new()
            $complete = $false
            while ($position -lt $text.Length) {
                while ($position -lt $text.Length -and [char]::IsWhiteSpace($text[$position])) { $position++ }
                if ($position -ge $text.Length) { break }
                $opening = [int]$text[$position]
                if ($opening -eq 0x22 -or $opening -eq 0x201c) {
                    $closing = if ($opening -eq 0x201c) { 0x201d } else { 0x22 }
                    $position++
                    $closed = $false
                    while ($position -lt $text.Length) {
                        if ([int]$text[$position] -eq $closing) {
                            if ($position + 1 -lt $text.Length -and [int]$text[$position + 1] -eq $closing) {
                                [void]$value.Append($text[$position])
                                $position += 2
                                continue
                            }
                            $position++
                            $closed = $true
                            break
                        }
                        [void]$value.Append($text[$position])
                        $position++
                    }
                    if (-not $closed) { break }
                }
                else {
                    $character = [regex]::Match($text.Substring($position), '^(?i:(ChrW?))\s*\(\s*(\d{1,5})\s*\)')
                    if (-not $character.Success) { break }
                    $code = [int]$character.Groups[2].Value
                    if ($code -gt 65535 -or ($code -ge 0xd800 -and $code -le 0xdfff) -or
                        ($character.Groups[1].Value -ieq 'Chr' -and $code -gt 127)) { break }
                    [void]$value.Append([char]$code)
                    $position += $character.Length
                }
                while ($position -lt $text.Length -and [char]::IsWhiteSpace($text[$position])) { $position++ }
                if ($position -ge $text.Length) { break }
                if ($text[$position] -eq '&') { $position++; continue }
                if ($text[$position] -eq ')' -or $text[$position] -eq ',') { $complete = $true }
                break
            }
            if ($complete) { $commands.Add($value.ToString()) }
            else { $unsupported = $true }
        }
    }
    $status = if ($unsupported -and $commands.Count -gt 0) { 'Partial' }
              elseif ($unsupported) { 'Unsupported' }
              elseif ($found) { 'Extracted' }
              else { 'NotFound' }
    [pscustomobject]@{ Status = $status; Commands = $commands.ToArray() }
}

function Get-TSxHttpResponseEvidence {
    param([string[]]$RequestParts)

    $aliases = @{}
    $response = '(?i)(?<![a-z0-9_])(?:system\.web\.)?httpcontext\s*\.\s*current\s*\.\s*response\b'
    $assignment = '(?i)^\s*(?:(?:dim|set)\s+)?(?<name>[a-z_]\w*)\s*='
    $responseAssignment = '(?i)^\s*(?:(?:dim|set)\s+)?(?<name>[a-z_]\w*)\s*=\s*(?:system\.web\.)?httpcontext\s*\.\s*current\s*\.\s*response\s*(?=$|[:;])'
    foreach ($part in $RequestParts) {
        if (-not $part -or $part -eq '-') { continue }
        $decoded = ConvertFrom-TSxRequestEncoding $part
        foreach ($line in $decoded -split '[\r\n\u2028\u2029]+') {
            $text = $line.Trim()
            $aliasMatch = [regex]::Match($text, $responseAssignment)
            if ($aliasMatch.Success) {
                $aliases[$aliasMatch.Groups['name'].Value] = $true
            }
            else {
                $otherAssignment = [regex]::Match($text, $assignment)
                if ($otherAssignment.Success) { $aliases.Remove($otherAssignment.Groups['name'].Value) }
            }
            $isResponse = $text -match $response
            if (-not $isResponse) {
                foreach ($name in $aliases.Keys) {
                    if ($text -match "(?i)(?<![a-z0-9_.])$([regex]::Escape($name))\s*\.\s*[a-z_]\w*") {
                        $isResponse = $true
                        break
                    }
                }
            }
            if ($isResponse) { $text }
        }
    }
}

$seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($inputPath in $Path) {
    $item = Get-Item -LiteralPath $inputPath -ErrorAction Stop
    $files = @(if ($item.PSIsContainer) {
            Get-ChildItem -LiteralPath $item.FullName -Filter '*.log' -File -Recurse -ErrorAction Stop
        } else { $item })
    if ($files.Count -eq 0) { Write-Warning "No IIS .log files found in $inputPath." }

    foreach ($file in $files) {
        if (-not $seen.Add($file.FullName)) { continue }
        $stream = [System.IO.FileStream]::new(
            $file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        $reader = $null
        try {
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8, $true)
            $fields = @()
            $lineNumber = 0
            while ($null -ne ($line = $reader.ReadLine())) {
                $lineNumber++
                if ($line -match '^#Fields:\s*(.*)$') {
                    $header = $Matches[1].Trim()
                    if (-not $header) { throw "Empty #Fields header in $($file.FullName), line $lineNumber." }
                    $fields = @($header -split '\s+')
                    $seenFields = @{}
                    foreach ($field in $fields) {
                        if ($field -in 'ReportSource', 'Indicators', 'RequestedCommands', 'CommandExtraction', 'HttpResponseEvidence' -or $seenFields.ContainsKey($field)) {
                            throw "Duplicate or reserved IIS field '$field' in $($file.FullName), line $lineNumber."
                        }
                        $seenFields[$field] = $true
                    }
                    if (-not $AllRows -and $fields -notcontains 'cs-uri-stem') {
                        throw "Missing cs-uri-stem in $($file.FullName), line $lineNumber; requests cannot be checked."
                    }
                    continue
                }
                if (-not $line -or $line.StartsWith('#')) { continue }
                if ($fields.Count -eq 0) { throw "Missing #Fields header before $($file.FullName), line $lineNumber." }
                $values = @($line -split ' ')
                if ($values.Count -ne $fields.Count) {
                    throw "Field count does not match value count in $($file.FullName), line $lineNumber."
                }
                $record = [ordered]@{ ReportSource = "$($file.FullName), line $lineNumber"; Indicators = '' }
                for ($i = 0; $i -lt $fields.Count; $i++) { $record[$fields[$i]] = $values[$i] }
                if (-not $AllRows) {
                    $stem = $record['cs-uri-stem']
                    $query = $record['cs-uri-query']
                    $indicators = @(
                        if (Test-TSxShellRequest -Request "$stem $query") { 'Command or process reference' }
                        if (Test-TSxNemesIISRequest -Request "${stem}?$query") { 'CVE-2026-142748 exploit pattern' }
                    )
                    if ($indicators.Count -eq 0) { continue }
                    $record['Indicators'] = $indicators -join '; '
                    $extraction = Get-TSxRequestedCommands -RequestParts @($stem, $query)
                    $record['RequestedCommands'] = $extraction.Commands
                    $record['CommandExtraction'] = $extraction.Status
                    $record['HttpResponseEvidence'] = @(Get-TSxHttpResponseEvidence -RequestParts @($stem, $query))
                }
                [pscustomobject]$record
            }
            if ($fields.Count -eq 0) { Write-Warning "No W3C #Fields header found in $($file.FullName)." }
        }
        finally {
            if ($reader) { $reader.Dispose() } else { $stream.Dispose() }
        }
    }
}
