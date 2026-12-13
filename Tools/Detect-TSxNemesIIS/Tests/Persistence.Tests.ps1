BeforeAll {
    Set-StrictMode -Version Latest
    $toolDir = Split-Path $PSScriptRoot -Parent
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $toolDir 'Detect-TSxNemesIIS+.ps1'), [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw ($parseErrors -join '; ') }
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-TSxPersistenceEvidence'
    }, $true)
    if ($null -eq $definition) { throw 'Get-TSxPersistenceEvidence was not found in the standalone script.' }
    . ([scriptblock]::Create($definition.Extent.Text))
    $progressDefinition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-TSxProgress'
    }, $true)
    if ($null -eq $progressDefinition) { throw 'Write-TSxProgress was not found in the standalone script.' }
    . ([scriptblock]::Create($progressDefinition.Extent.Text))
    $script:oldWindir = $env:windir
    $script:fixture = Join-Path $TestDrive 'PersistenceFixture'
    $script:windir = Join-Path $script:fixture 'Windows'
    $script:configDir = Join-Path $script:windir 'System32\inetsrv\config'
    $script:root = Join-Path $script:fixture 'web'
    $script:module = Join-Path $script:fixture 'module.dll'
    $script:configPath = Join-Path $script:configDir 'applicationHost.config'
    $null = New-Item -ItemType Directory -Path $script:configDir, $script:root -Force
    $env:windir = $script:windir
    $script:start = (Get-Date).AddDays(-1)

    function New-PersistenceEvent {
        param([string]$Data, [int]$RecordId)
        $event = [pscustomobject]@{
            TimeCreated = (Get-Date).AddHours(-1); RecordId = $RecordId
            Xml = "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><EventData>$Data</EventData></Event>"
        }
        $event | Add-Member ScriptMethod ToXml { $this.Xml }
        return $event
    }

    function Set-PersistenceConfig {
        param([string]$RootPath, [string]$ModulePath)
        $rootXml = [System.Security.SecurityElement]::Escape($RootPath)
        $moduleXml = [System.Security.SecurityElement]::Escape($ModulePath)
        @"
<configuration>
  <system.applicationHost><sites>
    <site name="Test" id="1"><application path="/">
      <virtualDirectory path="/" physicalPath="$rootXml" />
    </application><application path="/app"><virtualDirectory path="/" physicalPath="$rootXml" /></application></site>
  </sites></system.applicationHost>
  <system.webServer><globalModules><add name="TestModule" image="$moduleXml" /></globalModules></system.webServer>
</configuration>
"@ | Set-Content -LiteralPath $script:configPath
    }
}

AfterAll {
    $env:windir = $script:oldWindir
}

Describe 'Persistence evidence' {
    BeforeEach {
        Set-PersistenceConfig -RootPath $script:root -ModulePath $script:module
        Set-Content -LiteralPath $script:module -Value 'module'
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            if ($Oldest) { return [pscustomobject]@{ TimeCreated = $script:start.AddDays(-1) } }
            Write-Error -Message 'No events' -ErrorId 'NoMatchingEventsFound' -ErrorAction Stop
        }
    }

    It 'reports service installation events with named XML fields and retained source records' {
        $security = New-PersistenceEvent '<Data Name="ServiceName">SecSvc</Data><Data Name="ServiceFileName">C:\svc.exe</Data><Data Name="SubjectUserName">admin</Data>' 7
        $system = New-PersistenceEvent '<Data Name="ServiceName">SysSvc</Data><Data Name="ImagePath">C:\sys.exe</Data><Data Name="AccountName">LocalSystem</Data>' 8
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            if ($Oldest) { return [pscustomobject]@{ TimeCreated = $script:start.AddDays(-1) } }
            if ($FilterHashtable.Id -eq 4697) { return $security }
            return $system
        }
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        $services = @($result.Findings | Where-Object Kind -eq 'ServiceInstalled')
        $services.Count | Should -Be 2
        $services[0].Item | Should -Be 'SecSvc'
        $services[0].Source | Should -Be 'Security event 4697, record 7'
        $services[0].Details | Should -Match 'ServiceFileName: C:\\svc.exe'
        $services[1].Source | Should -Be 'System event 7045, record 8'
        $services[1].Details | Should -Match 'AccountName: LocalSystem'
        Should -Invoke Get-WinEvent -Times 1 -Exactly -ParameterFilter {
            $null -ne $FilterHashtable -and $FilterHashtable.LogName -eq 'Security' -and
                $FilterHashtable.Id -eq 4697 -and $FilterHashtable.StartTime -eq $script:start
        }
        Should -Invoke Get-WinEvent -Times 1 -Exactly -ParameterFilter {
            $null -ne $FilterHashtable -and $FilterHashtable.LogName -eq 'System' -and
                $FilterHashtable.Id -eq 7045 -and $FilterHashtable.StartTime -eq $script:start
        }
        foreach ($finding in $result.Findings) {
            @($finding.PSObject.Properties.Name) | Should -Be @('TimeCreated', 'Item', 'Source', 'Details', 'Kind')
        }
    }

    It 'finds recent config, module and bounded web file changes without duplicate roots or old files' {
        $recent = Join-Path $script:root 'recent.aspx'
        $old = Join-Path $script:root 'old.ashx'
        $ignored = Join-Path $script:root 'image.jpg'
        Set-Content -LiteralPath $recent, $old, $ignored -Value 'test'
        (Get-Item -LiteralPath $old).LastWriteTime = $script:start.AddDays(-1)
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        @($result.Findings | Where-Object Kind -eq 'IISConfigModified').Count | Should -Be 1
        @($result.Findings | Where-Object Kind -eq 'IISModuleModified').Count | Should -Be 1
        $web = @($result.Findings | Where-Object Kind -eq 'WebRootModified')
        $web.Count | Should -Be 1
        $web[0].Item | Should -Be $recent
        $web[0].Details | Should -Match 'legitimate'
    }

    It 'reports inaccessible and incomplete log history and malformed service events' {
        $bad = New-PersistenceEvent '<Data Name="ImagePath">C:\svc.exe</Data>' 10
        Mock Get-WinEvent {
            if ($ListLog -eq 'Security') { throw 'access denied' }
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $false; RecordCount = 0 } }
            if ($FilterHashtable.LogName -eq 'Security') { throw 'read denied' }
            return $bad
        }
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        ($result.Issues -join "`n") | Should -Match 'Cannot inspect Security log retention'
        ($result.Issues -join "`n") | Should -Match 'Cannot read Security event 4697'
        ($result.Issues -join "`n") | Should -Match 'System log is disabled'
        ($result.Issues -join "`n") | Should -Match 'System has no retained events'
        ($result.Issues -join "`n") | Should -Match 'Cannot parse System event 7045'
        @($result.Findings | Where-Object Kind -eq 'ServiceInstalled').Count | Should -Be 0
    }

    It 'surfaces missing roots and module images and partial enumeration failures' {
        $missingModule = Join-Path $script:fixture 'missing.dll'
        Set-PersistenceConfig -RootPath $script:root -ModulePath $missingModule
        $blocked = Join-Path $script:root 'blocked'
        $null = New-Item -ItemType Directory -Path $blocked -Force
        Mock Get-ChildItem { throw 'enumeration denied' } -ParameterFilter { $LiteralPath -eq $blocked }
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        ($result.Issues -join "`n") | Should -Match 'Cannot inspect IIS module image'
        ($result.Issues -join "`n") | Should -Match 'Cannot enumerate IIS physical directory.*enumeration denied'
        Set-PersistenceConfig -RootPath (Join-Path $script:fixture 'missing-root') -ModulePath $missingModule
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        ($result.Issues -join "`n") | Should -Match 'Cannot inspect IIS physical root'
    }

    It 'reports unreadable or unsafe XML instead of treating it as clean' {
        '<!DOCTYPE configuration [<!ENTITY x SYSTEM "file:///nonexistent">]><configuration>&x;</configuration>' |
            Set-Content -LiteralPath $script:configPath
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        ($result.Issues -join "`n") | Should -Match 'Cannot read or parse IIS configuration'
    }

    It 'reports retention gaps and unresolved physical paths' {
        Set-PersistenceConfig -RootPath '%TSX_PERSISTENCE_UNDEFINED%\web' -ModulePath '%TSX_PERSISTENCE_UNDEFINED%\mod.dll'
        Mock Get-WinEvent {
            if ($ListLog) { return [pscustomobject]@{ IsEnabled = $true; RecordCount = 1 } }
            if ($Oldest) { return [pscustomobject]@{ TimeCreated = $script:start.AddHours(1) } }
            Write-Error -Message 'No events' -ErrorId 'NoMatchingEventsFound' -ErrorAction Stop
        }
        $result = Get-TSxPersistenceEvidence -StartTime $script:start
        ($result.Issues -join "`n") | Should -Match 'oldest retained event'
        ($result.Issues -join "`n") | Should -Match 'Cannot resolve IIS virtual directory'
        ($result.Issues -join "`n") | Should -Match 'Cannot resolve IIS module image'
    }

    It 'resolves inherited virtual directory defaults and environment variables' {
        Set-Content -LiteralPath (Join-Path $script:root 'inherited.aspx') -Value 'test'
        $previousRoot = $env:TSX_PERSISTENCE_TEST_ROOT
        $env:TSX_PERSISTENCE_TEST_ROOT = $script:root
        try {
            @'
<configuration><system.applicationHost><sites>
  <siteDefaults><virtualDirectoryDefaults physicalPath="%TSX_PERSISTENCE_TEST_ROOT%" /></siteDefaults>
  <site name="Defaulted" id="1"><application path="/"><virtualDirectory path="/" /></application></site>
</sites></system.applicationHost></configuration>
'@ | Set-Content -LiteralPath $script:configPath
            $result = Get-TSxPersistenceEvidence -StartTime $script:start
            @($result.Findings | Where-Object Kind -eq 'WebRootModified').Count | Should -BeGreaterThan 0
            ($result.Issues -join "`n") | Should -Not -Match 'no discoverable physical path'
        }
        finally {
            $env:TSX_PERSISTENCE_TEST_ROOT = $previousRoot
        }
    }
}
