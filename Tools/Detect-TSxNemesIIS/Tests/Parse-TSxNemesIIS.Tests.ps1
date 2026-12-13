BeforeAll {
    $script:parserPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Invoke-TSxParseNemesIIS.ps1'

    function New-ParserReportRow {
        param(
            [string]$Server, [string]$Type, [string]$Details = '',
            [string]$IisFields = '', [string]$IisDetailsEscaped = '',
            [string]$Source = 'C:\iis.log, line 1',
            [string]$Item = 'Client: 192.0.2.1; HTTP: 200; indicators: Command or process reference; CVE-2026-142748 exploit pattern'
        )
        [pscustomobject]@{
            Server = $Server; Result = ''; Update = ''; Shell = ''; IISVersion = ''; IISService = ''
            AspNetFramework = ''; PendingReboot = ''; Coverage = ''; Type = $Type
            Time = ''; Item = $Item; Source = $Source; Details = $Details; Action = ''
            IisFields = $IisFields; IisDetailsEscaped = $IisDetailsEscaped
        }
    }
}

Describe 'NemesIIS IIS request objects' {
    It 'reads the local computer report by default' {
        $parser = Join-Path $TestDrive 'Invoke-TSxParseNemesIIS.ps1'
        Copy-Item -LiteralPath $script:parserPath -Destination $parser
        $path = Join-Path $TestDrive "$env:COMPUTERNAME-Detect-TSxNemesIIS.csv"
        @(New-ParserReportRow $env:COMPUTERNAME 'Summary') | Export-Csv -LiteralPath $path -NoTypeInformation
        $result = @(& $parser)
        $result.Count | Should -Be 1
        $result[0].Server | Should -Be $env:COMPUTERNAME
    }

    It 'reads the legacy default report when no local computer report exists' {
        $directory = Join-Path $TestDrive 'legacy-default'
        New-Item -ItemType Directory -Path $directory | Out-Null
        $parser = Join-Path $directory 'Invoke-TSxParseNemesIIS.ps1'
        Copy-Item -LiteralPath $script:parserPath -Destination $parser
        @(New-ParserReportRow 'LEGACY' 'Summary') | Export-Csv -LiteralPath (Join-Path $directory 'Detect-TSxNemesIIS.csv') -NoTypeInformation
        $result = @(& $parser)
        $result.Count | Should -Be 1
        $result[0].Server | Should -Be 'LEGACY'
    }

    It 'parses per-request headers, reassembles parts and retains all distinct fields' {
        $path = Join-Path $TestDrive 'iis.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '2026-12-09 192.0.2.1 /cmd.exe' '#Fields: date c-ip cs-uri-stem' 'False'
            New-ParserReportRow 'WEB1' 'Suspicious HTTPERR request' 'excluded'
            New-ParserReportRow 'WEB2' 'Summary'
            New-ParserReportRow 'WEB2' 'Suspicious IIS request (part 1 of 2)' "'- 2001:db8::1 /cmd" '#Fields: date c-ip cs-uri-stem sc-status' 'True'
            New-ParserReportRow 'WEB2' 'Suspicious IIS request (part 2 of 2)' "'=test 200" '#Fields: date c-ip cs-uri-stem sc-status' 'True'
        ) | Export-Csv -LiteralPath $path -Delimiter ';' -NoTypeInformation

        $objects = @(& $script:parserPath -Path $path -IisLogObject)
        $objects.Count | Should -Be 2
        $objects[0].ReportServer | Should -Be 'WEB1'
        $objects[0].'c-ip' | Should -Be '192.0.2.1'
        $objects[0].'sc-status' | Should -BeNullOrEmpty
        $objects[1].date | Should -Be '-'
        $objects[1].'c-ip' | Should -Be '2001:db8::1'
        $objects[1].'cs-uri-stem' | Should -Be '/cmd=test'
        $objects[1].'sc-status' | Should -Be '200'
        $objects[1].ReportSource | Should -Be 'C:\iis.log, line 1'
        @(& $script:parserPath -Path $path -IisLogRows).Count | Should -Be 3
    }

    It 'rejects older reports without field headers while retaining raw rows' {
        $path = Join-Path $TestDrive 'old.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 200' -Source 'C:\iis.log, line 1'
        ) | Select-Object * -ExcludeProperty IisFields,IisDetailsEscaped |
            Export-Csv -LiteralPath $path -NoTypeInformation
        { & $script:parserPath -Path $path -IisLogObject } | Should -Throw '*Missing IIS fields in report*IisLogRows*'
        $rows = @(& $script:parserPath -Path $path -IisLogRows)
        $rows.Count | Should -Be 1
        $rows[0].Details | Should -Be '192.0.2.1 200'
    }

    It 'rejects missing headers, incorrect counts and ambiguous old escaping' {
        $path = Join-Path $TestDrive 'invalid.csv'
        @(New-ParserReportRow 'WEB1' 'Summary'; New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 200') |
            Export-Csv -LiteralPath $path -NoTypeInformation
        { & $script:parserPath -Path $path -IisLogObject } | Should -Throw '*Missing IIS fields*'
        @(New-ParserReportRow 'WEB1' 'Summary'; New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 200' '#Fields: c-ip') |
            Export-Csv -LiteralPath $path -NoTypeInformation
        { & $script:parserPath -Path $path -IisLogObject } |
            Should -Throw '*field count*'

        @(New-ParserReportRow 'WEB1' 'Summary'; New-ParserReportRow 'WEB1' 'Suspicious IIS request' "'- 200" '#Fields: c-ip sc-status') |
            Export-Csv -LiteralPath $path -NoTypeInformation
        { & $script:parserPath -Path $path -IisLogObject } |
            Should -Throw '*Ambiguous IIS details escaping*'
    }

    It 'preserves an actual leading apostrophe when the new report marks it unescaped' {
        $path = Join-Path $TestDrive 'apostrophe.csv'
        @(New-ParserReportRow 'WEB1' 'Summary'; New-ParserReportRow 'WEB1' 'Suspicious IIS request' "'- 200" '#Fields: c-ip sc-status' 'False') |
            Export-Csv -LiteralPath $path -NoTypeInformation
        $object = & $script:parserPath -Path $path -IisLogObject
        $object.'c-ip' | Should -Be "'-"
    }

    It 'provides the same request analysis as the direct IIS log reader' {
        $path = Join-Path $TestDrive 'analysis.csv'
        $log = Join-Path $TestDrive 'analysis.log'
        $separator = [char]0x2028
        $quote = [char]0x201d
        $part1 = "192.0.2.1 /:${quote},1)${separator}Dim+r=HttpContext.Current.Response${separator}r.Write(CreateObject(%22WScript.Shell%22).Exec(%22cmd.exe+/c+whoami%22))${separator}r."
        $part2 = 'End -'
        $header = '#Fields: c-ip cs-uri-stem cs-uri-query'
        @($header, ($part1 + $part2)) | Set-Content -LiteralPath $log -Encoding UTF8
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request (part 1 of 2)' $part1 $header 'False' "$log, line 2"
            New-ParserReportRow 'WEB1' 'Suspicious IIS request (part 2 of 2)' $part2 $header 'False' "$log, line 2"
        ) | Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8

        $fromCsv = & $script:parserPath -Path $path -IisLogObject
        $directParser = Join-Path (Split-Path $PSScriptRoot -Parent) 'Find-TSxSuspiciousIISRequest.ps1'
        $direct = & $directParser -Path $log
        $fromCsv.ReportServer | Should -Be 'WEB1'
        $fromCsv.ReportSource | Should -Be $direct.ReportSource
        $fromCsv.Indicators | Should -Be $direct.Indicators
        $fromCsv.CommandExtraction | Should -Be 'Extracted'
        $fromCsv.RequestedCommands | Should -Be @('cmd.exe /c whoami')
        $fromCsv.HttpResponseEvidence | Should -Be $direct.HttpResponseEvidence
        $fromCsv.RequestAnalysisMissingFields.Count | Should -Be 0
    }

    It 'warns when indicators cannot be read from the exported item' {
        $path = Join-Path $TestDrive 'unknown-item.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 /cmd.exe' '#Fields: c-ip cs-uri-stem' 'False' -Item 'unexpected'
        ) | Export-Csv -LiteralPath $path -NoTypeInformation
        $warnings = @()
        $result = & $script:parserPath -Path $path -IisLogObject -WarningVariable warnings -WarningAction SilentlyContinue
        $result.Indicators | Should -BeNullOrEmpty
        $warnings | Should -Match 'Cannot extract Indicators'
        $result.RequestAnalysisMissingFields | Should -Be @('cs-uri-query')
    }

    It 'analyzes available URL fields and reports missing ones' {
        $path = Join-Path $TestDrive 'partial-fields.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 .Exec(%22cmd.exe%22)' '#Fields: c-ip cs-uri-query' 'False'
        ) | Export-Csv -LiteralPath $path -NoTypeInformation
        $result = & $script:parserPath -Path $path -IisLogObject
        $result.RequestedCommands | Should -Be @('cmd.exe')
        $result.RequestAnalysisMissingFields | Should -Be @('cs-uri-stem')
    }

    It 'rejects IIS fields that conflict with analysis properties' {
        $path = Join-Path $TestDrive 'conflicting-fields.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 value' '#Fields: c-ip Indicators' 'False'
        ) | Export-Csv -LiteralPath $path -NoTypeInformation
        { & $script:parserPath -Path $path -IisLogObject } | Should -Throw '*Invalid or duplicate IIS field*'
    }

    It 'analyzes a report when the parser is copied without the direct log reader' {
        $folder = Join-Path $TestDrive 'standalone'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $standalone = Join-Path $folder 'Invoke-TSxParseNemesIIS.ps1'
        Copy-Item -LiteralPath $script:parserPath -Destination $standalone
        $path = Join-Path $folder 'report.csv'
        @(
            New-ParserReportRow 'WEB1' 'Summary'
            New-ParserReportRow 'WEB1' 'Suspicious IIS request' '192.0.2.1 .Exec(%22cmd.exe%22)' '#Fields: c-ip cs-uri-query' 'False'
        ) | Export-Csv -LiteralPath $path -NoTypeInformation
        $result = & $standalone -Path $path -IisLogObject
        $result.RequestedCommands | Should -Be @('cmd.exe')
    }

    It 'keeps standalone request analysis consistent with the direct log reader' {
        $finder = Join-Path (Split-Path $PSScriptRoot -Parent) 'Find-TSxSuspiciousIISRequest.ps1'
        $tokens = $null
        $errors = $null
        $parserAst = [System.Management.Automation.Language.Parser]::ParseFile($script:parserPath, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $finderAst = [System.Management.Automation.Language.Parser]::ParseFile($finder, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        foreach ($name in @('ConvertFrom-TSxRequestEncoding', 'Get-TSxRequestedCommands', 'Get-TSxHttpResponseEvidence')) {
            $parserFunctions = @($parserAst.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                    }, $false))
            $finderFunctions = @($finderAst.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                    }, $false))
            $parserFunctions.Count | Should -Be 1
            $finderFunctions.Count | Should -Be 1
            $parserFunctions[0].Body.Extent.Text.Replace("`r`n", "`n") |
                Should -BeExactly $finderFunctions[0].Body.Extent.Text.Replace("`r`n", "`n")
        }
    }
}
