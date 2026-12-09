function Connect-HybridRecipientEnvironment {
    <#
    .SYNOPSIS
    Establishes configured on-premises Exchange and Exchange Online connections.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Tenant,

        [Parameter(Mandatory)]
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

        [System.Management.Automation.PSCredential]$OnPremisesCredential
    )

    $context = [pscustomobject]@{
        Tenant = $Tenant
        CloudEnvironment = $CloudEnvironment
        AuthenticationMethod = $AuthenticationMethod
        ApplicationId = $ApplicationId
        CertificateThumbprint = $CertificateThumbprint
        Certificate = $Certificate
        OnPremisesExchangeUri = $OnPremisesExchangeUri
        OnPremisesAuthentication = $OnPremisesAuthentication
        OnPremisesCredential = $OnPremisesCredential
        OnPremisesSession = $null
        OnPremisesProxyModule = $null
        PreExistingExchangeOnlineConnectionIds = @()
        ExchangeOnlineConnectionIds = @()
        OwnedOnPremises = $false
        OwnedExchangeOnline = $false
        OnPremisesConnected = $false
        ExchangeOnlineConnected = $false
    }
    try {
        Connect-HrrEnvironment -Configuration $context -Context $context
    } catch {
        Disconnect-HrrEnvironment -Context $context
        throw
    }
    return $context
}

function Disconnect-HybridRecipientEnvironment {
    <#
    .SYNOPSIS
    Disconnects only sessions created by Connect-HybridRecipientEnvironment.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)][psobject]$Context)

    process {
        Disconnect-HrrEnvironment -Context $Context
    }
}
