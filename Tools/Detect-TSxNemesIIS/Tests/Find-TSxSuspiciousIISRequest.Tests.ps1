BeforeAll {
    $script:parser = Join-Path (Split-Path $PSScriptRoot -Parent) 'Find-TSxSuspiciousIISRequest.ps1'
}

Describe 'Direct IIS W3C log parsing' {
    It 'reads all rows using each header, preserving Unicode and the source' {
        $path = Join-Path $TestDrive 'requests.log'
        $payload = "/path/$([char]0x201d),1)$([char]0x2028)next"
        @(
            '#Software: Microsoft Internet Information Services'
            '#Fields: date c-ip cs-uri-stem'
            "2025-01-01 192.0.2.1 $payload"
            '#Fields: cs-uri-stem c-ip sc-status'
            '/index.html 2001:db8::1 200'
        ) | Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $script:parser -Path $path -AllRows)
        $rows.Count | Should -Be 2
        $rows[0].'cs-uri-stem' | Should -Be $payload
        $rows[0].'c-ip' | Should -Be '192.0.2.1'
        $rows[0].ReportSource | Should -Be "$path, line 3"
        $rows[1].'c-ip' | Should -Be '2001:db8::1'
        $rows[1].'sc-status' | Should -Be '200'
    }

    It 'filters with the detector rules without imposing a date cutoff' {
        $path = Join-Path $TestDrive 'filter.log'
        $quote = [char]0x201d
        $separator = [char]0x2028
        @(
            '#Fields: date cs-uri-stem cs-uri-query c-ip'
            '2020-01-01 /cmd.exe - 192.0.2.1'
            '2020-01-01 /index.html - 192.0.2.2'
            "2020-01-01 /:${quote},1)${separator}payload - 192.0.2.3"
            '2020-01-01 /index.aspx x=%70owershell.exe 192.0.2.4'
        ) | Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $script:parser -Path $path)
        $rows.Count | Should -Be 3
        $rows.'c-ip' | Should -Be @('192.0.2.1', '192.0.2.3', '192.0.2.4')
        $rows[0].Indicators | Should -Be 'Command or process reference'
        $rows[1].Indicators | Should -Be 'CVE-2026-142748 exploit pattern'
        $rows[2].Indicators | Should -Be 'Command or process reference'
    }

    It 'defaults to suspicious rows and returns all rows with AllRows' {
        $path = Join-Path $TestDrive 'objects.log'
        @('#Fields: c-ip cs-uri-stem', '192.0.2.1 /cmd.exe', '192.0.2.2 /index.html') |
            Set-Content -LiteralPath $path -Encoding UTF8

        $default = @(& $script:parser -Path $path)
        $explicit = @(& $script:parser -Path $path -SuspiciousOnly)
        $all = @(& $script:parser -Path $path -AllRows)
        $default.Count | Should -Be 1
        $default[0].'c-ip' | Should -Be '192.0.2.1'
        ($explicit | ConvertTo-Json -Compress) | Should -BeExactly ($default | ConvertTo-Json -Compress)
        $all.'c-ip' | Should -Be @('192.0.2.1', '192.0.2.2')
        { & $script:parser -Path $path -AllRows -SuspiciousOnly } | Should -Throw
    }

    It 'extracts literal command candidates without treating them as proof of execution' {
        $path = Join-Path $TestDrive 'commands.log'
        $open = [char]0x201c
        $close = [char]0x201d
        @(
            '#Fields: c-ip cs-uri-stem cs-uri-query'
            "192.0.2.1 /cmd.exe .Exec(${open}cmd+${close}&Chr(47)&${open}c+whoami&echo+RCE:&set+${close}&Chr(47)&${open}a+123${close})"
            '192.0.2.2 /x .Run(%22powershell.exe+-c+whoami%22,0)'
            '192.0.2.3 /cmd.exe .Exec(userInput)'
            '192.0.2.4 /cmd.exe .Exec(%22cmd.exe%22).Run(userInput)'
            '192.0.2.5 /cmd.exe -'
            '192.0.2.6 /cmd.exe .Exec(%22cmd.exe%22).Run(%22whoami.exe%22)'
        ) | Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $script:parser -Path $path)
        $rows.Count | Should -Be 6
        $rows[0].CommandExtraction | Should -Be 'Extracted'
        $rows[0].RequestedCommands.Count | Should -Be 1
        $rows[0].RequestedCommands[0] | Should -Be 'cmd /c whoami&echo RCE:&set /a 123'
        $rows[1].RequestedCommands[0] | Should -Be 'powershell.exe -c whoami'
        $rows[2].CommandExtraction | Should -Be 'Unsupported'
        $rows[2].RequestedCommands.Count | Should -Be 0
        $rows[3].CommandExtraction | Should -Be 'Partial'
        $rows[3].RequestedCommands[0] | Should -Be 'cmd.exe'
        $rows[4].CommandExtraction | Should -Be 'NotFound'
        $rows[5].RequestedCommands | Should -Be @('cmd.exe', 'whoami.exe')
    }

    It 'retains decoded response-related evidence without executing the request' {
        $path = Join-Path $TestDrive 'response.log'
        $open = [char]0x201c
        $close = [char]0x201d
        $separator = [char]0x2028
        $payload = "/:${close},1)${separator}#If+P=0${separator}Dim+r=HttpContext.Current.Response${separator}r.Headers(${open}X-Marker${close})=${open}FRuqCNFhMbrU${close}${separator}r.End"
        $reassigned = "Dim+r=HttpContext.Current.Response${separator}r=other${separator}r.Write(%22not-response%22)"
        @(
            '#Fields: c-ip cs-uri-stem cs-uri-query'
            "192.0.2.1 $payload -"
            '192.0.2.2 /cmd.exe System.Web.HttpContext.Current.Response.Write(%22hello%22)'
            "192.0.2.3 /cmd.exe $reassigned"
            '192.0.2.4 /cmd.exe other.Headers(%22unrelated%22)'
        ) | Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $script:parser -Path $path)
        $rows.Count | Should -Be 4
        $rows[0].HttpResponseEvidence | Should -Be @(
            'Dim r=HttpContext.Current.Response'
            "r.Headers(${open}X-Marker${close})=${open}FRuqCNFhMbrU${close}"
            'r.End'
        )
        $rows[0].CommandExtraction | Should -Be 'NotFound'
        $rows[1].HttpResponseEvidence | Should -Be @('System.Web.HttpContext.Current.Response.Write("hello")')
        $rows[2].HttpResponseEvidence | Should -Be @('Dim r=HttpContext.Current.Response')
        $rows[3].HttpResponseEvidence.Count | Should -Be 0
    }

    It 'filters when the script is copied without the detector' {
        $directory = Join-Path $TestDrive 'standalone'
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        $standalone = Join-Path $directory 'Find-TSxSuspiciousIISRequest.ps1'
        Copy-Item -LiteralPath $script:parser -Destination $standalone
        $path = Join-Path $directory 'test.log'
        @('#Fields: c-ip cs-uri-stem', '192.0.2.1 /cmd.exe', '192.0.2.2 /index.html') |
            Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $standalone -Path $path -SuspiciousOnly)
        $rows.Count | Should -Be 1
        $rows[0].'c-ip' | Should -Be '192.0.2.1'
    }

    It 'keeps its standalone detection rules consistent with the detector' {
        $detector = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS.ps1'
        $tokens = $null
        $errors = $null
        $parserAst = [System.Management.Automation.Language.Parser]::ParseFile($script:parser, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $detectorAst = [System.Management.Automation.Language.Parser]::ParseFile($detector, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        foreach ($name in @('ConvertFrom-TSxRequestEncoding', 'Test-TSxShellRequest', 'Test-TSxNemesIISRequest')) {
            $parserFunctions = @($parserAst.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                    }, $false))
            $detectorFunctions = @($detectorAst.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                    }, $false))
            $parserFunctions.Count | Should -Be 1
            $detectorFunctions.Count | Should -Be 1
            $parserFunctions[0].Body.Extent.Text.Replace("`r`n", "`n") |
                Should -BeExactly $detectorFunctions[0].Body.Extent.Text.Replace("`r`n", "`n")
        }
    }

    It 'searches directories recursively and does not read the same file twice' {
        $root = Join-Path $TestDrive 'root'
        $directory = Join-Path $root 'nested'
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        $path = Join-Path $directory 'nested.log'
        @('#Fields: c-ip cs-uri-stem', '192.0.2.1 /cmd.exe') |
            Set-Content -LiteralPath $path -Encoding UTF8

        $rows = @(& $script:parser -Path $root, $path -SuspiciousOnly)
        $rows.Count | Should -Be 1
        $rows[0].'c-ip' | Should -Be '192.0.2.1'
    }

    It 'reports missing fields, malformed rows and duplicate field names' {
        $path = Join-Path $TestDrive 'invalid.log'
        '192.0.2.1 /cmd.exe' | Set-Content -LiteralPath $path
        { & $script:parser -Path $path } | Should -Throw '*Missing #Fields*'
        @('#Fields: c-ip cs-uri-stem', '192.0.2.1') | Set-Content -LiteralPath $path
        { & $script:parser -Path $path } | Should -Throw '*Field count*'
        @('#Fields: c-ip C-IP', 'a b') | Set-Content -LiteralPath $path
        { & $script:parser -Path $path } | Should -Throw '*Duplicate or reserved IIS field*'
        @('#Fields: c-ip', '192.0.2.1') | Set-Content -LiteralPath $path
        { & $script:parser -Path $path } | Should -Throw '*Missing cs-uri-stem*'
        @(& $script:parser -Path $path -AllRows).Count | Should -Be 1
    }
}
