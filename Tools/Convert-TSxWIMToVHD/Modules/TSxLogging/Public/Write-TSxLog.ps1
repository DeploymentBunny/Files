function Write-TSxLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',

        [string]$LogFilePath,

        [switch]$WriteVerbose
    )

    if ([string]::IsNullOrWhiteSpace($LogFilePath)) {
        $LogFilePath = $script:LogFilePath
    }
    if ([string]::IsNullOrWhiteSpace($LogFilePath)) {
        throw 'Specify -LogFilePath or initialize a log with Start-TSxLog.'
    }

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFilePath)
    $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($fullPath))
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $lines = @($Message -split '\r\n|\n|\r' | ForEach-Object { '[{0}] [{1}] {2}' -f $timestamp, $Level, $_ })
    [System.IO.File]::AppendAllText($fullPath, (($lines -join [Environment]::NewLine) + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($true)))

    if ($WriteVerbose -or $VerbosePreference -eq 'Continue') {
        foreach ($line in $lines) { Write-Verbose $line }
    }
}
