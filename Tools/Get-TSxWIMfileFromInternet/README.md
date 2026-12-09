# ESD Download Tools - Simple User Guide

This folder contains small scripts that help you:

- See available Windows installation files (ESD)
- Inspect which images exist inside an ESD file
- Download the file you want
- Convert ESD to WIM format now or later
- Refresh the Microsoft catalog list
- Use all the scripts from a Windows Forms interface

This guide is written for non-IT staff and uses copy/paste examples.

## What you need before you start

- Windows PC with internet access
- Windows PowerShell 5.1 or PowerShell 7 on Windows
- Permission to download large files
- Enough free disk space (10 GB or more recommended)

All CLI scripts require an elevated PowerShell session. The Windows Forms UI is
unchanged and currently remains Windows PowerShell 5.1-only.

DISM is required for inspection and conversion (normally included in Windows).
No files from the other tools are required.

## Files in this folder

- Show-TSxESDFiles.ps1: Lists available ESD files
- Get-TSxESDInfo.ps1: Shows which image indexes exist inside an ESD file
- Invoke-TSxESDDownload.ps1: Downloads selected ESD
- Convert-TSxESDtoWIM.ps1: Converts an existing ESD file to WIM
- Update-TSxESDCatalogs.ps1: Updates local catalog XML files used by the list command
- Get-TSxWIMfileFromInternetUI.ps1: Windows Forms interface for the scripts above

## First-time setup

1. Open PowerShell.
2. Go to this folder:

~~~powershell
Set-Location "C:\Path\To\Get-TSxWIMfileFromInternet"
~~~

3. If script execution is blocked, run this once in the same window:

~~~powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
~~~

## Graphical interface

Start the interface with:

~~~powershell
.\Get-TSxWIMfileFromInternetUI.ps1
~~~

The interface can update catalogs, filter and select an ESD, download it,
inspect its image indexes, and convert selected or all indexes to WIM. Long
operations run in the background so the window remains responsive. Run the
interface as Administrator to enable downloading, inspection, and conversion.
The first run needs a catalog refresh if there are no local catalog files.

## Typical workflow

1. Refresh the catalog list (optional but recommended).
2. List available ESD files.
3. Filter to the one you need.
4. Optional: Inspect image indexes inside the ESD file.
5. Download it.
6. Optional: Convert to WIM now or later.

---

## 1) Refresh catalog list

Use this to get the latest available media entries.

~~~powershell
.\Update-TSxESDCatalogs.ps1
~~~

If successful, it shows a table with catalog file names and paths.

## 2) List available ESD files

Show everything:

~~~powershell
.\Show-TSxESDFiles.ps1
~~~

Show only English, 64-bit:

~~~powershell
.\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64
~~~

Show Windows 11 24H2 entries:

~~~powershell
.\Show-TSxESDFiles.ps1 -Version 24H2
~~~

Show Windows 11 26H2 entries:

~~~powershell
.\Show-TSxESDFiles.ps1 -Version 26H2
~~~

Output as JSON (for integrations):

~~~powershell
.\Show-TSxESDFiles.ps1 -AsJson
~~~

## 3) Download an ESD file

Downloads use the Windows Background Intelligent Transfer Service (BITS) when available.
This is usually better for large files and unstable connections. If BITS is not available,
the script falls back to the normal PowerShell web download method.

### Simple direct URL download

~~~powershell
.\Invoke-TSxESDDownload.ps1 -Url "https://example.com/install.esd"
~~~

### Download first matching file from catalog

~~~powershell
$choice = .\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64 -Version 24H2 | Select-Object -First 1
$choice | .\Invoke-TSxESDDownload.ps1 -OutputPath "C:\Temp\ESD"
~~~

### Force overwrite if file already exists

~~~powershell
$choice | .\Invoke-TSxESDDownload.ps1 -OutputPath "C:\Temp\ESD" -Force
~~~

Download behavior when file already exists:

- If local and remote file sizes are the same, download is skipped.
- If sizes are different, the file is downloaded again.
- Use -Force to always overwrite and download again.

To see these decisions while running, use -Verbose:

~~~powershell
$choice | .\Invoke-TSxESDDownload.ps1 -OutputPath "C:\Temp\ESD" -Verbose
~~~

## 4) Inspect images inside an ESD file

Use this to see which image indexes exist before converting to WIM.

~~~powershell
.\Get-TSxESDInfo.ps1 -EsdPath "C:\Temp\ESD\install.esd"
~~~

Use downloaded output directly:

~~~powershell
$download = .\Invoke-TSxESDDownload.ps1 -Url "https://example.com/install.esd"
$download | .\Get-TSxESDInfo.ps1
~~~

## 5) Convert ESD to WIM (optional)

Use this only if you need WIM format.
The script now shows a progress bar during conversion. Add -Verbose if you also want status messages for each exported image.
The converter returns the resulting WIM path directly, so it can be passed on in a pipeline or assigned to a variable.

Convert a file later from its ESD path:

~~~powershell
.\Convert-TSxESDtoWIM.ps1 -EsdPath "C:\Temp\ESD\install.esd" -WimPath "C:\Temp\ESD\install.wim"
~~~

Convert only selected image indexes:

~~~powershell
.\Convert-TSxESDtoWIM.ps1 -EsdPath "C:\Temp\ESD\install.esd" -WimPath "C:\Temp\ESD\install.wim" -Index 1,2,3
~~~

Convert directly from downloaded output:

~~~powershell
$download = $choice | .\Invoke-TSxESDDownload.ps1 -OutputPath "C:\Temp\ESD"
$download | .\Convert-TSxESDtoWIM.ps1 -Verbose
~~~

The download result is a PowerShell object with a `DownloadedPath`. Conversion
returns a WIM path that can optionally be passed to another tool. Each script
still works on its own with explicit paths.

~~~powershell
$entry = .\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64 -Version 26H2 |
    Select-Object -First 1
$esd = $entry | .\Invoke-TSxESDDownload.ps1 -OutputPath 'D:\Images'
$wim = $esd | .\Convert-TSxESDtoWIM.ps1 -Index 1
~~~

## Useful filters (plain language)

- Language: en-us, sv-se, de-de, etc.
- Architecture: amd64 (most common), arm64
- Version: 22H2, 23H2, 24H2, 25H2, 26H2, build number, etc.
- OSLicense: Retail or Volume

Example:

~~~powershell
.\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64 -OSLicense Retail
~~~

## Where files are saved

Default download folder:

- Downloads subfolder under this tool folder

If you set OutputPath, files are saved there instead.

Log files are saved here for all scripts:

- `%TEMP%\Get-TSxWIMfileFromInternet`

Each script writes to its own log file (for example, Invoke-TSxESDDownload.log and Convert-TSxESDtoWIM.log).
The bundled `Modules\TSxLogging` module writes UTF-8 entries in the format
`[yyyy-MM-dd HH:mm:ss.fff] [INFO] message`, with `WARN` and `ERROR` levels
where applicable. DISM writes its own `dism.log` separately. Diagnostic
logging also occurs during `-WhatIf`.

The tool also contains an initially empty `Modules\TSxWIMfileFromInternetUtility`
module for future tool-specific functions. No script functions have been moved
into it yet.

## Safety tips

- Download only from trusted sources.
- Keep enough free disk space before starting.
- Do not close PowerShell while a large download is running.
- Use -Force only when you really want to overwrite existing files.

## Troubleshooting

Script blocked:

~~~powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
~~~

No results found:

- Run Update-TSxESDCatalogs.ps1 first
- Remove some filters and try again

Download fails:

- Check internet connection
- Check URL is valid
- Try again with a different output folder

WIM conversion fails:

- Run PowerShell as Administrator
- Verify there is enough free disk space

ESD info read fails:

- Run PowerShell as Administrator
- If mounted image health check times out, the script will warn and continue

## Quick copy/paste examples

List and choose manually:

~~~powershell
$all = .\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64
$all | Format-Table OperatingSystem, OSVersion, OSLanguageCode, OSActivation, FileName -AutoSize
~~~

Download selected row number 2:

~~~powershell
$all = .\Show-TSxESDFiles.ps1 -Language en-us -Architecture amd64
$selected = $all | Select-Object -Index 1
$selected | .\Invoke-TSxESDDownload.ps1 -OutputPath "C:\Temp\ESD"
~~~

Update catalogs then export list as JSON:

~~~powershell
.\Update-TSxESDCatalogs.ps1
.\Show-TSxESDFiles.ps1 -AsJson | Out-File "C:\Temp\esd-list.json" -Encoding utf8
~~~

Inspect indexes and then convert only one image:

~~~powershell
$info = .\Get-TSxESDInfo.ps1 -EsdPath "C:\Temp\ESD\install.esd"
$info | Format-Table ImageIndex, ImageName, ImageDescription -AutoSize
.\Convert-TSxESDtoWIM.ps1 -EsdPath "C:\Temp\ESD\install.esd" -Index 1
~~~

Update catalogs, download a filtered ESD, inspect it, then convert index 6:

~~~powershell
.\Update-TSxESDCatalogs.ps1
$esddata = .\Show-TSxESDFiles.ps1 -Architecture amd64 -Version 25H2 -Language en-us -OSLicense Volume
$esdfile = .\Invoke-TSxESDDownload.ps1 -Url $esddata.FilePath -FileName C:\Temp\($esddata.FileName)
.\Get-TSxESDInfo.ps1 -EsdPath $esdfile.DownloadedPath
.\Convert-TSxESDtoWIM.ps1 -EsdPath $esdfile.DownloadedPath -Index 6
~~~

What each line does:

1. `.\Update-TSxESDCatalogs.ps1`
	Refreshes the local catalog XML files so your search results are current.
2. `$esddata = .\Show-TSxESDFiles.ps1 -Architecture amd64 -Version 25H2 -Language en-us -OSLicense Volume`
	Queries the catalog for 64-bit (`amd64`) Windows `25H2`, language `en-us`, and `Volume` license media, then stores the matching result object(s) in `$esddata`.
3. `$esdfile = .\Invoke-TSxESDDownload.ps1 -Url $esddata.FilePath -FileName C:\Temp\($esddata.FileName)`
	Downloads the ESD from the URL in `FilePath` and saves it using the name from `FileName` under `C:\Temp`, then stores the download result in `$esdfile`.
4. `.\Get-TSxESDInfo.ps1 -EsdPath $esdfile.DownloadedPath`
	Reads the downloaded ESD and shows the available image indexes, names, and metadata.
5. `.\Convert-TSxESDtoWIM.ps1 -EsdPath $esdfile.DownloadedPath -Index 6`
	Converts only image index `6` from the downloaded ESD into WIM format.

## Version

Guide date: 2026-11-27
