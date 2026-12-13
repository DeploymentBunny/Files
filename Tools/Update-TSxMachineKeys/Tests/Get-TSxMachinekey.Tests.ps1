BeforeAll {
    Set-StrictMode -Version Latest
    Add-Type -AssemblyName System.Web
    $script:sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Get-TSxMachinekey.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:sourcePath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw ($errors -join '; ') }
    $definitions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    . ([scriptblock]::Create(($definitions | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $script:validationKey = 'A1' * 64
    $script:decryptionKey = 'B2' * 32
}

Describe 'Machine key identification' {
    It 'identifies explicit key bytes consistently across hexadecimal casing' {
        $upper = Get-TSxKeyDescription -ConfiguredKey $script:validationKey
        $lower = Get-TSxKeyDescription -ConfiguredKey $script:validationKey.ToLowerInvariant()
        $upper.Mode | Should -Be 'Explicit'
        $upper.Status | Should -Be 'PresentInConfiguration'
        $upper.KeyId | Should -Match '^SHA256:[0-9A-F]{64}$'
        $upper.KeyId | Should -Be $lower.KeyId
        $upper.KeyId | Should -Not -Be (Get-TSxKeyDescription -ConfiguredKey $script:decryptionKey).KeyId
        ($upper | Out-String) | Should -Not -Match $script:validationKey
    }

    It 'does not fingerprint the AutoGenerate instruction as a real key' {
        $result = Get-TSxKeyDescription -ConfiguredKey 'AutoGenerate,IsolateApps'
        $result.Mode | Should -Be 'AutoGenerate'
        $result.KeyId | Should -BeNullOrEmpty
        $result.Details | Should -Match 'runtime key'
    }

    It 'marks missing or unrecognized key configuration as unknown' -TestCases @(
        @{ Value = '' }
        @{ Value = 'not-hex' }
        @{ Value = 'ABC' }
        @{ Value = 'AutoGenerate,InvalidOption' }
    ) {
        param($Value)
        $result = Get-TSxKeyDescription -ConfiguredKey $Value
        $result.Mode | Should -Be 'Unknown'
        $result.Status | Should -Be 'Unknown'
        $result.KeyId | Should -BeNullOrEmpty
    }
}

Describe 'Machine key inventory' {
    BeforeEach {
        $script:application = [pscustomobject]@{
            Site = 'Example'; Application = '/app'; AppPool = 'Pool'; Runtime = 'v4.0'; Bitness = 64; Issue = $null
        }
        Mock Get-TSxIisApplications { $script:application }
    }

    It 'reads inherited Framework configuration without exposing keys or inventing generation dates' {
        $root = Join-Path $TestDrive 'root'
        $child = Join-Path $root 'child'
        New-Item -ItemType Directory -Path $child -Force | Out-Null
        $rootConfig = Join-Path $root 'web.config'
        "<configuration><system.web><machineKey validationKey='$($script:validationKey)' decryptionKey='$($script:decryptionKey)' /></system.web></configuration>" |
            Set-Content -LiteralPath $rootConfig -Encoding UTF8
        $map = [System.Web.Configuration.WebConfigurationFileMap]::new()
        $map.VirtualDirectories.Add('/', [System.Web.Configuration.VirtualDirectoryMapping]::new($root, $true))
        $map.VirtualDirectories.Add('/child', [System.Web.Configuration.VirtualDirectoryMapping]::new($child, $true))
        $configuration = [System.Web.Configuration.WebConfigurationManager]::OpenMappedWebConfiguration($map, '/child')
        $script:section = $configuration.GetSection('system.web/machineKey')
        Mock Get-TSxEffectiveMachineKey { $script:section }
        $rows = @(Get-TSxMachineKeyInventory)
        $rows.Count | Should -Be 2
        $rows.KeyType | Should -Be @('Validation', 'Decryption')
        $rows[0].KeyId | Should -Be (Get-TSxKeyDescription -ConfiguredKey $script:validationKey).KeyId
        $rows[1].KeyId | Should -Be (Get-TSxKeyDescription -ConfiguredKey $script:decryptionKey).KeyId
        $rows[0].ConfigurationSource | Should -Be $rootConfig
        foreach ($row in $rows) {
            $row.GeneratedAt | Should -BeNullOrEmpty
            $row.GenerationTimeStatus | Should -Be 'NotRecorded'
            $row.Status | Should -Be 'PresentInConfiguration'
        }
        $text = $rows | ConvertTo-Json -Compress
        $text | Should -Not -Match $script:validationKey
        $text | Should -Not -Match $script:decryptionKey
    }

    It 'summarizes AutoGenerate settings without reporting them as keys' {
        $root = Join-Path $TestDrive 'auto'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $map = [System.Web.Configuration.WebConfigurationFileMap]::new()
        $map.VirtualDirectories.Add('/', [System.Web.Configuration.VirtualDirectoryMapping]::new($root, $true))
        $configuration = [System.Web.Configuration.WebConfigurationManager]::OpenMappedWebConfiguration($map, '/')
        $script:section = $configuration.GetSection('system.web/machineKey')
        Mock Get-TSxEffectiveMachineKey { $script:section }
        $script:applications = @(
            $script:application
            [pscustomobject]@{ Site = 'Example'; Application = '/Rpc'; AppPool = 'Pool'; Runtime = 'v4.0'; Bitness = 64; Issue = $null }
            [pscustomobject]@{ Site = 'Example'; Application = '/RpcWithCert'; AppPool = 'Pool'; Runtime = 'v4.0'; Bitness = 64; Issue = $null }
        )
        Mock Get-TSxIisApplications { $script:applications }
        $warnings = @()
        $rows = @(Get-TSxMachineKeyInventory -WarningVariable warnings)
        $rows.Count | Should -Be 0
        $warnings.Count | Should -Be 1
        $warnings[0] | Should -Match '6 AutoGenerate settings'
        $warnings[0] | Should -Match 'cannot be verified'
    }

    It 'reports only the explicit key when another key is AutoGenerate' {
        $root = Join-Path $TestDrive 'mixed'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        "<configuration><system.web><machineKey validationKey='$($script:validationKey)' /></system.web></configuration>" |
            Set-Content -LiteralPath (Join-Path $root 'web.config') -Encoding UTF8
        $map = [System.Web.Configuration.WebConfigurationFileMap]::new()
        $map.VirtualDirectories.Add('/', [System.Web.Configuration.VirtualDirectoryMapping]::new($root, $true))
        $configuration = [System.Web.Configuration.WebConfigurationManager]::OpenMappedWebConfiguration($map, '/')
        $script:section = $configuration.GetSection('system.web/machineKey')
        Mock Get-TSxEffectiveMachineKey { $script:section }
        $warnings = @()
        $rows = @(Get-TSxMachineKeyInventory -WarningVariable warnings)
        $rows.Count | Should -Be 1
        $rows[0].KeyType | Should -Be 'Validation'
        $rows[0].KeyId | Should -Be (Get-TSxKeyDescription -ConfiguredKey $script:validationKey).KeyId
        $warnings.Count | Should -Be 1
        $warnings[0] | Should -Match '1 AutoGenerate settings'
    }

    It 'reports an unsupported pool without attempting to read another runtime configuration' {
        $script:application.Runtime = 'v2.0'
        $script:application.Issue = 'CLR v2.0 requires separate investigation.'
        Mock Get-TSxEffectiveMachineKey { throw 'Must not read configuration' }
        $warnings = @()
        $rows = @(Get-TSxMachineKeyInventory -WarningVariable warnings)
        $rows.Count | Should -Be 0
        $warnings.Count | Should -Be 1
        $warnings[0] | Should -Match 'v2.0'
        Should -Invoke Get-TSxEffectiveMachineKey -Times 0 -Exactly
    }

    It 'reports a configuration read failure without exposing exception contents' {
        Mock Get-TSxEffectiveMachineKey { throw "Sensitive configuration: $($script:validationKey)" }
        $warnings = @()
        $rows = @(Get-TSxMachineKeyInventory -WarningVariable warnings)
        $rows.Count | Should -Be 0
        $warnings.Count | Should -Be 1
        $warnings[0] | Should -Match 'Cannot read effective ASP.NET configuration'
        "$warnings" | Should -Not -Match $script:validationKey
    }

    It 'warns when no IIS applications exist' {
        Mock Get-TSxIisApplications {}
        Mock Write-Warning {}
        @(Get-TSxMachineKeyInventory).Count | Should -Be 0
        Should -Invoke Write-Warning -Times 1 -Exactly
    }
}

Describe 'IIS application discovery' {
    It 'classifies matching, mismatched, legacy and missing application pools' {
        $matching32Bit = [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess
        $script:manager = [pscustomobject]@{
            Sites = @([pscustomobject]@{
                Name = 'Example'; Applications = @(
                    [pscustomobject]@{ Path = '/current'; ApplicationPoolName = 'Current' }
                    [pscustomobject]@{ Path = '/legacy'; ApplicationPoolName = 'Legacy' }
                    [pscustomobject]@{ Path = '/missing'; ApplicationPoolName = 'Missing' }
                )
            })
            ApplicationPools = @{
                Current = [pscustomobject]@{ ManagedRuntimeVersion = 'v4.0'; Enable32BitAppOnWin64 = $matching32Bit }
                Legacy = [pscustomobject]@{ ManagedRuntimeVersion = 'v2.0'; Enable32BitAppOnWin64 = $matching32Bit }
            }
        }
        if ([Environment]::Is64BitOperatingSystem) {
            $script:manager.Sites[0].Applications += [pscustomobject]@{ Path = '/otherbitness'; ApplicationPoolName = 'Other' }
            $script:manager.ApplicationPools['Other'] = [pscustomobject]@{ ManagedRuntimeVersion = 'v4.0'; Enable32BitAppOnWin64 = -not $matching32Bit }
        }
        $script:manager | Add-Member ScriptMethod Dispose { }
        Mock Test-Path { $true }
        Mock Add-Type {}
        Mock New-Object { $script:manager } -ParameterFilter { $TypeName -eq 'Microsoft.Web.Administration.ServerManager' }
        $applications = @(Get-TSxIisApplications)
        ($applications | Where-Object Application -eq '/current').Issue | Should -BeNullOrEmpty
        ($applications | Where-Object Application -eq '/legacy').Issue | Should -Match 'CLR v4.0'
        ($applications | Where-Object Application -eq '/missing').Issue | Should -Match 'could not be found'
        if ([Environment]::Is64BitOperatingSystem) {
            ($applications | Where-Object Application -eq '/otherbitness').Issue | Should -Match 'Run this inventory in'
        }
    }

    It 'fails explicitly when IIS management components are missing' {
        Mock Test-Path { $false }
        { Get-TSxIisApplications } | Should -Throw '*IIS management assembly was not found*'
    }
}

Describe 'Version and execution logging' {
    BeforeAll {
        function New-ExecutionFixture {
            param([string]$Directory, [switch]$Fail, [switch]$AutoGenerate)

            New-Item -ItemType Directory -Path $Directory -Force | Out-Null
            $source = Get-Content -LiteralPath $script:sourcePath -Raw
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:sourcePath, [ref]$tokens, [ref]$errors)
            $functions = $ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -in @('Get-TSxIisApplications', 'Get-TSxEffectiveMachineKey')
                }, $false) | Sort-Object { $_.Extent.StartOffset } -Descending
            foreach ($function in $functions) {
                $replacement = if ($function.Name -eq 'Get-TSxIisApplications') {
                    if ($Fail) {
                        "function Get-TSxIisApplications { throw 'sensitive fixture error' }"
                    }
                    else {
                        "function Get-TSxIisApplications { [pscustomobject]@{ Site='Example'; Application='/'; AppPool='Pool'; Runtime='v4.0'; Bitness=64; Issue=`$null } }"
                    }
                }
                else {
                    @(
                        'function Get-TSxEffectiveMachineKey {'
                        '    param([string]$Site, [string]$Application)'
                        $(if ($AutoGenerate) {
                            "    [pscustomobject]@{ ValidationKey = 'AutoGenerate,IsolateApps'; DecryptionKey = 'AutoGenerate,IsolateApps'"
                        } else {
                            "    [pscustomobject]@{ ValidationKey = 'A1' * 64; DecryptionKey = 'B2' * 32"
                        })
                        "        Validation = 'HMACSHA256'; Decryption = 'AES'"
                        '        ElementInformation = [pscustomobject]@{ Properties = @{'
                        "            validationKey = [pscustomobject]@{ Source = 'web.config' }"
                        "            decryptionKey = [pscustomobject]@{ Source = 'web.config' }"
                        '        } }'
                        '    }'
                        '}'
                    ) -join "`n"
                }
                $source = $source.Substring(0, $function.Extent.StartOffset) + $replacement + $source.Substring($function.Extent.EndOffset)
            }
            $path = Join-Path $Directory 'Get-TSxMachinekey.ps1'
            Set-Content -LiteralPath $path -Value $source -Encoding UTF8
            $path
        }
    }

    It 'increments the run version and appends complete sanitized results on each invocation' {
        $path = New-ExecutionFixture -Directory (Join-Path $TestDrive 'execution')
        $first = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path
        $LASTEXITCODE | Should -Be 0
        $second = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path
        $LASTEXITCODE | Should -Be 0
        ($first -join "`n") | Should -Match 'version 1\.0\.0\.1\+run\.1'
        ($second -join "`n") | Should -Match 'version 1\.0\.0\.1\+run\.2'
        $log = Get-Content -LiteralPath ([IO.Path]::ChangeExtension($path, '.log')) -Raw
        $log | Should -Match 'version 1\.0\.0\.1\+run\.1'
        $log | Should -Match 'version 1\.0\.0\.1\+run\.2'
        @([regex]::Matches($log, 'Detailed inventory \(CSV\):')).Count | Should -Be 2
        $log | Should -Match 'SHA256:'
        $log | Should -Not -Match ('A1' * 64)
        $log | Should -Not -Match ('B2' * 32)
    }

    It 'logs the AutoGenerate warning without listing unverified keys' {
        $path = New-ExecutionFixture -Directory (Join-Path $TestDrive 'execution-auto') -AutoGenerate
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path | Out-Null
        $LASTEXITCODE | Should -Be 0
        $log = Get-Content -LiteralPath ([IO.Path]::ChangeExtension($path, '.log')) -Raw
        $log | Should -Match 'WARNING: 2 AutoGenerate settings'
        $log | Should -Match 'Explicit keys in configuration: 0'
        $log | Should -Not -Match 'Detailed inventory \(CSV\):'
    }

    It 'records an error without exposing exception contents and still fails' {
        $path = New-ExecutionFixture -Directory (Join-Path $TestDrive 'execution-fail') -Fail
        $command = "try { & '$path' } catch { exit 1 }"
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $command | Out-Null
        $LASTEXITCODE | Should -Be 1
        $log = Get-Content -LiteralPath ([IO.Path]::ChangeExtension($path, '.log')) -Raw
        $log | Should -Match 'version 1\.0\.0\.1\+run\.1'
        $log | Should -Match 'ERROR: Inventory failed'
        $log | Should -Not -Match 'sensitive fixture error'
    }
}
