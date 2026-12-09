BeforeAll {
    Set-StrictMode -Version Latest
    $path = Join-Path (Split-Path $PSScriptRoot -Parent) 'Detect-TSxNemesIIS.ps1'
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
    if ($errors.Count) { throw ($errors -join '; ') }
    . ([scriptblock]::Create(($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false).Extent.Text) -join "`n"))
    function New-ChainRow {
        param($Id, $ParentId, $Image, $Parent, [int]$Second, $Guid = '', $ParentGuid = '')
        [pscustomobject]@{
            Source = if ($Guid) { 'Sysmon' } else { 'Security' }; RecordId = $Second
            ProcessId = $Id; ParentProcessId = $ParentId; Image = $Image; ParentImage = $Parent
            TimeCreated = ([datetime]'2026-12-09').AddSeconds($Second)
            ProcessGuid = $Guid; ParentProcessGuid = $ParentGuid
        }
    }
}

Describe 'IIS descendant process chains' {
    It 'links multiple generations and invalidates a reused Security PID' {
        $rows = @(
            New-ChainRow '0x14' '0xa' 'C:\cmd.exe' 'C:\w3wp.exe' 1
            New-ChainRow '0x15' '0x14' 'C:\powershell.exe' 'C:\cmd.exe' 2
            New-ChainRow '0x16' '0x15' 'C:\whoami.exe' 'C:\powershell.exe' 3
            New-ChainRow '0x14' '0x1' 'C:\cmd.exe' 'C:\explorer.exe' 4
            New-ChainRow '0x17' '0x14' 'C:\whoami.exe' 'C:\cmd.exe' 5
        )
        $result = @(Select-TSxIisProcessChains -Processes $rows)
        $result.Count | Should -Be 3
        $result[2].ProcessChain | Should -Be 'C:\w3wp.exe -> C:\cmd.exe -> C:\powershell.exe -> C:\whoami.exe'
    }

    It 'uses Sysmon GUIDs instead of PID reuse and ignores a different parent GUID' {
        $rows = @(
            New-ChainRow 20 10 'C:\cmd.exe' 'C:\w3wp.exe' 1 '{a}' '{root}'
            New-ChainRow 21 20 'C:\whoami.exe' 'C:\cmd.exe' 2 '{b}' '{other}'
            New-ChainRow 22 20 'C:\powershell.exe' 'C:\cmd.exe' 3 '{c}' '{a}'
        )
        $result = @(Select-TSxIisProcessChains -Processes $rows)
        $result.Count | Should -Be 2
        $result[1].Image | Should -Be 'C:\powershell.exe'
    }

    It 'finds indirect live descendants but not a child older than its parent' {
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{ ProcessId = 10; ParentProcessId = 1; Name = 'w3wp.exe'; CreationDate = [datetime]'2026-12-09'; ExecutablePath = 'C:\w3wp.exe'; CommandLine = '' }
                [pscustomobject]@{ ProcessId = 20; ParentProcessId = 10; Name = 'cmd.exe'; CreationDate = [datetime]'2026-12-09T01:00:00'; ExecutablePath = 'C:\cmd.exe'; CommandLine = '' }
                [pscustomobject]@{ ProcessId = 30; ParentProcessId = 20; Name = 'whoami.exe'; CreationDate = [datetime]'2026-12-09T02:00:00'; ExecutablePath = 'C:\whoami.exe'; CommandLine = '' }
                [pscustomobject]@{ ProcessId = 40; ParentProcessId = 20; Name = 'pwsh.exe'; CreationDate = [datetime]'2026-12-08'; ExecutablePath = 'C:\pwsh.exe'; CommandLine = '' }
            )
        }
        $result = @(Get-TSxLiveShells)
        $result.Count | Should -Be 2
        $result[1].ProcessChain | Should -Be 'w3wp.exe -> cmd.exe -> whoami.exe'
    }
}

Describe 'HTTPERR request evidence' {
    BeforeEach {
        $script:httpPath = Join-Path $TestDrive 'httperr.log'
        Mock Get-ItemProperty { [pscustomobject]@{ ErrorLoggingDir = 'C:\Custom'; EnableErrorLogging = 1 } }
        Mock Get-ChildItem { Get-Item -LiteralPath $script:httpPath }
    }

    It 'reads shared files, honors fields and UTC cutoff and detects rejected shell requests' {
        @(
            '#Fields: date time c-ip cs-method cs-uri sc-status s-reason'
            '2026-12-08 10:00:00 192.0.2.1 GET /cmd.exe 400 BadRequest'
            '2026-12-09 10:00:00 192.0.2.1 GET /%70owershell.exe 400 BadRequest'
        ) | Set-Content -LiteralPath $script:httpPath -Encoding UTF8
        $stream = [IO.File]::Open($script:httpPath, 'Open', 'ReadWrite', 'ReadWrite')
        try { $result = Get-TSxHttpErrEvidence -StartTime ([datetime]'2026-12-09T00:00:00Z') }
        finally { $stream.Dispose() }
        $result.Directories[0] | Should -Be 'C:\Custom\HTTPERR'
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].LineNumber | Should -Be 3
        $result.Findings[0].HttpStatus | Should -Be '400'
        $result.Findings[0].Reason | Should -Be 'BadRequest'
        $result.RowsExamined | Should -Be 2
        $result.OldestEntryUtc.ToString('o') | Should -Be '2026-12-08T10:00:00.0000000Z'
        ($result.Issues -join "`n") | Should -Match 'do not prove execution'
    }

    It 'reports malformed rows and retains suspicious entries with unknown timestamps' {
        @(
            '#Fields: date time c-ip cs-method cs-uri sc-status s-reason'
            'broken row'
            '- - 192.0.2.1 GET /wscript.exe 400 BadRequest'
        ) | Set-Content -LiteralPath $script:httpPath
        $result = Get-TSxHttpErrEvidence -StartTime (Get-Date)
        $result.Findings.Count | Should -Be 1
        $result.Findings[0].TimeUtc | Should -BeNullOrEmpty
        ($result.Issues -join "`n") | Should -Match 'Malformed HTTPERR'
        ($result.Issues -join "`n") | Should -Match 'Unknown timestamp'
    }

    It 'surfaces access failures rather than returning clean coverage' {
        Mock Get-ChildItem { throw 'Access denied' }
        $result = Get-TSxHttpErrEvidence -StartTime (Get-Date)
        $result.FilesScanned | Should -Be 0
        ($result.Issues -join "`n") | Should -Match 'Access denied'
    }
}

Describe 'Loaded ASP.NET module reporting' {
    It 'compares mapped versions rather than the current file at the module path' {
        $worker = [pscustomobject]@{
            Id = 123; ProcessName = 'w3wp'; Modules = @(
                [pscustomobject]@{ ModuleName = 'System.Web.ni.dll'; FileName = 'C:\old\System.Web.ni.dll'; BaseAddress = [IntPtr]1; ModuleMemorySize = 100 }
                [pscustomobject]@{ ModuleName = 'System.Web.dll'; FileName = 'C:\new\System.Web.dll'; BaseAddress = [IntPtr]2; ModuleMemorySize = 100 }
                [pscustomobject]@{ ModuleName = 'System.Web.dll'; FileName = 'C:\unknown\System.Web.dll'; BaseAddress = [IntPtr]3; ModuleMemorySize = 100 }
            )
        }
        $worker | Add-Member ScriptMethod Dispose {}
        Mock Get-Process { $worker }
        Mock Get-TSxMappedModuleVersion {
            switch ($BaseAddress.ToInt64()) { 1 { '4.8.9365.0' } 2 { '4.8.9366.0' } 3 { '9.0.0.0' } }
        }
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.Files.Status | Should -Be @('OlderModuleReported', 'UpdatedModuleReported', 'Unknown')
        ($result.Issues -join "`n") | Should -Match 'no known fixed-version threshold'
    }

    It 'explicitly reports unreadable modules and no workers' {
        $worker = [pscustomobject]@{ Id = 123; ProcessName = 'w3wp' }
        $worker | Add-Member ScriptProperty Modules { throw 'Access denied' }
        $worker | Add-Member ScriptMethod Dispose {}
        Mock Get-Process { $worker }
        ((Get-TSxLoadedSystemWeb -Build 26100).Issues -join "`n") | Should -Match 'Cannot inspect IIS worker 123'
        Mock Get-Process {}
        ((Get-TSxLoadedSystemWeb -Build 26100).Issues -join "`n") | Should -Match 'No running IIS workers'
    }

    It 'reads a real mapped PE version resource without using FileVersionInfo as the source' {
        $process = [Diagnostics.Process]::GetCurrentProcess()
        try {
            $module = $process.MainModule
            $expected = $module.FileVersionInfo
            $version = Get-TSxMappedModuleVersion -ProcessId $process.Id -BaseAddress $module.BaseAddress -Size $module.ModuleMemorySize
            $version | Should -Be "$($expected.FileMajorPart).$($expected.FileMinorPart).$($expected.FileBuildPart).$($expected.FilePrivatePart)"
            { Get-TSxMappedModuleVersion -ProcessId $process.Id -BaseAddress $module.BaseAddress -Size 1 } | Should -Throw '*outside the mapped module*'
        } finally { $process.Dispose() }
    }

    It 'retains unknown modules when mapped resources are inaccessible' {
        $worker = [pscustomobject]@{ Id = 123; ProcessName = 'w3wp'; Modules = @(
            [pscustomobject]@{ ModuleName = 'System.Web.dll'; FileName = 'C:\System.Web.dll'; BaseAddress = [IntPtr]1; ModuleMemorySize = 100 }
        ) }
        $worker | Add-Member ScriptMethod Dispose {}
        Mock Get-Process { $worker }
        Mock Get-TSxMappedModuleVersion { throw 'Read denied' }
        $result = Get-TSxLoadedSystemWeb -Build 26100
        $result.Files[0].Status | Should -Be 'Unknown'
        ($result.Issues -join "`n") | Should -Match 'Read denied'
    }
}

Describe 'Coverage and extended Excel output' {
    It 'does not turn a patched server with absent logs into a clean result' {
        $report = New-TSxRemoteFailureReport -Server Test -StartTime (Get-Date).AddDays(-30) -Message 'missing telemetry'
        $report.ExposureStatus = 'UpdatedOnDiskVerifyRestart'
        $report.ShellStatus = 'NoDirectChildFoundNotProofOfSafety'
        $report.Coverage = Get-TSxCoverage -Report $report
        $report.Coverage.Status | Should -Be 'Limited'
        ($report.Coverage.Gaps -join "`n") | Should -Match 'no readable timestamp range'
        Mock Write-Host {}
        Write-TSxNemesIISSummary -Report $report
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*RESULTS FOR*' -and $ForegroundColor -eq 'Red' } -Times 1
        $path = Join-Path $TestDrive 'coverage.csv'
        Export-TSxReports -Reports @($report) -Path $path
        $rows = @(Import-Csv $path -UseCulture)
        $rows[0].Result | Should -Be 'INCOMPLETE CHECK'
        $rows[0].Coverage | Should -Be 'Limited'
        @($rows | Where-Object Type -eq 'Coverage gap').Count | Should -BeGreaterThan 0
    }

    It 'exports persistence and HTTPERR evidence as ordinary Excel rows' {
        $report = New-TSxRemoteFailureReport -Server Test -StartTime (Get-Date) -Message 'test'
        $report.HttpErr.Findings = @([pscustomobject]@{
            TimeUtc = [datetime]'2026-12-09T10:00:00Z'; ClientIP = '192.0.2.1'; HttpStatus = '400'
            Reason = 'BadRequest'; Path = 'C:\httperr.log'; LineNumber = 2; Indicators = 'Command reference'; RawLine = 'GET /cmd.exe'
        })
        $report.Persistence.Findings = @([pscustomobject]@{
            Kind = 'Service installed'; TimeCreated = [datetime]'2026-12-09'; Item = 'Example'; Source = 'System 7045'; Details = 'Needs review'
        })
        $path = Join-Path $TestDrive 'extended.csv'
        Export-TSxReports -Reports @($report) -Path $path
        $rows = @(Import-Csv $path -UseCulture)
        $rows[0].Result | Should -Be 'INVESTIGATE'
        ($rows | Where-Object Type -eq 'Service installed').Item | Should -Be 'Example'
        ($rows | Where-Object Type -eq 'Suspicious HTTPERR request').Details | Should -Match 'not execution proof'
    }
}
