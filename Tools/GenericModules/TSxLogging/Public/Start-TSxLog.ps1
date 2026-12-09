function Start-TSxLog {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$FilePath,

        [switch]$Force
    )

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FilePath)
    $directory = [System.IO.Path]::GetDirectoryName($fullPath)
    $null = [System.IO.Directory]::CreateDirectory($directory)
    if ($Force -and [System.IO.File]::Exists($fullPath) -and $PSCmdlet.ShouldProcess($fullPath, 'Clear log')) {
        [System.IO.File]::WriteAllText($fullPath, '', (New-Object System.Text.UTF8Encoding($true)))
    }
    if (-not [System.IO.File]::Exists($fullPath)) {
        $stream = [System.IO.File]::Open($fullPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $stream.Dispose()
    }
    $script:LogFilePath = $fullPath
}
