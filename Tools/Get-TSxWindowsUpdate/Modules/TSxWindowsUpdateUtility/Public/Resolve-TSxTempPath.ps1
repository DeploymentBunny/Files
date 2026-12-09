function Resolve-TSxTempPath {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $Path = if ([string]::IsNullOrWhiteSpace($env:TEMP)) {
            [System.IO.Path]::GetTempPath()
        }
        else {
            $env:TEMP
        }
    }

    $resolvedPath = [System.IO.Path]::GetFullPath($Path.Trim())
    if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
        throw "TempPath must be a directory, not a file: $resolvedPath"
    }
    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Container)) {
        $null = [System.IO.Directory]::CreateDirectory($resolvedPath)
    }

    return (Get-Item -LiteralPath $resolvedPath -ErrorAction Stop).FullName
}
