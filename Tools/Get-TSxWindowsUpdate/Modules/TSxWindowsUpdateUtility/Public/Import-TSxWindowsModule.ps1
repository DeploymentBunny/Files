function Import-TSxWindowsModule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Name
    )

    $parameters = @{
        Name        = $Name
        ErrorAction = 'Stop'
    }
    if ($PSVersionTable.PSVersion.Major -eq 7) {
        $parameters.UseWindowsPowerShell = $true
    }

    Import-Module @parameters
}
