function Remove-TSxLog {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory = $true, ValueFromPipelineByPropertyName = $true)]
        [Alias('FullName')]
        [ValidateNotNullOrEmpty()]
        [string]$FilePath
    )

    process {
        if ($PSCmdlet.ShouldProcess($FilePath, 'Remove log')) {
            Remove-Item -LiteralPath $FilePath -ErrorAction Stop -Confirm:$false
        }
    }
}
