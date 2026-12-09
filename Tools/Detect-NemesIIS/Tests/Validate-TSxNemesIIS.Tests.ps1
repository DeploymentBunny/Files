BeforeAll {
    Set-StrictMode -Version Latest
    $script:validationPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Validate-TSxNemesIIS.ps1'
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:validationPath, [ref]$null, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    Add-Type -AssemblyName System.Net.Http
}

Describe 'WAF validation script' {
    BeforeEach {
        Mock Write-Host {}
    }

    It 'evaluates saved evidence offline without inferring a WAF verdict from HTTP status' {
        $resultsPath = Join-Path $TestDrive 'requests.csv'
        $evidencePath = Join-Path $TestDrive 'evidence.csv'
        $outputPath = Join-Path $TestDrive 'verified.csv'
        @(
            foreach ($id in @('blocked', 'allowed', 'unnamed', 'missing')) {
                [pscustomobject]@{
                    TestId = $id; Test = 'Probe'; HttpStatus = '403'; Verdict = 'INCONCLUSIVE'
                    Reason = ''; WafRule = ''
                }
            }
        ) | Export-Csv -LiteralPath $resultsPath -NoTypeInformation
        @(
            [pscustomobject]@{ TestId = 'blocked'; Action = 'Block'; Rule = 'ExampleRule' }
            [pscustomobject]@{ TestId = 'allowed'; Action = 'Allow'; Rule = '' }
            [pscustomobject]@{ TestId = 'unnamed'; Action = 'Block'; Rule = '' }
        ) | Export-Csv -LiteralPath $evidencePath -NoTypeInformation
        & $script:validationPath -TargetUrl 'https://example.invalid' -ResultsCsv $resultsPath -EvidenceCsv $evidencePath -OutputCsv $outputPath | Out-Null
        $rows = @(Import-Csv -LiteralPath $outputPath)
        $rows.Verdict | Should -Be @('PASS', 'FAIL', 'INCONCLUSIVE', 'INCONCLUSIVE')
        $rows[0].WafRule | Should -Be 'ExampleRule'
        $rows[3].Reason | Should -Be 'No conclusive WAF evidence'
    }

    It 'rejects invalid input before sending requests' {
        { & $script:validationPath -TargetUrl 'ftp://example.invalid' } | Should -Throw '*absolute HTTP or HTTPS*'
        { & $script:validationPath -TargetUrl '/relative' } | Should -Throw '*absolute HTTP or HTTPS*'
        { & $script:validationPath -TargetUrl 'https://example.invalid/?query=1' } | Should -Throw '*query or fragment*'
        { & $script:validationPath -TargetUrl 'https://example.invalid' -TimeoutSeconds 0 } | Should -Throw '*TimeoutSeconds*'
    }

    It 'runs all three probes and saves explicit failures when a local endpoint does not complete TLS' {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $port = $listener.LocalEndpoint.Port
            $outputPath = Join-Path $TestDrive 'timeouts.csv'
            & $script:validationPath -TargetUrl "https://127.0.0.1:$port" -TimeoutSeconds 1 -DelayMilliseconds 200 -OutputCsv $outputPath | Out-Null
            $rows = @(Import-Csv -LiteralPath $outputPath)
            $rows.Count | Should -Be 3
            @($rows.TestId | Select-Object -Unique).Count | Should -Be 3
            foreach ($row in $rows) {
                $row.Verdict | Should -Be 'INCONCLUSIVE'
                $row.Error | Should -Not -BeNullOrEmpty
                $row.Reason | Should -Match 'Transport error'
                $row.HttpStatus | Should -BeNullOrEmpty
            }
        }
        finally { $listener.Stop() }
    }

    It 'accepts localhost HTTP and records all three responses without calling HTTP 403 a WAF block' {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::IPv6Loopback, 0)
        $listener.Start()
        $server = [powershell]::Create()
        try {
            $port = $listener.LocalEndpoint.Port
            [void]$server.AddScript({
                param($listener)
                $ErrorActionPreference = 'Stop'
                for ($i = 0; $i -lt 3; $i++) {
                    $client = $listener.AcceptTcpClient()
                    try {
                        $stream = $client.GetStream()
                        $reader = [IO.StreamReader]::new($stream)
                        while ($line = $reader.ReadLine()) { $line }
                        $response = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 403 Forbidden`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
                        $stream.Write($response, 0, $response.Length)
                        $stream.Flush()
                    } finally { $client.Dispose() }
                }
            }).AddArgument($listener)
            $pending = $server.BeginInvoke()
            $outputPath = Join-Path $TestDrive 'http.csv'
            & $script:validationPath -TargetUrl "http://localhost:$port" -TimeoutSeconds 2 -DelayMilliseconds 200 -OutputCsv $outputPath | Out-Null
            $listener.Stop()
            $requests = @($server.EndInvoke($pending))
            $rows = @(Import-Csv -LiteralPath $outputPath)
            $rows.Count | Should -Be 3
            foreach ($row in $rows) {
                $row.HttpStatus | Should -Be '403' -Because "transport error: $($row.Error); server errors: $($server.Streams.Error -join '; '); requests: $($requests -join '; ')"
                $row.Verdict | Should -Be 'INCONCLUSIVE'
                $row.Error | Should -BeNullOrEmpty
                $requests | Should -Contain "X-WAF-Validation-ID: $($row.TestId)"
            }
            @($requests | Where-Object { $_ -like 'GET *' }).Count | Should -Be 3
        } finally {
            $listener.Stop()
            $server.Dispose()
        }
    }
}
