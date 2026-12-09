function Get-TSxLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, ValueFromPipelineByPropertyName = $true)]
        [Alias('FullName')]
        [ValidateNotNullOrEmpty()]
        [string]$FilePath,

        [ValidateRange(1, 2147483647)]
        [int]$Tail
    )

    process {
        $parameters = @{ LiteralPath = $FilePath; Encoding = 'UTF8'; ErrorAction = 'Stop' }
        if ($PSBoundParameters.ContainsKey('Tail')) { $parameters.Tail = $Tail }
        Get-Content @parameters
    }
}
