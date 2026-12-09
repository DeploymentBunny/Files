function Assert-TSxCliEnvironment {
    [CmdletBinding()]
    param()

    $version = $PSVersionTable.PSVersion
    $isSupportedVersion = ($version.Major -eq 5 -and $version.Minor -eq 1) -or $version.Major -eq 7
    if (-not $isSupportedVersion) {
        throw 'These scripts require Windows PowerShell 5.1 or PowerShell 7.'
    }
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        throw 'These scripts require Windows.'
    }

    Assert-TSxAdministrator
}
