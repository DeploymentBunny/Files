$script:LogFilePath = $null

foreach ($file in @('Start-TSxLog.ps1', 'Write-TSxLog.ps1', 'Get-TSxLog.ps1', 'Clear-TSxLog.ps1', 'Remove-TSxLog.ps1')) {
    . (Join-Path (Join-Path $PSScriptRoot 'Public') $file)
}
