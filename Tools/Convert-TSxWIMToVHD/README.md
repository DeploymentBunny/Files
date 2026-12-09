# Convert-TSxWIMToVHD CLI

Converts an existing WIM image into a bootable VHD/VHDX. This CLI remains
usable independently of ESD downloading and Windows Update patching.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7 on Windows
- An elevated PowerShell session
- DISM and Storage modules, plus Hyper-V management tools
- Enough free space for the selected image and virtual disk

No files from the other tools are required. Logs remain under
`%TEMP%\Convert-TSxWIMToVHD`. `-TempPath` controls
transient working files, not logs or the final VHD/VHDX destination.
The bundled `Modules\TSxLogging` module writes UTF-8 entries in the format
`[yyyy-MM-dd HH:mm:ss.fff] [INFO] message`. DISM writes its own separate
`<script-name>.dism.log` in the same log folder. Diagnostic logging also
occurs during `-WhatIf`.

The tool also contains an initially empty `Modules\TSxWIMToVHDUtility`
module for future tool-specific functions. No script functions have been moved
into it yet.

## Convert a WIM directly

```powershell
.\Convert-TSxWIM2VHD.ps1 `
    -Sourcefile 'D:\Images\Server.wim' `
    -DestinationFile 'E:\VirtualDisks\Server.vhdx' `
    -Disklayout UEFI `
    -Index 2 `
    -TempPath 'E:\TSxTemp'
```

The traditional `-Sourcefile` parameter remains supported. `-WhatIf` previews
the conversion without creating or replacing a virtual disk; use
`-RemoveOldVHD` explicitly when replacing an existing destination.

## Use in a pipeline

A WIM path from the ESD or update stages can be piped in. The destination and
disk layout are still required:

```powershell
$patchedWim | .\Convert-TSxWIM2VHD.ps1 `
    -DestinationFile 'E:\VirtualDisks\Windows.vhdx' `
    -Disklayout UEFI `
    -TempPath 'E:\TSxTemp'
```

The converter returns the destination path as a string. Specify `-Index` when
the desired image is not index 1. An object with `Path` and `ImageIndex`
properties is also accepted.
