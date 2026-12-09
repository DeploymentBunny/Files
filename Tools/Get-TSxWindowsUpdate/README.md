# Get-TSxWindowsUpdate

Toolset to search and download the latest Windows cumulative updates from Microsoft Update Catalog.

The scripts use the tool-local `Modules\TSxWindowsUpdateUtility` for parsing
and download logic, and `Modules\TSxLogging` for logging. This tool is independent of the ESD and
WIM-to-VHDX tool folders.

## Included scripts

- `Get-TSxWindowsUpdateUI.ps1`: Windows Forms GUI for search and download.
- `Get-TSxWindowsUpdateList.ps1`: CLI script that returns catalog entries.
- `Save-TSxWindowsUpdate.ps1`: CLI script that downloads files from catalog entries.
- `Add-TSxUpdatesToImage.ps1`: CLI script for offline image patching (.wim/.vhdx).
- `Add-TSxUpdatesToImageUI.ps1`: Windows Forms GUI for offline image patching.

## Logging

All scripts log to the existing system temp location:

`%TEMP%\Get-TSxWindowsUpdate`

Default log files:

- `Get-TSxWindowsUpdateUI.log`
- `Get-TSxWindowsUpdateList.log`
- `Save-TSxWindowsUpdate.log`
- `Add-TSxUpdatesToImage.log`
- `Add-TSxUpdatesToImageUI.log`

Each script logs automatically to `%TEMP%\Get-TSxWindowsUpdate\<script-name>.log`. `-Force` recreates the current script's log file content for that run. Choosing a different temporary directory does not move log files or UI settings.
Log entries are UTF-8 and use `[yyyy-MM-dd HH:mm:ss.fff] [INFO] message`,
with `WARN` and `ERROR` levels where applicable. Diagnostic logging also
occurs during `-WhatIf`; clearing an existing log respects `-WhatIf`.

## Temporary storage

All entry scripts accept `-TempPath`; it defaults to the system temp directory. Where a script creates temporary working data, this path is used; for example, WIM mount directories and DISM scratch files. The offline servicing UI exposes the same setting as **Temp Directory**. An explicitly configured `ScratchDirectory` continues to override the DISM scratch location.

The update search/download UI also uses this directory for its default download folder. A manually selected **Download Path** remains the final destination and is independent of `-TempPath`.

Example:

```powershell
.\Add-TSxUpdatesToImage.ps1 -Image 'C:\Images\install.wim' -UpdatePath 'D:\Updates' -TempPath 'D:\TSxTemp' -Verbose
```

## For users

All CLI scripts require an elevated Windows PowerShell 5.1 or PowerShell 7
session. The UI scripts are not part of this CLI update.

### Option 1: GUI workflow

1. Run:

```powershell
.\Get-TSxWindowsUpdateUI.ps1 -Verbose
```

2. Set **Temp Directory** to a volume with enough free space when needed.
3. Enter Operating System (example: `Windows 11 24H2`).
4. Choose Architecture.
5. Click **Search**.
6. Select one or more updates.
7. Choose download folder.
8. Keep **WhatIf download** checked to simulate, or clear it to download.
9. Check **Force overwrite existing** only when you want to replace existing files.
10. Click **Download Selected**.

### Option 2: CLI quick flow

```powershell
$updates = .\Get-TSxWindowsUpdateList.ps1 -OperatingSystem 'Windows 11 24H2' -Architecture x64 -IncludeCumulative -IncludeDotNet -IncludeSSU -LatestOnly -TempPath 'D:\TSxTemp' -Verbose
$updates | .\Save-TSxWindowsUpdate.ps1 -Path 'D:\Packages\Updates' -TempPath 'D:\TSxTemp' -WhatIf -Verbose
```

Remove `-WhatIf` to perform real downloads.

## For IT Pros

### Automation pattern

```powershell
$os = 'Windows 11 24H2'
$arch = 'x64'
$target = 'D:\Packages\WindowsUpdates'

$temp = 'D:\TSxTemp'
$updates = .\Get-TSxWindowsUpdateList.ps1 -OperatingSystem $os -Architecture $arch -IncludeCumulative -IncludeDotNet -IncludeSSU -LatestOnly -TempPath $temp -Verbose
$results = $updates | .\Save-TSxWindowsUpdate.ps1 -Path $target -TempPath $temp -Force -Verbose

$results | Format-Table UpdateType, UpdateId, KB, Architecture, FileName, DestinationPath, WasDownloaded, WasSkipped -AutoSize
```

### Patch a standalone server WIM

Update search/download and image patching remain independent of ESD acquisition
or VHDX conversion. Pass an existing WIM path and the package objects returned
by the download step:

```powershell
$updates = .\Get-TSxWindowsUpdateList.ps1 -OperatingSystem 'Windows Server 2022' -Architecture x64 -IncludeCumulative -LatestOnly
$packages = $updates | .\Save-TSxWindowsUpdate.ps1 -Path 'D:\Packages\Server2022'
$patchedWim = .\Add-TSxUpdatesToImage.ps1 -Image 'D:\Images\Server2022.wim' -UpdatePath $packages -Index 2 -TempPath 'E:\TSxTemp'
```

The patch command also accepts an image path through the pipeline and returns
the patched image path. Specify the operating system for the update search.

### Optional end-to-end pipeline

The pipeline is an optional convenience; each command above remains usable
independently with explicit paths and parameters.

```powershell
$tools = 'C:\Path\To\Tools'
$entry = & "$tools\Get-TSxWIMfileFromInternet\Show-TSxESDFiles.ps1" -Language en-us -Architecture amd64 -Version 26H2 |
    Select-Object -First 1
$esd = $entry | & "$tools\Get-TSxWIMfileFromInternet\Invoke-TSxESDDownload.ps1" -OutputPath 'D:\Images'
$wim = $esd | & "$tools\Get-TSxWIMfileFromInternet\Convert-TSxESDtoWIM.ps1" -Index 1
$updates = & "$tools\Get-TSxWindowsUpdate\Get-TSxWindowsUpdateList.ps1" -OperatingSystem 'Windows 11 26H2' -Architecture x64 -IncludeCumulative -LatestOnly
$packages = $updates | & "$tools\Get-TSxWindowsUpdate\Save-TSxWindowsUpdate.ps1" -Path 'D:\Packages\Windows11'
$patchedWim = $wim | & "$tools\Get-TSxWindowsUpdate\Add-TSxUpdatesToImage.ps1" -UpdatePath $packages -Index 1 -TempPath 'E:\TSxTemp'
$vhdx = $patchedWim | & "$tools\Convert-TSxWIMToVHD\Convert-TSxWIM2VHD.ps1" `
    -DestinationFile 'E:\VirtualDisks\Windows11.vhdx' -Disklayout UEFI -TempPath 'E:\TSxTemp'
```

### Parameter behavior

- `-Verbose`: detailed progress and decision logging.
- `-WhatIf`: simulates actions protected by `ShouldProcess`.
- `-Force`: recreates current log file content and overwrites existing destination files during download.
- `-NoProgress`: suppresses native PowerShell progress bar output in standalone download runs.

### Update categories (list script)

- `-IncludeCumulative`: includes LCU updates.
- `-IncludeDotNet`: includes .NET Framework cumulative updates.
- `-IncludeSSU`: includes servicing stack updates (when separate).
- `-IncludeDefender`: includes Defender-related updates.
- `-IncludeEdge`: includes Edge-related updates.
- `-IncludePreview`: includes preview updates; by default previews are excluded.

Default offline servicing profile:

- Enabled by default: `-IncludeCumulative`, `-IncludeDotNet`, `-IncludeSSU`
- Disabled by default: `-IncludeDefender`, `-IncludeEdge`, `-IncludePreview`

### Typical operational recommendations

- Start with `-WhatIf` in new environments.
- Use `-Force` only for known replacement scenarios.
- Capture output objects and archive logs for audit/change records.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7 on Windows
- Administrator privileges for all CLI scripts
- Internet access to `catalog.update.microsoft.com`

## Notes

- Catalog HTML structure can change over time. If parsing fails, review and update regex parsing logic.
- `-WhatIf` for list/search operations skips the web query by design and returns no catalog results.
