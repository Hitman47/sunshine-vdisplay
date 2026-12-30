[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$CaptureDirectory,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Label,

    [string]$Notes
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$resolvedDirectory = (Resolve-Path -LiteralPath $CaptureDirectory).Path
$markerPath = Join-Path $resolvedDirectory 'markers.csv'
$row = [pscustomobject]@{
    Timestamp = (Get-Date).ToString('o')
    UtcTimestamp = (Get-Date).ToUniversalTime().ToString('o')
    Label = ($Label -replace '[\r\n]+', ' ').Trim()
    Notes = ($Notes -replace '[\r\n]+', ' ').Trim()
    ProcessId = $PID
}

if (Test-Path -LiteralPath $markerPath) {
    $row | Export-Csv -LiteralPath $markerPath -NoTypeInformation -Append -Encoding utf8
}
else {
    $row | Export-Csv -LiteralPath $markerPath -NoTypeInformation -Encoding utf8
}

Write-Host ('Marker recorded: {0} [{1}]' -f $row.Timestamp, $row.Label)
