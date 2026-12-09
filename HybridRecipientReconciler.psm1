$privateFiles = Get-ChildItem -Path (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -File -ErrorAction Stop |
    Sort-Object -Property Name
foreach ($file in $privateFiles) {
    . $file.FullName
}

$publicFiles = Get-ChildItem -Path (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' -File -ErrorAction Stop |
    Sort-Object -Property Name
foreach ($file in $publicFiles) {
    . $file.FullName
}

Export-ModuleMember -Function @(
    'Connect-HybridRecipientEnvironment',
    'Disconnect-HybridRecipientEnvironment',
    'Invoke-HybridRecipientReconciliation'
)
