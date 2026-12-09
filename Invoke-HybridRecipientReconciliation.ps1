[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateSet('Report', 'WhatIf', 'Remediate')]
    [string]$Mode = 'Report',

    [Parameter(Mandatory)]
    [string]$Tenant,

    [ValidateSet('Commercial', 'GCC', 'GCCHigh', 'DoD')]
    [string]$CloudEnvironment = 'Commercial',

    [ValidateSet('Certificate', 'ManagedIdentity', 'Interactive', 'DeviceCode')]
    [string]$AuthenticationMethod = 'Interactive',

    [string]$ApplicationId,
    [string]$CertificateThumbprint,
    [System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
    [string]$OnPremisesExchangeUri,

    [ValidateSet('Negotiate', 'Kerberos', 'Basic')]
    [string]$OnPremisesAuthentication = 'Negotiate',

    [System.Management.Automation.PSCredential]$OnPremisesCredential,
    [string]$DomainController,
    [string]$SearchBase,
    [string]$RemoteRoutingDomain,
    [bool]$AutoDiscoverRemoteRoutingDomain = $true,

    [string[]]$ExcludeOnPremisesDiscoveryType = @(),
    [string[]]$ExcludeExchangeOnlineDiscoveryType = @(),
    [string[]]$ExcludeComparisonType = @(),
    [string[]]$ExcludeReportingType = @(),
    [string[]]$ExcludeRemediationType = @(),
    [string[]]$ExcludeObjectCreationType = @(),

    [switch]$CreateMissingOnPremObjects,
    [switch]$FixExchangeGuid,
    [switch]$FixRemoteRoutingAddress,
    [switch]$FixAll,
    [switch]$ConfirmRemediation,
    [ValidateSet('OnPremises', 'ExchangeOnline', 'Automatic')]
    [string]$RemediationAuthority = 'OnPremises',

    [ValidateSet('HTML', 'CSV', 'Both')]
    [string]$ReportFormat = 'Both',
    [string]$OutputPath = (Join-Path $PSScriptRoot 'Reports'),
    [switch]$SeparateScenarioCsv,
    [bool]$IncludeTimestamp = $true,
    [string]$LogPath = (Join-Path $PSScriptRoot 'Logs/HybridRecipientReconciler.jsonl'),
    [ValidateSet('Error', 'Warning', 'Information', 'Verbose')]
    [string]$LogLevel = 'Information',
    [string]$FailureNotificationScript
)

$modulePath = Join-Path $PSScriptRoot 'HybridRecipientReconciler.psd1'
try {
    Import-Module $modulePath -Force -ErrorAction Stop
    $parameters = @{}
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -ne 'WhatIf' -and $entry.Key -ne 'Confirm') {
            $parameters[$entry.Key] = $entry.Value
        }
    }
    if ($WhatIfPreference) {
        $parameters.WhatIf = $true
    }
    if ($PSBoundParameters.ContainsKey('Confirm')) {
        $parameters.Confirm = $Confirm
    }
    $result = Invoke-HybridRecipientReconciliation @parameters
    if ($result.RemediationFailures -gt 0 -or $result.RetrievalErrorCount -gt 0 -or
        (-not $result.DirectoryLookupAvailable -and @($result.Records | Where-Object { $_.Online -and -not $_.OnPrem }).Count -gt 0)) {
        exit 2
    }
    exit 0
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
