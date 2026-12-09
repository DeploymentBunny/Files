$functionFiles = @()

foreach ($functionFile in $functionFiles) {
    . (Join-Path (Join-Path $PSScriptRoot 'Public') $functionFile)
}
