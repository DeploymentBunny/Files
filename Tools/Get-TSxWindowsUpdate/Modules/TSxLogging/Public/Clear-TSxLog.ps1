function Clear-TSxLog {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory = $true, ValueFromPipelineByPropertyName = $true)]
        [Alias('FullName')]
        [ValidateNotNullOrEmpty()]
        [string]$FilePath
    )

    process {
        if ($PSCmdlet.ShouldProcess($FilePath, 'Clear log')) {
            Clear-Content -LiteralPath $FilePath -ErrorAction Stop -Confirm:$false
        }
    }
}
