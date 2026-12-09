@{
    RootModule = 'TSxLogging.psm1'
    ModuleVersion = '1.0.0'
    GUID = '2a5c1e1e-49ae-410c-9d47-17540d312e56'
    Author = 'Mikael Nystrom'
    CompanyName = 'Deployment Bunny'
    Copyright = '(c) 2026 Deployment Bunny. All rights reserved.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @('Start-TSxLog', 'Write-TSxLog', 'Get-TSxLog', 'Clear-TSxLog', 'Remove-TSxLog')
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @()
    Description = 'Independent logging functions for TSx tools.'
}
