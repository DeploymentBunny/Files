<#
.SYNOPSIS
    Summarizes an exported Detect-TSxNemesIIS CSV report.
.DESCRIPTION
    Returns one object per summary row with server status, findings, coverage
    gaps, warnings and all evidence. This does not assess whether a server is
    compromised or safe. CSV evidence may contain sensitive information.
.PARAMETER Path
    Path to the detection CSV. Defaults to the local computer's CSV beside this script,
    or the legacy Detect-TSxNemesIIS.csv if the local computer's CSV does not exist.
.PARAMETER Delimiter
    CSV delimiter. Comma, semicolon and tab are detected when omitted.
.PARAMETER IisLogRows
    Return CSV rows containing suspicious IIS requests.
.PARAMETER IisLogObject
    Parse suspicious IIS requests into objects with W3C fields, indicators,
    command candidates and HTTP response evidence. Requires field headers in
    the report; use -IisLogRows to inspect older reports without them.
.EXAMPLE
    $report = .\Invoke-TSxParseNemesIIS.ps1
    $report | Format-Table Server, Result, Coverage, PendingReboot
    $report[0].Findings | Format-List
.EXAMPLE
    .\Invoke-TSxParseNemesIIS.ps1 -IisLogObject |
        Out-GridView -PassThru | Select-Object -ExpandProperty 'c-ip'
#>
[CmdletBinding(DefaultParameterSetName = 'Summary')]
param(
    [string]$Path = $(
        $localReport = Join-Path $PSScriptRoot "$env:COMPUTERNAME-Detect-TSxNemesIIS.csv"
        $legacyReport = Join-Path $PSScriptRoot 'Detect-TSxNemesIIS.csv'
        if (-not (Test-Path -LiteralPath $localReport -PathType Leaf) -and (Test-Path -LiteralPath $legacyReport -PathType Leaf)) { $legacyReport }
        else { $localReport }
    ),
    [char]$Delimiter,
    [Parameter(ParameterSetName = 'Rows')]
    [switch]$IisLogRows,
    [Parameter(Mandatory, ParameterSetName = 'Objects')]
    [switch]$IisLogObject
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

if (-not $PSBoundParameters.ContainsKey('Delimiter')) {
    $header = Get-Content -LiteralPath $Path -Encoding UTF8 -TotalCount 1 -ErrorAction Stop
    if ($header -notmatch '^"?(?:Server|Timestamp)"?(?<delimiter>[,;\t])"?(?:Result|Event)"?') {
        throw 'Cannot detect CSV delimiter from the report columns. Specify -Delimiter.'
    }
    $Delimiter = $Matches.delimiter[0]
}

$rows = @(Import-Csv -LiteralPath $Path -Delimiter $Delimiter -Encoding UTF8 -WarningAction SilentlyContinue -ErrorAction Stop)
if ($rows.Count -eq 0) { throw 'The CSV report contains no data rows.' }
if ($rows[0].PSObject.Properties['Timestamp'] -and $rows[0].PSObject.Properties['Verbose']) {
    $rows = @(foreach ($row in $rows) {
        try { $legacy = ConvertFrom-Json -InputObject $row.Verbose -ErrorAction Stop }
        catch { throw "Cannot parse report metadata in Verbose: $($_.Exception.Message)" }
        if (-not $legacy -or -not $legacy.PSObject.Properties['Server'] -or -not $legacy.PSObject.Properties['Type']) {
            throw 'The report metadata in Verbose is missing Server or Type.'
        }
        $legacy
    })
}
$requiredColumns = @('Server', 'Result', 'Update', 'Shell', 'IISVersion', 'IISService',
    'AspNetFramework', 'PendingReboot', 'Coverage', 'Type', 'Time', 'Item', 'Source', 'Details', 'Action')
foreach ($column in $requiredColumns) {
    if (-not $rows[0].PSObject.Properties[$column]) { throw "Missing CSV column: $column" }
}

$entries = [System.Collections.Generic.List[object]]::new()
for ($i = 0; $i -lt $rows.Count; $i++) {
    $row = $rows[$i]
    if ([string]::IsNullOrWhiteSpace($row.Server) -or [string]::IsNullOrWhiteSpace($row.Type)) {
        throw "CSV row $($i + 2) is missing Server or Type."
    }
    $type = $row.Type
    $partCount = 1
    if ($type -match '^(?<type>.+) \(part (?<part>\d+) of (?<total>\d+)\)$') {
        if ([int]$Matches.part -ne 1 -or [int]$Matches.total -lt 2) {
            throw "Unexpected evidence part at CSV row $($i + 2)."
        }
        $type = $Matches.type
        $partCount = [int]$Matches.total
    }
    $details = [System.Collections.Generic.List[string]]::new()
    $partRows = [System.Collections.Generic.List[object]]::new()
    $details.Add($row.Details)
    $partRows.Add($row)
    for ($part = 2; $part -le $partCount; $part++) {
        $i++
        if ($i -ge $rows.Count) { throw "Missing part $part of $partCount for $type on $($row.Server)." }
        $next = $rows[$i]
        if ($next.Type -ne "$type (part $part of $partCount)" -or
            $next.Server -ne $row.Server -or $next.Time -ne $row.Time -or
            $next.Item -ne $row.Item -or $next.Source -ne $row.Source) {
            throw "Invalid evidence continuation at CSV row $($i + 2)."
        }
        $details.Add($next.Details)
        $partRows.Add($next)
    }
    $entries.Add([pscustomobject]@{
        Row = $row
        Type = $type
        Time = $row.Time
        Item = $row.Item
        Source = $row.Source
        DetailsParts = $details.ToArray()
        PartRows = $partRows.ToArray()
    })
}

$findingTypes = @('IIS process chain', 'Running IIS process chain', 'Suspicious IIS request',
    'Suspicious HTTPERR request', 'Account created', 'Scheduled task created', 'ServiceInstalled',
    'IISConfigModified', 'IISModuleModified', 'WebRootModified')
$reports = [System.Collections.Generic.List[object]]::new()
$current = $null
foreach ($entry in $entries) {
    if ($entry.Type -eq 'Summary') {
        if ($current) { $reports.Add($current) }
        $current = [pscustomobject]@{
            Summary = $entry
            Evidence = [System.Collections.Generic.List[object]]::new()
        }
    }
    else {
        if (-not $current -or $entry.Row.Server -ne $current.Summary.Row.Server) {
            throw "Evidence for $($entry.Row.Server) does not follow its summary row."
        }
        $current.Evidence.Add($entry)
    }
}
if ($current) { $reports.Add($current) }
if ($reports.Count -eq 0) { throw 'The CSV report contains no summary rows.' }

if ($IisLogRows) {
    $rows | Where-Object { $_.Type -match '^Suspicious IIS request(?: \(part \d+ of \d+\))?$' }
    return
}

if ($IisLogObject) {
    $parsed = [System.Collections.Generic.List[object]]::new()
    $allFields = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries | Where-Object Type -eq 'Suspicious IIS request') {
        $row = $entry.Row
        $fieldHeader = if ($row.PSObject.Properties['IisFields']) { $row.IisFields } else { '' }
        if (-not $fieldHeader) {
            throw "Missing IIS fields in report for $($row.Server): $($row.Source). Use -IisLogRows to inspect the raw report rows."
        }
        if ($fieldHeader -notmatch '^#Fields:\s+(.+)$') { throw "Invalid IIS fields for $($row.Server): $($row.Source)" }
        $fields = @($Matches[1] -split '\s+')
        $seen = @{}
        foreach ($field in $fields) {
            if ($field -isnot [string] -or $field -notmatch '^\S+$' -or
                $field -in 'ReportServer', 'ReportSource', 'Indicators', 'RequestedCommands', 'CommandExtraction', 'HttpResponseEvidence', 'RequestAnalysisMissingFields' -or
                $seen.ContainsKey($field)) {
                throw "Invalid or duplicate IIS field '$field' for $($row.Server): $($row.Source)"
            }
            $seen[$field] = $true
            if (-not $allFields.Contains($field)) { $allFields.Add($field, $null) }
        }
        $parts = foreach ($part in $entry.PartRows) {
            if ($fieldHeader -and $part.IisFields -ne $fieldHeader) {
                throw "Inconsistent IIS fields in continuation for $($row.Server): $($row.Source)"
            }
            $text = $part.Details
            $escaped = if ($part.PSObject.Properties['IisDetailsEscaped']) { $part.IisDetailsEscaped } else { '' }
            if ($escaped -eq 'True') {
                if ($text -notmatch "^'[\s]*[=+\-@]") { throw "Invalid IIS details escape marker for $($row.Server): $($row.Source)" }
                $text.Substring(1)
            }
            elseif ($escaped -eq 'False') { $text }
            elseif (-not $escaped -and $text -notmatch "^'[\s]*[=+\-@]") { $text }
            else { throw "Ambiguous IIS details escaping for $($row.Server): $($row.Source); use the original IIS log." }
        }
        $values = @(($parts -join '') -split ' ')
        if ($fields.Count -ne $values.Count) {
            throw "IIS field count ($($fields.Count)) does not match value count ($($values.Count)) for $($row.Server): $($row.Source)"
        }
        $record = [ordered]@{ ReportServer = $row.Server; ReportSource = $row.Source }
        for ($i = 0; $i -lt $fields.Count; $i++) { $record[$fields[$i]] = $values[$i] }
        if ($row.Item -match '^Client: [^;]*; HTTP: [^;]*; indicators: (?<indicators>.*)$') {
            $record['Indicators'] = $Matches.indicators
        }
        else {
            Write-Warning "Cannot extract Indicators from IIS request on $($row.Server): $($row.Source)"
            $record['Indicators'] = $null
        }
        $missing = @('cs-uri-stem', 'cs-uri-query' | Where-Object { -not $record.Contains($_) })
        $record['RequestAnalysisMissingFields'] = $missing
        if ($missing.Count -eq 2) {
            $record['RequestedCommands'] = @()
            $record['CommandExtraction'] = 'Unavailable'
            $record['HttpResponseEvidence'] = @()
        }
        else {
            $requestParts = @($record['cs-uri-stem'], $record['cs-uri-query'])
            $extraction = Get-TSxRequestedCommands -RequestParts $requestParts
            $record['RequestedCommands'] = $extraction.Commands
            $record['CommandExtraction'] = $extraction.Status
            $record['HttpResponseEvidence'] = @(Get-TSxHttpResponseEvidence -RequestParts $requestParts)
        }
        $parsed.Add($record)
    }
    foreach ($record in $parsed) {
        $result = [ordered]@{
            ReportServer = $record.ReportServer; ReportSource = $record.ReportSource
            Indicators = $record.Indicators; RequestedCommands = $record.RequestedCommands
            CommandExtraction = $record.CommandExtraction; HttpResponseEvidence = $record.HttpResponseEvidence
            RequestAnalysisMissingFields = $record.RequestAnalysisMissingFields
        }
        foreach ($field in $allFields.Keys) {
            $result[$field] = if ($record.Contains($field)) { $record[$field] } else { $null }
        }
        [pscustomobject]$result
    }
    return
}

foreach ($report in $reports) {
    $row = $report.Summary.Row
    $evidence = @($report.Evidence | ForEach-Object {
        [pscustomobject]@{
            Type = $_.Type; Time = $_.Time; Item = $_.Item; Source = $_.Source
            DetailsParts = $_.DetailsParts
        }
    })
    $findings = @($evidence | Where-Object { $_.Type -in $findingTypes })
    [pscustomobject]@{
        Server = $row.Server
        Result = $row.Result
        Update = $row.Update
        Shell = $row.Shell
        IISVersion = $row.IISVersion
        IISService = $row.IISService
        AspNetFramework = $row.AspNetFramework
        PendingReboot = $row.PendingReboot
        Coverage = $row.Coverage
        CheckedAt = $row.Time
        SummaryDetailsParts = $report.Summary.DetailsParts
        Action = $row.Action
        FindingCounts = @($findings | Group-Object Type | ForEach-Object {
            [pscustomobject]@{ Type = $_.Name; Count = $_.Count }
        })
        Findings = $findings
        CoverageGaps = @($evidence | Where-Object { $_.Type -in 'Coverage gap', 'Coverage limitation' })
        Warnings = @($evidence | Where-Object { $_.Type -in 'Warning', 'Event parse error' })
        Evidence = $evidence
    }
}