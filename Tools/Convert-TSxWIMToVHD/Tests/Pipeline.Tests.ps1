BeforeAll {
    $sourcePath = Join-Path $PSScriptRoot '..\Convert-TSxWIM2VHD.ps1'
    $source = Get-Content -LiteralPath $sourcePath -Raw
    $loggingPath = (Resolve-Path (Join-Path $PSScriptRoot '..\Modules\TSxLogging\TSxLogging.psd1')).Path
    $source = $source.Replace("Import-Module -Name (Join-Path `$PSScriptRoot 'Modules\TSxLogging\TSxLogging.psd1') -ErrorAction Stop", "Import-Module -Name '$loggingPath' -ErrorAction Stop")
    $source = $source.Replace('#requires -RunAsAdministrator', '')
    $source = $source.Replace('Import-Module -Name Dism @moduleParameters', '')
    $source = $source.Replace('Import-Module -Name Storage @moduleParameters', @'
function New-VHD { }
function Get-WindowsImage {
    param($ImagePath, $Index)
    if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) { throw 'Unexpected source path' }
    [pscustomobject]@{ ImageSize = 1 }
}
'@)
    $testScript = Join-Path $TestDrive 'Convert-TSxWIM2VHD.ps1'
    Set-Content -LiteralPath $testScript -Value $source -Encoding UTF8

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$errors)
    foreach ($name in @('New-TSxVHD', 'Invoke-TSxExe')) {
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    function New-VHD {
        [CmdletBinding()]
        param($Path, $SizeBytes, [switch]$Fixed, [switch]$Dynamic)
    }
}

Describe 'WIM-to-VHD pipeline input' {
    It 'accepts a WIM path from the pipeline without creating a disk in WhatIf' {
        $image = Join-Path $TestDrive 'server.wim'
        $destination = Join-Path $TestDrive 'server.vhdx'
        Set-Content -LiteralPath $image -Value 'test'

        $previousTemp = $env:TEMP
        try {
            $env:TEMP = $TestDrive
            $result = $image | & $testScript -DestinationFile $destination -Disklayout UEFI -WhatIf
            $log = Join-Path $TestDrive 'Convert-TSxWIMToVHD\Convert-TSxWIM2VHD.log'
            $lines = @(Get-Content -LiteralPath $log -Encoding UTF8)
            $lines.Count | Should -BeGreaterThan 0
            foreach ($line in $lines) {
                $line | Should -Match '^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[INFO\] '
            }
        }
        finally {
            $env:TEMP = $previousTemp
        }

        $result | Should -BeNullOrEmpty
        Test-Path -LiteralPath $destination | Should -BeFalse
    }

    Describe 'Local virtual disk and executable helpers' {
        It 'creates fixed and expandable disks with the requested size' {
            Mock New-VHD {}

            New-TSxVHD -VHDFile 'D:\fixed.vhdx' -VHDSizeinMB 2048 -VHDType FIXED
            New-TSxVHD -VHDFile 'D:\dynamic.vhdx' -VHDSizeinMB 1024 -VHDType EXPANDABLE

            Should -Invoke New-VHD -Times 1 -Exactly -ParameterFilter {
                $Path -eq 'D:\fixed.vhdx' -and $SizeBytes -eq 2GB -and $Fixed
            }
            Should -Invoke New-VHD -Times 1 -Exactly -ParameterFilter {
                $Path -eq 'D:\dynamic.vhdx' -and $SizeBytes -eq 1GB -and $Dynamic
            }
        }

        It 'reports a failed executable and removes its temporary files' {
            $script:TempPath = $TestDrive

            { Invoke-TSxExe -Executable $env:ComSpec -Arguments '/c exit 7' } |
                Should -Throw '*ExitCode=7*'
            @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should -Be 0
        }
    }
}
