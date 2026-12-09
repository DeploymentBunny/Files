# TSxLogging

PowerShell 5.1 and 7 logging functions. Each tool includes its own copy of this module.

```powershell
Import-Module .\Modules\TSxLogging\TSxLogging.psd1
Start-TSxLog -FilePath 'C:\Temp\Example.log'
Write-TSxLog -Message 'Started'
Write-TSxLog -Level WARN -Message 'A warning'
Get-TSxLog -FilePath 'C:\Temp\Example.log' -Tail 10
Clear-TSxLog -FilePath 'C:\Temp\Example.log' -WhatIf
Remove-TSxLog -FilePath 'C:\Temp\Example.log' -WhatIf
```

Entries use UTF-8 and the format `[yyyy-MM-dd HH:mm:ss.fff] [LEVEL] message`.
Pass `-LogFilePath` to `Write-TSxLog` when writing to a specific log, even if
another script has started its own log. Writing the diagnostic log is allowed
under `-WhatIf`; clearing and removing logs respect `-WhatIf` and `-Confirm`.
`Start-TSxLog -Force` clears an existing log after confirmation.
