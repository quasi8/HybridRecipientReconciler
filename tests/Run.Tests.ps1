$ErrorActionPreference = 'Stop'
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'HybridRecipientReconciler.psd1'
Import-Module $modulePath -Force
$module = Get-Module HybridRecipientReconciler

function Assert-Equal {
    param([object]$Actual,[object]$Expected,[string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected '$Expected'; got '$Actual')."
    }
}

& $module {
    $script:HrrProgressEvents = [System.Collections.Generic.List[object]]::new()
    function Write-Progress {
        [CmdletBinding()]
        param(
            [int]$Id,
            [string]$Activity,
            [string]$Status,
            [int]$PercentComplete,
            [switch]$Completed
        )
        $script:HrrProgressEvents.Add([pscustomobject]@{
            Id = $Id
            Activity = $Activity
            Status = $Status
            PercentComplete = $PercentComplete
            Completed = [bool]$Completed
        })
    }

    function New-TestRecipient {
        param(
            [string]$Side,
            [string]$ExternalId,
            [string]$Smtp,
            [string]$Alias,
            [string]$Guid,
            [string]$Details = 'UserMailbox',
            [string]$DisplayName = 'Alex Example'
        )
        $raw = [pscustomobject]@{
            ExternalDirectoryObjectId = $ExternalId
            PrimarySmtpAddress = $Smtp
            Alias = $Alias
            ExchangeGuid = $Guid
            RecipientTypeDetails = $Details
            RecipientType = 'UserMailbox'
            DisplayName = $DisplayName
        }
        ConvertTo-HrrSnapshot -Recipient $raw -Side $Side
    }

    $local = New-TestRecipient OnPremises 'local-id' 'alex@example.com' 'alex' '11111111-1111-1111-1111-111111111111' 'RemoteUserMailbox'
    $cloud = New-TestRecipient ExchangeOnline 'cloud-id' 'ALEX@EXAMPLE.COM' 'ALEX' '11111111-1111-1111-1111-111111111111'
    $result = @(Get-HrrCorrelations -OnPrem @($local) -Online @($cloud))
    Assert-Equal $result.Count 2 'Conflicting strong identities must not correlate on SMTP'
    Assert-Equal $result[0].IdentityConflict 'ExternalDirectoryObjectId' 'Strong identity conflict must be retained'

    $local = New-TestRecipient OnPremises 'same-id' 'alex@example.com' 'alex' '11111111-1111-1111-1111-111111111111' 'RemoteUserMailbox'
    $cloud = New-TestRecipient ExchangeOnline 'same-id' 'ALEX@EXAMPLE.COM' 'ALEX' '11111111-1111-1111-1111-111111111111'
    $result = @(Get-HrrCorrelations -OnPrem @($local) -Online @($cloud))
    Assert-Equal $result[0].MatchMethod 'ExternalDirectoryObjectId' 'Correlation must prefer ExternalDirectoryObjectId'

    $adIdLocal = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=AD ID User,OU=Users,DC=example,DC=com'
        PrimarySmtpAddress = 'ad-id@example.com'
        Alias = 'ad-id'
        RecipientTypeDetails = 'RemoteUserMailbox'
        RecipientType = 'UserMailbox'
    }) -Side OnPremises
    $adIdOnline = New-TestRecipient ExchangeOnline 'cloud-ad-id' 'ad-id@example.com' 'ad-id' `
        '44444444-4444-4444-4444-444444444444'
    $adIdObject = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=AD ID User,OU=Users,DC=example,DC=com'
        ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
        'msDS-ExternalDirectoryObjectId' = 'CLOUD-AD-ID'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($adIdOnline) -DirectoryObjects @($adIdObject))
    Assert-Equal $result[0].MatchMethod 'ADExternalDirectoryObjectId' `
        'A matching AD ExternalDirectoryObjectId must establish correlation'
    Assert-Equal $result[0].MatchConfidence 'High' 'A verified AD ExternalDirectoryObjectId must have high confidence'

    $conflictingAdIdObject = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=AD ID User,OU=Users,DC=example,DC=com'
        ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
        'msDS-ExternalDirectoryObjectId' = 'different-cloud-id'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($adIdOnline) `
        -DirectoryObjects @($conflictingAdIdObject))
    Assert-Equal $result[0].IdentityConflict 'ADExternalDirectoryObjectId' `
        'A conflicting AD ExternalDirectoryObjectId must block lower-priority correlation'

    $cloudObjectId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    $prefixedOnline = New-TestRecipient ExchangeOnline $cloudObjectId 'different@example.com' 'different' `
        '44444444-4444-4444-4444-444444444444'
    $prefixedAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $adIdLocal.DistinguishedName
        ObjectClass = @('top', 'person', 'user')
        'msDS-ExternalDirectoryObjectId' = "User_$cloudObjectId"
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($prefixedOnline) -DirectoryObjects @($prefixedAd))
    Assert-Equal $result[0].MatchMethod 'ADExternalDirectoryObjectId' `
        'A User-prefixed AD ID must correlate by GUID even when SMTP and alias differ'
    Assert-Equal (Compare-HrrPair $result[0]).OnPremADExternalDirectoryObjectId "user_$cloudObjectId" `
        'Internal records must retain the AD attribute including its prefix'
    Assert-Equal (Get-HrrReportRow (Compare-HrrPair $result[0])).OnPremADExternalDirectoryObjectId $cloudObjectId `
        'Report rows must display the GUID without the User prefix'
    $directIdLocal = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $adIdLocal.DistinguishedName
        ExternalDirectoryObjectId = $cloudObjectId
        RecipientTypeDetails = 'RemoteUserMailbox'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($directIdLocal) -Online @($prefixedOnline) -DirectoryObjects @($prefixedAd))
    Assert-Equal $result[0].MatchMethod 'ExternalDirectoryObjectId' `
        'A matching prefixed AD ID must not conflict with a direct Exchange ID match'
    $adMatch = Get-HrrAdObjectMatch -Recipient $prefixedOnline -DirectoryObjects @($prefixedAd)
    Assert-Equal $adMatch.MatchMethod 'ADExternalDirectoryObjectId' `
        'Provisioning assessment must match User-prefixed AD IDs'
    $bareAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Duplicate,OU=Users,DC=example,DC=com'
        'msDS-ExternalDirectoryObjectId' = $cloudObjectId
    }) -Side OnPremises
    $adIndex = New-HrrAdObjectIndex -DirectoryObjects @($prefixedAd, $bareAd)
    $indexedMatch = Get-HrrAdObjectMatch -Recipient $prefixedOnline -DirectoryObjects @($prefixedAd, $bareAd) -DirectoryIndex $adIndex
    Assert-Equal $indexedMatch.Objects.Count 2 'Indexed AD matching must preserve ambiguity across prefixed and bare IDs'
    Assert-Equal $indexedMatch.Objects[0].DistinguishedName $prefixedAd.DistinguishedName `
        'Indexed AD matches must retain directory order'
    $proxyAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Proxy,DC=example,DC=com'
        mail = 'other@example.com'
        proxyAddresses = @('SMTP:ad-id@example.com', 'smtp:ad-id@example.com')
    }) -Side OnPremises
    $proxyIndex = New-HrrAdObjectIndex -DirectoryObjects @($proxyAd)
    $proxyMatch = Get-HrrAdObjectMatch -Recipient $adIdOnline -DirectoryObjects @($proxyAd) -DirectoryIndex $proxyIndex
    Assert-Equal $proxyMatch.MatchMethod 'ADPrimarySmtpAddress' 'Indexed AD matching must find SMTP proxies'
    Assert-Equal $proxyMatch.Objects.Count 1 'Multiple matching values on one AD object must not create ambiguity'
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($prefixedOnline) `
        -DirectoryObjects @($prefixedAd, $bareAd))
    Assert-Equal $result[0].IdentityConflict 'DuplicateADExternalDirectoryObjectId' `
        'Prefixed and unprefixed duplicates must remain ambiguous'

    $sameSmtpOnline = New-TestRecipient ExchangeOnline $cloudObjectId 'ad-id@example.com' 'ad-id' `
        '44444444-4444-4444-4444-444444444444'
    $wrongPrefixedAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $adIdLocal.DistinguishedName
        'msDS-ExternalDirectoryObjectId' = 'User_ffffffff-ffff-ffff-ffff-ffffffffffff'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($sameSmtpOnline) -DirectoryObjects @($wrongPrefixedAd))
    Assert-Equal $result[0].IdentityConflict 'ADExternalDirectoryObjectId' `
        'A different prefixed GUID must block SMTP correlation'
    $wrongTypeAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $adIdLocal.DistinguishedName
        'msDS-ExternalDirectoryObjectId' = "Group_$cloudObjectId"
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($sameSmtpOnline) -DirectoryObjects @($wrongTypeAd))
    Assert-Equal $result[0].IdentityConflict 'ADExternalDirectoryObjectId' `
        'A Group-prefixed ID must not match a mailbox'
    $unknownPrefixAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $adIdLocal.DistinguishedName
        'msDS-ExternalDirectoryObjectId' = "Other_$cloudObjectId"
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($sameSmtpOnline) -DirectoryObjects @($unknownPrefixAd))
    Assert-Equal $result[0].IdentityConflict 'ADExternalDirectoryObjectId' `
        'Unrecognized prefixes must not be stripped'
    Assert-Equal (@(Get-HrrAdExternalIdSearchValues (New-TestRecipient ExchangeOnline 'not-a-guid' '' '' '' )).Count) 1 `
        'Malformed IDs must not gain a prefixed search alternative'

    $groupLocal = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Group,OU=Groups,DC=example,DC=com'
        RecipientTypeDetails = 'MailUniversalSecurityGroup'
    }) -Side OnPremises
    $groupOnline = New-TestRecipient ExchangeOnline $cloudObjectId 'group@example.com' 'group' '' 'MailUniversalSecurityGroup'
    $groupAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $groupLocal.DistinguishedName
        ObjectClass = 'group'
        'msDS-ExternalDirectoryObjectId' = "Group_$cloudObjectId"
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($groupLocal) -Online @($groupOnline) -DirectoryObjects @($groupAd))
    Assert-Equal $result[0].MatchMethod 'ADExternalDirectoryObjectId' `
        'A Group-prefixed AD ID must correlate with a group'
    Assert-Equal (Get-HrrReportRow (Compare-HrrPair $result[0])).OnPremADExternalDirectoryObjectId $cloudObjectId `
        'Report rows must display the GUID without the Group prefix'
    Assert-Equal (ConvertTo-HrrDisplayAdExternalId 'User_not-a-guid') 'User_not-a-guid' `
        'Malformed prefixed IDs must remain visible'
    Assert-Equal (ConvertTo-HrrDisplayAdExternalId "Other_$cloudObjectId") "Other_$cloudObjectId" `
        'Unknown prefixes must remain visible'
    $wrongFamilyLocal = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = $groupLocal.DistinguishedName
        RecipientTypeDetails = 'RemoteUserMailbox'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($wrongFamilyLocal) -Online @($groupOnline) -DirectoryObjects @($groupAd))
    Assert-Equal $result[0].MatchConfidence 'None' `
        'An AD ID match must not bypass recipient family compatibility'

    $script:HrrRequestedAdProperties = @()
    $script:HrrObservedAdFilter = $null
    function Get-ADObject {
        [CmdletBinding()]
        param([string]$LDAPFilter,[string[]]$Properties,[string]$Server,[string]$SearchBase)
        $script:HrrRequestedAdProperties = $Properties
        $script:HrrObservedAdFilter = $LDAPFilter
        [pscustomobject]@{
            DistinguishedName = 'CN=AD ID User,OU=Users,DC=example,DC=com'
            ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
            'msDS-ExternalDirectoryObjectId' = 'cloud-ad-id'
        }
    }
    $adInventory = Get-HrrDirectoryInventory -Online @($adIdOnline)
    Assert-Equal $adInventory.Objects[0].ADExternalDirectoryObjectId 'cloud-ad-id' `
        'AD inventory must normalize and retain msDS-ExternalDirectoryObjectId'
    Assert-Equal ($script:HrrRequestedAdProperties -contains 'msDS-ExternalDirectoryObjectId') $true `
        'AD inventory must request msDS-ExternalDirectoryObjectId when the optional AD cmdlet exists'
    Assert-Equal ($script:HrrObservedAdFilter.Contains('msDS-ExternalDirectoryObjectId=cloud-ad-id')) $true `
        'AD inventory must be able to find a directory object by its external directory ID'
    $null = Get-HrrDirectoryInventory -Online @($prefixedOnline, $groupOnline) -OnPrem @($adIdLocal)
    Assert-Equal ($script:HrrObservedAdFilter.Contains("msDS-ExternalDirectoryObjectId=user_$cloudObjectId")) $true `
        'AD lookup must include the User-prefixed GUID'
    Assert-Equal ($script:HrrObservedAdFilter.Contains("msDS-ExternalDirectoryObjectId=group_$cloudObjectId")) $true `
        'AD lookup must include the Group-prefixed GUID'
    Assert-Equal ($script:HrrObservedAdFilter.Contains("(distinguishedName=$($adIdLocal.DistinguishedName))")) $true `
        'AD lookup must include the on-premises distinguished name'
    Remove-Item Function:\Get-ADObject -ErrorAction Stop

    $distinctLocals = @(1..2 | ForEach-Object {
        ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
            ExternalDirectoryObjectId = $null
            DistinguishedName = "CN=User$_,DC=example,DC=com"
            Alias = "user$_"
            PrimarySmtpAddress = "user$_@example.com"
            RecipientTypeDetails = 'RemoteUserMailbox'
        })
    })
    $distinctClouds = @(1..2 | ForEach-Object {
        ConvertTo-HrrSnapshot -Side ExchangeOnline -Recipient ([pscustomobject]@{
            ExternalDirectoryObjectId = "cloud$_"
            Alias = "user$_"
            PrimarySmtpAddress = "user$_@example.com"
            RecipientTypeDetails = 'UserMailbox'
        })
    })
    $distinctAd = @(1..2 | ForEach-Object {
        ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
            DistinguishedName = "CN=User$_,DC=example,DC=com"
            'msDS-ExternalDirectoryObjectId' = "cloud$_"
        })
    })
    $distinctResults = @(Get-HrrCorrelations -OnPrem $distinctLocals -Online $distinctClouds -DirectoryObjects $distinctAd)
    Assert-Equal $distinctResults.Count 2 'Distinct on-premises DNs must not be collapsed into one identity'
    Assert-Equal (@($distinctResults | Where-Object { $_.MatchMethod -eq 'ADExternalDirectoryObjectId' -and $_.MatchConfidence -eq 'High' }).Count) 2 `
        'Distinct AD ID matches must not become false many-to-one conflicts'
    $distinctRows = @($distinctResults | ForEach-Object { Get-HrrReportRow (Compare-HrrPair $_) })
    Assert-Equal (@($distinctRows | Where-Object { $_.DiscrepancyType -like '*OnlyInExchangeOnline*' }).Count) 0 `
        'The report must not label distinct AD-correlated recipients as cloud-only'
    Assert-Equal (@($distinctRows | Where-Object { $_.DiscrepancyType -like '*ExchangeGuidMissingOnPremises*' }).Count) 2 `
        'Missing Exchange GUIDs must remain discrepancies after identity correlation'
    $fallbackIdentity = ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
        ExternalDirectoryObjectId = $null
        Guid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    })
    Assert-Equal $fallbackIdentity.Identity 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' `
        'A blank earlier property must not hide a usable on-premises identity'
    $unknownIdentity = ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
        ExternalDirectoryObjectId = $null
        PrimarySmtpAddress = 'user1@example.com'
        RecipientTypeDetails = 'RemoteUserMailbox'
    })
    $unknownResults = @(Get-HrrCorrelations -OnPrem @($unknownIdentity) -Online @($distinctClouds[0]))
    Assert-Equal $unknownResults[0].IdentityConflict 'MissingOnPremisesIdentity' `
        'An on-premises recipient without a stable identity must not be confidently correlated'
    Assert-Equal $unknownResults[0].MatchConfidence 'Ambiguous' `
        'Missing on-premises identity must block automatic matching'

    $duplicate = New-TestRecipient OnPremises 'same-id' 'alex@example.com' 'alex' '11111111-1111-1111-1111-111111111111' 'RemoteUserMailbox'
    $result = @(Get-HrrCorrelations -OnPrem @($local, $duplicate) -Online @($cloud))
    Assert-Equal $result[0].MatchConfidence 'Ambiguous' 'Duplicate strong identifiers must be ambiguous'

    $result = @(Get-HrrCorrelations -OnPrem @($local) -Online @($cloud, $cloud) -ProgressId 1)
    Assert-Equal $result.Count 3 'Many-to-one correlation must retain both cloud recipients and the unmatched local recipient'
    Assert-Equal ($result[0].IdentityConflict -eq 'ManyToOne' -and $result[1].IdentityConflict -eq 'ManyToOne') $true `
        'Every cloud recipient claiming the same on-premises identity must remain ambiguous'
    Assert-Equal (@($script:HrrProgressEvents | Where-Object { $_.Status -like 'Correlating Exchange Online recipients*' }).Count -gt 0) $true `
        'Correlation must report progress while matching cloud recipients'
    $correlationProgress = @($script:HrrProgressEvents | Where-Object { $_.Status -like 'Correlating Exchange Online recipients*' })
    Assert-Equal $correlationProgress[0].Status 'Correlating Exchange Online recipients 0 of 2...' `
        'Correlation progress must not count recipients before they are processed'
    Assert-Equal $correlationProgress[-1].Status 'Correlating Exchange Online recipients 2 of 2...' `
        'Correlation progress must report the final completed count'
    $script:HrrProgressEvents.Clear()

    $duplicateAd = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Duplicate,OU=Users,DC=example,DC=com'
        'msDS-ExternalDirectoryObjectId' = 'cloud-ad-id'
    }) -Side OnPremises
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($adIdOnline) `
        -DirectoryObjects @($adIdObject, $duplicateAd))
    Assert-Equal $result[0].IdentityConflict 'DuplicateADExternalDirectoryObjectId' `
        'Duplicate AD external directory IDs must remain ambiguous after indexing'

    $duplicateDn = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=AD ID User,OU=Users,DC=example,DC=com'
        'msDS-ExternalDirectoryObjectId' = 'other-id'
    }) -Side OnPremises
    $smtpOnlyOnline = New-TestRecipient ExchangeOnline '' 'ad-id@example.com' 'ad-id' `
        '44444444-4444-4444-4444-444444444444'
    $result = @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($smtpOnlyOnline) `
        -DirectoryObjects @($adIdObject, $duplicateDn))
    Assert-Equal $result[0].IdentityConflict 'AmbiguousADObjectMapping' `
        'Multiple directory objects with the same DN must remain ambiguous'

    $differentName = New-TestRecipient ExchangeOnline 'cloud-other' 'nobody@example.com' 'nobody' '22222222-2222-2222-2222-222222222222' 'UserMailbox' 'Alex Example'
    $result = @(Get-HrrCorrelations -OnPrem @($local) -Online @($differentName))
    Assert-Equal $result[0].MatchConfidence 'None' 'Display name alone must never correlate'

    $localGroup = New-TestRecipient OnPremises '' 'group@example.com' 'group' '' 'MailUniversalDistributionGroup'
    $localGroup.Identity = 'test-group'
    $onlineGroup = New-TestRecipient ExchangeOnline 'group-id' 'group@example.com' 'group' '' 'MailUniversalDistributionGroup'
    $groupRecord = Compare-HrrPair @(Get-HrrCorrelations -OnPrem @($localGroup) -Online @($onlineGroup))[0]
    Assert-Equal $groupRecord.ReconciliationStatus 'Match' `
        'A matching group must not require mailbox GUIDs or remote routing addresses'
    $onlineGroup.Alias = 'different'
    $groupRecord = Compare-HrrPair @(Get-HrrCorrelations -OnPrem @($localGroup) -Online @($onlineGroup))[0]
    Assert-Equal ($groupRecord.DiscrepancyType -contains 'AliasMismatch') $true `
        'Non-mailbox recipients must still report applicable discrepancies'
    $missingMailboxValues = Compare-HrrPair @(Get-HrrCorrelations -OnPrem @($adIdLocal) -Online @($adIdOnline))[0]
    Assert-Equal ($missingMailboxValues.DiscrepancyType -contains 'ExchangeGuidMissingOnPremises') $true `
        'Missing mailbox GUIDs must still be reported'
    Assert-Equal ($missingMailboxValues.DiscrepancyType -contains 'RemoteRoutingAddressMissingOnPremises') $true `
        'Missing remote mailbox routing addresses must still be reported'

    $badGuid = New-TestRecipient ExchangeOnline 'guid-test' 'guid@example.com' 'guid' 'not-a-guid'
    $snapshot = ConvertTo-HrrSnapshot -Recipient $badGuid.Raw -Side ExchangeOnline
    Assert-Equal $snapshot.ExchangeGuid 'INVALID:not-a-guid' 'Malformed GUID must be preserved as invalid'

    $route = Get-HrrRoutingDomain -Online $cloud -ConfiguredDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $route.Domain 'tenant.mail.onmicrosoft.com' 'Explicit routing domain must be accepted'
    $badRoute = Get-HrrRoutingDomain -Online $cloud -ConfiguredDomain 'bad domain'
    Assert-Equal ($null -eq $badRoute.Domain) $true 'Invalid routing domain must be rejected'

    $routingRaw = [pscustomobject]@{
        Alias = 'route-user'
        PrimarySmtpAddress = 'route-user@example.com'
        RecipientTypeDetails = 'UserMailbox'
        EmailAddresses = @('SMTP:route-user@example.com', 'smtp:route-user@tenant.mail.onmicrosoft.com')
    }
    $routingSnapshot = ConvertTo-HrrSnapshot -Recipient $routingRaw -Side ExchangeOnline
    $autoRoute = Get-HrrRoutingDomain -Online $routingSnapshot -ConfiguredDomain $null
    Assert-Equal $autoRoute.Domain 'tenant.mail.onmicrosoft.com' 'Auto discovery must normalize SMTP proxy prefixes'

    function Enable-RemoteMailbox {
        [CmdletBinding()]
        param([string]$Identity,[string]$RemoteRoutingAddress,[string]$Alias,[switch]$Shared,[switch]$Room,[switch]$Equipment)
    }
    function Set-RemoteMailbox {
        [CmdletBinding()]
        param([string]$Identity,[string]$Alias,[string]$PrimarySmtpAddress,[string[]]$EmailAddresses,
            [string]$RemoteRoutingAddress,[guid]$ExchangeGuid)
    }

    $onlineForProvisioning = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        ExternalDirectoryObjectId = 'cloud-uid'
        PrimarySmtpAddress = 'alex@example.com'
        UserPrincipalName = 'alex@example.com'
        Alias = 'alex'
        ExchangeGuid = '33333333-3333-3333-3333-333333333333'
        RecipientTypeDetails = 'UserMailbox'
        RecipientType = 'UserMailbox'
        EmailAddresses = @('SMTP:alex@example.com', 'smtp:alex@tenant.mail.onmicrosoft.com')
    }) -Side ExchangeOnline
    $record = Compare-HrrPair ([pscustomobject]@{
        OnPrem = $null; Online = $onlineForProvisioning; MatchMethod = $null
        MatchConfidence = 'None'; IdentityConflict = $null; Scenario = @('OnlyInExchangeOnline')
    })
    $adUser = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Alex,OU=Users,DC=example,DC=com'
        ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
        mail = 'alex@example.com'
        userPrincipalName = 'alex@example.com'
        mailNickname = 'alex'
        proxyAddresses = @('SMTP:alex@example.com')
    }) -Side OnPremises
    $inventory = [pscustomobject]@{ Available = $true; Objects = @($adUser); Source = 'Test'; Error = $null }
    Get-HrrProvisioningAssessment -Record $record -DirectoryInventory $inventory `
        -OnPremRecipients @() -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $record.AdProvisioningStatus 'ExistingADAccountEligibleForExchangeRecipientProvisioning' `
        'Suitable existing AD user should be eligible for recipient enablement'
    Assert-Equal $record.AdObjectStatus 'ExistingADAccountWithoutExchangeRecipient' `
        'Existing AD object classification must be reported separately'

    $conflictCases = @(
        @{ Field = 'PrimarySmtpAddress'; Value = 'ALEX@EXAMPLE.COM' }
        @{ Field = 'Alias'; Value = 'ALEX' }
        @{ Field = 'UserPrincipalName'; Value = 'ALEX@EXAMPLE.COM' }
        @{ Field = 'DistinguishedName'; Value = 'cn=alex,ou=users,dc=example,dc=com' }
        @{ Field = 'EmailAddresses'; Value = @('smtp:ALEX@example.com') }
    )
    foreach ($case in $conflictCases) {
        $localConflict = ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
            PrimarySmtpAddress = 'other@example.com'; Alias = 'other'; UserPrincipalName = 'other@example.com'
            DistinguishedName = 'CN=Other,DC=example,DC=com'; EmailAddresses = @('SMTP:other@example.com')
        })
        $localConflict.($case.Field) = $case.Value
        $conflictIndex = New-HrrOnPremRecipientIndex -Recipients @($localConflict)
        Assert-Equal (Test-HrrOnPremRecipientConflict -Index $conflictIndex -Online $onlineForProvisioning `
            -AdIdentity $adUser.DistinguishedName) $true "Indexed $($case.Field) conflicts must block provisioning"
    }
    $noConflict = ConvertTo-HrrSnapshot -Side OnPremises -Recipient ([pscustomobject]@{
        PrimarySmtpAddress = 'other@example.com'; Alias = 'other'; UserPrincipalName = 'other@example.com'
        DistinguishedName = 'CN=Other,DC=example,DC=com'; EmailAddresses = @('SMTP:other@example.com')
    })
    $noConflictIndex = New-HrrOnPremRecipientIndex -Recipients @($noConflict)
    Assert-Equal (Test-HrrOnPremRecipientConflict -Index $noConflictIndex -Online $onlineForProvisioning `
        -AdIdentity $adUser.DistinguishedName) $false 'Unrelated recipients must not conflict'
    $noConflict.PrimarySmtpAddress = $null
    $noConflictIndex = New-HrrOnPremRecipientIndex -Recipients @($noConflict)
    $noSmtpOnline = $onlineForProvisioning | Select-Object *
    $noSmtpOnline.PrimarySmtpAddress = $null
    Assert-Equal (Test-HrrOnPremRecipientConflict -Index $noConflictIndex -Online $noSmtpOnline `
        -AdIdentity $adUser.DistinguishedName) $true 'Missing primary SMTP comparisons must retain existing behavior'

    $noConflict.RemoteRoutingAddress = 'alex@tenant.mail.onmicrosoft.com'
    $noConflict.ExchangeGuid = $onlineForProvisioning.ExchangeGuid
    $conflictIndex = New-HrrOnPremRecipientIndex -Recipients @($noConflict)
    $conflictingRecipientRecord = Compare-HrrPair ([pscustomobject]@{
        OnPrem = $null; Online = $onlineForProvisioning; MatchMethod = $null
        MatchConfidence = 'None'; IdentityConflict = $null; Scenario = @('OnlyInExchangeOnline')
    })
    Get-HrrProvisioningAssessment -Record $conflictingRecipientRecord -DirectoryInventory $inventory `
        -OnPremRecipients @($noConflict) -OnPremIndex $conflictIndex -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $conflictingRecipientRecord.RemediationEligible $false 'Indexed routing and GUID conflicts must block provisioning'
    Assert-Equal ($conflictingRecipientRecord.RemediationChecks -contains 'Another on-premises recipient already uses the proposed remote routing address.') $true `
        'Indexed provisioning checks must retain routing conflicts'
    Assert-Equal ($conflictingRecipientRecord.RemediationChecks -contains 'An on-premises Exchange recipient already uses this Exchange GUID.') $true `
        'Indexed provisioning checks must retain GUID conflicts'
    Assert-Equal (Test-HrrOnPremOtherRecipient -Index $conflictIndex -Name 'ExchangeGuid' `
        -Value $onlineForProvisioning.ExchangeGuid -DistinguishedName $noConflict.DistinguishedName) $false `
        'A recipient must not conflict with itself during repair'
    Assert-Equal (Test-HrrOnPremOtherRecipient -Index $conflictIndex -Name 'ExchangeGuid' `
        -Value $onlineForProvisioning.ExchangeGuid -DistinguishedName 'CN=Different,DC=example,DC=com') $true `
        'A different recipient with the same GUID must block repair'
    Assert-Equal (Test-HrrOnPremOtherRecipient -Index $conflictIndex -Name 'RemoteRoutingAddress' `
        -Value 'alex@tenant.mail.onmicrosoft.com' -DistinguishedName 'CN=Different,DC=example,DC=com') $true `
        'A different recipient with the same route must block repair'

    $commandCache = @{}
    $firstCommand = Get-HrrAssessmentCommand -Name 'Enable-RemoteMailbox' -Cache $commandCache
    $secondCommand = Get-HrrAssessmentCommand -Name 'Enable-RemoteMailbox' -Cache $commandCache
    Assert-Equal ([object]::ReferenceEquals($firstCommand, $secondCommand)) $true `
        'Assessment must reuse a resolved command within a run'
    Assert-Equal $commandCache.Count 1 'Assessment must cache each command by name'
    Assert-Equal ($null -eq (Get-HrrAssessmentCommand -Name 'Enable-HrrUnavailableTestCommand' -Cache $commandCache)) $true `
        'Unavailable assessment commands must remain unavailable'

    $prefixedProvisioningOnline = $onlineForProvisioning.Raw | Select-Object *
    $prefixedProvisioningOnline.ExternalDirectoryObjectId = $cloudObjectId
    $prefixedProvisioningOnline = ConvertTo-HrrSnapshot -Recipient $prefixedProvisioningOnline -Side ExchangeOnline
    $prefixedProvisioningAd = $adUser.Raw | Select-Object *
    $prefixedProvisioningAd | Add-Member -NotePropertyName 'msDS-ExternalDirectoryObjectId' `
        -NotePropertyValue "User_$cloudObjectId"
    $prefixedProvisioningAd = ConvertTo-HrrSnapshot -Recipient $prefixedProvisioningAd -Side OnPremises
    $prefixedProvisioningRecord = Compare-HrrPair ([pscustomobject]@{
        OnPrem = $null; Online = $prefixedProvisioningOnline; MatchMethod = $null
        MatchConfidence = 'None'; IdentityConflict = $null; Scenario = @('OnlyInExchangeOnline')
    })
    Get-HrrProvisioningAssessment -Record $prefixedProvisioningRecord `
        -DirectoryInventory ([pscustomobject]@{ Available = $true; Objects = @($prefixedProvisioningAd); Source = 'ActiveDirectoryModule'; Error = $null }) `
        -OnPremRecipients @() -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $prefixedProvisioningRecord.RemediationEligible $true `
        'A matching User-prefixed ID must not create a false provisioning conflict'

    $conflictingAdUser = ConvertTo-HrrSnapshot -Recipient ([pscustomobject]@{
        DistinguishedName = 'CN=Alex,OU=Users,DC=example,DC=com'
        ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
        mail = 'alex@example.com'
        userPrincipalName = 'alex@example.com'
        mailNickname = 'alex'
        proxyAddresses = @('SMTP:alex@example.com')
        'msDS-ExternalDirectoryObjectId' = 'different-cloud-uid'
    }) -Side OnPremises
    $conflictingProvisioningRecord = Compare-HrrPair ([pscustomobject]@{
        OnPrem = $null; Online = $onlineForProvisioning; MatchMethod = $null
        MatchConfidence = 'None'; IdentityConflict = $null; Scenario = @('OnlyInExchangeOnline')
    })
    Get-HrrProvisioningAssessment -Record $conflictingProvisioningRecord `
        -DirectoryInventory ([pscustomobject]@{ Available = $true; Objects = @($conflictingAdUser); Source = 'ActiveDirectoryModule'; Error = $null }) `
        -OnPremRecipients @() -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $conflictingProvisioningRecord.RemediationEligible $false `
        'A conflicting AD ExternalDirectoryObjectId must block recipient provisioning'

    $missingRecord = Compare-HrrPair ([pscustomobject]@{
        OnPrem = $null; Online = $onlineForProvisioning; MatchMethod = $null
        MatchConfidence = 'None'; IdentityConflict = $null; Scenario = @('OnlyInExchangeOnline')
    })
    Get-HrrProvisioningAssessment -Record $missingRecord `
        -DirectoryInventory ([pscustomobject]@{ Available = $true; Objects = @(); Source = 'ActiveDirectoryModule'; Error = $null }) `
        -OnPremRecipients @() -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com'
    Assert-Equal $missingRecord.AdProvisioningStatus 'NoCorrespondingADAccountFound' `
        'A completed AD search with no match must report manual provisioning'

    Add-HrrPlannedAction -Record $record -Type 'First' -Description 'first' -Changes ([pscustomobject]@{ Value = 1 })
    Add-HrrPlannedAction -Record $record -Type 'Second' -Description 'second' -Changes ([pscustomobject]@{ Value = 2 })
    Assert-Equal $record.PlannedActions.Count 2 'Multiple eligible actions must not overwrite one another'

    $testOutput = Join-Path ([IO.Path]::GetTempPath()) ('HybridRecipientReconciler_' + [guid]::NewGuid().ToString('N'))
    try {
        $metadata = [pscustomobject]@{
            ExecutionId = 'offline-test'
            StartedAt = [DateTime]::UtcNow
            Mode = 'WhatIf'
            OnPremisesDiscovered = 1
            ExchangeOnlineDiscovered = 1
            RemediationAttempts = 0
            RemediationSuccesses = 0
            RemediationFailures = 0
        }
        $reportFiles = Export-HrrReports -Records @($record) -Metadata $metadata -OutputPath $testOutput `
            -Format Both -SeparateScenarioCsv -IncludeTimestamp:$false
        Assert-Equal (@($reportFiles | Where-Object { $_ -like '*.csv' }).Count -gt 1) $true `
            'CSV export must include a consolidated file and scenario CSV'
        Assert-Equal @($reportFiles | Where-Object { $_ -like '*.html' }).Count 2 `
            'HTML export must return the dashboard and recipient detail pages'
        $csv = Import-Csv -LiteralPath (Join-Path $testOutput 'HybridRecipientReconciliation.csv')
        Assert-Equal $csv[0].ExecutionId 'offline-test' 'CSV must contain execution metadata'
        Assert-Equal ([bool]$csv[0].PSObject.Properties['ProposedChanges']) $true `
            'CSV must include proposed changes in the report schema'
        Assert-Equal ([bool]$csv[0].PSObject.Properties['OnPremADExternalDirectoryObjectId']) $true `
            'CSV must include the on-premises AD external directory object ID when available'
        $html = Get-Content -LiteralPath (Join-Path $testOutput 'HybridRecipientReconciliation.html') -Raw
        Assert-Equal ($html.Contains('Counts by recipient type') -and $html.Contains('Counts by synchronization status') -and
            $html.Contains('--bg: #0f172a') -and $html.Contains('class="header"') -and
            $html.Contains('id="recipient-details"') -and $html.Contains('Remediation successes')) $true `
            'HTML must use the dashboard, navigation, dark palette, and responsive report structure'
        $detailHtml = Get-Content -LiteralPath (Join-Path $testOutput 'HybridRecipientReconciliation_Recipients.html') -Raw
        Assert-Equal ($html.Contains('HybridRecipientReconciliation_Recipients.html') -and
            -not $html.Contains('id="all-recipient-table"') -and
            $detailHtml.Contains('HybridRecipientReconciliation.html')) $true `
            'Dashboard and details pages must link to each other without duplicating the table'
        Assert-Equal ($detailHtml.Contains('id="all-recipient-table"') -and $detailHtml.Contains('id="detail-search"') -and
            $detailHtml.Contains('id="detail-scenario"') -and $detailHtml.Contains('id="detail-type"') -and
            $detailHtml.Contains('id="detail-status"') -and $detailHtml.Contains('id="detail-sync"') -and
            $detailHtml.Contains('id="detail-eligible"') -and $detailHtml.Contains('id="detail-page-size"')) $true `
            'The details page must expose recipient filters and pagination'

        $countOutput = Join-Path $testOutput 'counts'
        Export-HrrReports -Records @($record, $record) -Metadata $metadata -OutputPath $countOutput `
            -Format HTML -IncludeTimestamp:$false | Out-Null
        $countHtml = Get-Content -LiteralPath (Join-Path $countOutput 'HybridRecipientReconciliation.html') -Raw
        foreach ($sectionId in @('scenario-counts', 'recipient-types', 'sync-status')) {
            $sectionMatch = [regex]::Match($countHtml, "(?s)<section class=`"card`" id=`"$sectionId`".*?(<table>.*?</table>)")
            Assert-Equal $sectionMatch.Success $true "The $sectionId breakdown must contain a table"
            [xml]$table = $sectionMatch.Groups[1].Value
            Assert-Equal @($table.SelectNodes('/table/thead/tr/th')).Count 2 `
                "The $sectionId header must be separate from counted rows"
            $bodyRows = @($table.SelectNodes('/table/tbody/tr'))
            Assert-Equal ($bodyRows.Count -gt 0) $true "The $sectionId breakdown must contain data rows"
            foreach ($bodyRow in $bodyRows) {
                Assert-Equal $bodyRow.SelectSingleNode('td[2]').InnerText '2' `
                    "The $sectionId counts must include only the two recipient records"
            }
        }
        $encodedTable = ConvertTo-HrrCountTable -Rows @([pscustomobject]@{ Scenario = 'A & <B>'; Count = 2 }) `
            -LabelProperty 'Scenario'
        [xml]$encodedTableXml = $encodedTable
        Assert-Equal $encodedTableXml.table.tbody.tr.td[0] 'A & <B>' `
            'Breakdown labels must remain HTML-encoded'

        $countDetailHtml = Get-Content -LiteralPath (Join-Path $countOutput 'HybridRecipientReconciliation_Recipients.html') -Raw
        $detailMatch = [regex]::Match($countDetailHtml, '(?s)<noscript>.*?(<table>.*?</table>)')
        Assert-Equal $detailMatch.Success $true 'Recipient details must include a no-JavaScript table'
        [xml]$detailTable = $detailMatch.Groups[1].Value
        $detailHeaders = @($detailTable.SelectNodes('/table/thead/tr/th') | ForEach-Object { $_.InnerText })
        $reportColumns = @((Get-HrrReportRow $record).PSObject.Properties.Name)
        Assert-Equal ($detailHeaders -join ',') ($reportColumns -join ',') `
            'Recipient details must retain every report column in order'
        Assert-Equal @($detailTable.SelectNodes('/table/tbody/tr')).Count 2 `
            'Recipient detail headers must not appear among recipient rows'
        Assert-Equal $countDetailHtml.Contains('role="region" aria-label="All recipient details"') $true `
            'Recipient details must have a labeled scrollable region'
        Assert-Equal $countHtml.Contains('HybridRecipientReconciliation_Recipients.html#scenario=') $true `
            'Scenario links must open the details page with the scenario selected'
        $jsonMatch = [regex]::Match($countDetailHtml, '(?s)<script type="application/json" id="recipient-data">(.*?)</script>')
        Assert-Equal $jsonMatch.Success $true 'Recipient details must include the complete paginated dataset'
        $jsonRows = (ConvertFrom-Json -InputObject ('{"rows":' + $jsonMatch.Groups[1].Value + '}')).rows
        Assert-Equal $jsonRows.Count 2 'Paginated data must retain all recipients'
        Assert-Equal $jsonRows[0][0] $record.DisplayName 'Paginated data must retain recipient values'
        $escapedDetail = ConvertTo-HrrDetailTable -Rows @([pscustomobject]@{ DisplayName = 'A & <B>'; Missing = $null })
        [xml]$escapedDetailXml = $escapedDetail
        Assert-Equal $escapedDetailXml.table.tbody.tr.td[0] 'A & <B>' `
            'Recipient details must HTML-encode values'
        Assert-Equal ([string]$escapedDetailXml.table.tbody.tr.td[1]) '' `
            'Recipient details must retain empty cells'

        $proxyRecord = $record | Select-Object *
        $proxyRecord.OnPremProxyAddresses = @('SMTP:alex@example.com', 'smtp:alias&<test>@example.com')
        $proxyRecord.OnlineProxyAddresses = @('SMTP:alex@example.com')
        $proxyRecord.ProxyAddressDifferences = @('<=:alias&<test>@example.com')
        $proxyOutput = Join-Path $testOutput 'compact-proxies'
        Export-HrrReports -Records @($proxyRecord) -Metadata $metadata -OutputPath $proxyOutput `
            -Format Both -IncludeTimestamp:$false | Out-Null
        $proxyCsv = Import-Csv -LiteralPath (Join-Path $proxyOutput 'HybridRecipientReconciliation.csv')
        $proxyValue = 'SMTP:alex@example.com;smtp:alias&<test>@example.com'
        Assert-Equal $proxyCsv[0].OnPremProxyAddresses $proxyValue 'CSV must retain the complete proxy address list'
        $proxyHtml = Get-Content -LiteralPath (Join-Path $proxyOutput 'HybridRecipientReconciliation_Recipients.html') -Raw
        $fallbackProxy = [regex]::Match($proxyHtml, '(?s)<noscript>.*?(<table>.*?</table>)')
        [xml]$fallbackProxyTable = $fallbackProxy.Groups[1].Value
        $onPremProxyColumn = [array]::IndexOf($reportColumns, 'OnPremProxyAddresses') + 1
        $proxyDetails = $fallbackProxyTable.SelectSingleNode("/table/tbody/tr/td[$onPremProxyColumn]/details")
        Assert-Equal ($null -ne $proxyDetails -and $proxyDetails.summary -eq 'Show addresses') $true `
            'The no-JavaScript table must collapse proxy addresses in an expandable control'
        Assert-Equal $proxyDetails.div.InnerText $proxyValue 'Expanded fallback proxy addresses must remain complete and encoded'
        $proxyJson = [regex]::Match($proxyHtml, '(?s)<script type="application/json" id="recipient-data">(.*?)</script>')
        $proxyRows = (ConvertFrom-Json -InputObject ('{"rows":' + $proxyJson.Groups[1].Value + '}')).rows
        Assert-Equal $proxyRows[0][$onPremProxyColumn - 1] $proxyValue `
            'Interactive data must retain full proxy addresses for display, filtering, and sorting'

        $scenarioRecords = @(
            ($record | Select-Object *)
            ($record | Select-Object *)
            ($record | Select-Object *)
        )
        $scenarioRecords[0].DiscrepancyType = @('OnlyInExchangeOnline', 'ManualInvestigationRequired')
        $scenarioRecords[1].DiscrepancyType = @('OnlyInExchangeOnline')
        $scenarioRecords[2].DiscrepancyType = @('ManualInvestigationRequired')
        $scenarioOutput = Join-Path $testOutput 'overlapping-scenarios'
        Export-HrrReports -Records $scenarioRecords -Metadata $metadata -OutputPath $scenarioOutput `
            -Format HTML -IncludeTimestamp:$false | Out-Null
        $scenarioHtml = Get-Content -LiteralPath (Join-Path $scenarioOutput 'HybridRecipientReconciliation.html') -Raw
        foreach ($scenarioName in @('OnlyInExchangeOnline', 'ManualInvestigationRequired')) {
            $sectionPattern = "<section class='card scenario' id='scenario-$scenarioName'>"
            Assert-Equal ([regex]::Matches($scenarioHtml, [regex]::Escape($sectionPattern)).Count) 1 `
                "Each scenario must have exactly one detail section"
            $countPattern = "<tr><td>$scenarioName</td><td>2</td></tr>"
            Assert-Equal ([regex]::Matches($scenarioHtml, [regex]::Escape($countPattern)).Count) 1 `
                "Scenario counts must include each associated recipient once"
        }
        $unsafeRecord = $record | Select-Object *
        $unsafeRecord.DisplayName = '</script><img src=x>'
        $unsafeOutput = Join-Path $testOutput 'escaped-json'
        Export-HrrReports -Records @($unsafeRecord) -Metadata $metadata -OutputPath $unsafeOutput `
            -Format HTML -IncludeTimestamp:$false | Out-Null
        $unsafeHtml = Get-Content -LiteralPath (Join-Path $unsafeOutput 'HybridRecipientReconciliation_Recipients.html') -Raw
        $unsafeJson = [regex]::Match($unsafeHtml, '(?s)<script type="application/json" id="recipient-data">(.*?)</script>')
        Assert-Equal $unsafeJson.Success $true 'Recipient data must not terminate the JSON script element'
        Assert-Equal $unsafeJson.Groups[1].Value.Contains('\u003c/script\u003e') $true `
            'Recipient data must escape markup in embedded JSON'
        $parsedUnsafeRows = (ConvertFrom-Json -InputObject ('{"rows":' + $unsafeJson.Groups[1].Value + '}')).rows
        Assert-Equal $parsedUnsafeRows[0][0] '</script><img src=x>' `
            'Escaped recipient data must round-trip without changing its value'

        $emptyOutput = Join-Path $testOutput 'empty'
        Export-HrrReports -Records @() -Metadata $metadata -OutputPath $emptyOutput `
            -Format Both -IncludeTimestamp:$false | Out-Null
        $emptyHeader = Get-Content -LiteralPath (Join-Path $emptyOutput 'HybridRecipientReconciliation.csv') -Raw
        Assert-Equal ($emptyHeader.Contains('"ProposedChanges"')) $true `
            'Empty CSV reports must retain the complete report schema'
        $emptyDetails = Get-Content -LiteralPath (Join-Path $emptyOutput 'HybridRecipientReconciliation_Recipients.html') -Raw
        Assert-Equal $emptyDetails.Contains('No recipients to display.') $true `
            'An empty report must still provide a usable details page'
        $timestampOutput = Join-Path $testOutput 'timestamped'
        $timestampFiles = Export-HrrReports -Records @($record) -Metadata $metadata -OutputPath $timestampOutput `
            -Format HTML -IncludeTimestamp | ForEach-Object { Split-Path -Leaf $_ }
        $timestampBase = 'HybridRecipientReconciliation_' + $metadata.StartedAt.ToString('yyyyMMdd_HHmmss')
        Assert-Equal ($timestampFiles -contains "$timestampBase.html" -and
            $timestampFiles -contains "${timestampBase}_Recipients.html") $true `
            'Timestamped dashboard and details filenames must share the same execution suffix'
        $timestampHtml = Get-Content -LiteralPath (Join-Path $timestampOutput "$timestampBase.html") -Raw
        Assert-Equal $timestampHtml.Contains("${timestampBase}_Recipients.html#scenario=") $true `
            'Timestamped scenario links must target the matching details page'
    } finally {
        if (Test-Path -LiteralPath $testOutput) {
            Remove-Item -LiteralPath $testOutput -Recurse -Force
        }
    }

    $matchedOnPrem = [pscustomobject]@{
        ExternalDirectoryObjectId = 'matched-id'
        DisplayName = 'Matched Sample'
        Alias = 'matched'
        PrimarySmtpAddress = 'matched@example.com'
        UserPrincipalName = 'matched@example.com'
        RecipientType = 'UserMailbox'
        RecipientTypeDetails = 'RemoteUserMailbox'
        ExchangeGuid = '44444444-4444-4444-4444-444444444444'
        RemoteRoutingAddress = 'matched@tenant.mail.onmicrosoft.com'
        EmailAddresses = @('SMTP:matched@example.com', 'smtp:matched@tenant.mail.onmicrosoft.com')
    }
    $matchedOnline = [pscustomobject]@{
        ExternalDirectoryObjectId = 'matched-id'
        DisplayName = 'Matched Sample'
        Alias = 'matched'
        PrimarySmtpAddress = 'matched@example.com'
        UserPrincipalName = 'matched@example.com'
        RecipientType = 'UserMailbox'
        RecipientTypeDetails = 'UserMailbox'
        ExchangeGuid = '44444444-4444-4444-4444-444444444444'
        IsDirSynced = $true
        EmailAddresses = @('SMTP:matched@example.com', 'smtp:matched@tenant.mail.onmicrosoft.com')
    }
    $script:HrrMockOnPrem = @($matchedOnPrem)
    $script:HrrMockOnline = @($matchedOnline)
    $script:HrrMockOnlineFailure = $false
    $script:HrrMockAdUser = [pscustomobject]@{
        DistinguishedName = 'CN=Alex,OU=Users,DC=example,DC=com'
        ObjectClass = @('top', 'person', 'organizationalPerson', 'user')
        mail = 'alex@example.com'
        userPrincipalName = 'alex@example.com'
        mailNickname = 'alex'
        proxyAddresses = @('SMTP:alex@example.com')
    }
    function Get-Recipient {
        [CmdletBinding()]
        param([string]$ResultSize,[string]$Identity)
        if ($Identity) {
            return @($script:HrrMockOnPrem | Where-Object { $_.DistinguishedName -eq $Identity })
        }
        return $script:HrrMockOnPrem
    }
    function Get-EXORecipient {
        [CmdletBinding()]
        param([string]$ResultSize,[string[]]$Properties)
        if ($script:HrrMockOnlineFailure) { throw 'Mock Exchange Online retrieval failure.' }
        $unsupported = @($Properties | Where-Object { $_ -in @('UserPrincipalName', 'IsDirSynced') })
        if ($unsupported.Count) { throw "Some of requested properties are not valid. InvalidProperties = $($unsupported -join ',')" }
        return @($script:HrrMockOnline | Select-Object * -ExcludeProperty UserPrincipalName,IsDirSynced)
    }
    function Get-User {
        [CmdletBinding()]
        param([string]$ResultSize)
        return $script:HrrMockAdUser
    }
    function Get-Group {
        [CmdletBinding()]
        param([string]$ResultSize)
        return @()
    }
    $mockExoModule = New-Module -Name 'HrrMockExchangeOnline' -ScriptBlock {
        $script:users = @(
            [pscustomobject]@{
                ExternalDirectoryObjectId = 'MATCHED-ID'
                UserPrincipalName = 'MATCHED@example.com'
                IsDirSynced = $true
            }
            [pscustomobject]@{
                ExternalDirectoryObjectId = 'cloud-uid'
                UserPrincipalName = 'alex@example.com'
                IsDirSynced = $false
            }
        )
        $script:fail = $false
        function Get-User {
            [CmdletBinding()]
            param([string]$ResultSize)
            if ($script:fail) { throw 'Mock Exchange Online user lookup failure.' }
            return $script:users
        }
        function Get-AltUser {
            [CmdletBinding()]
            param([string]$ResultSize)
            return $script:users
        }
        Export-ModuleMember -Function Get-User, Get-AltUser
    }
    Import-Module $mockExoModule -NoClobber
    $script:HrrMockModulePrefix = ''
    $script:HrrMockModuleName = '/mock/HrrMockExchangeOnline'
    function Get-ConnectionInformation {
        [CmdletBinding()]
        param()
        [pscustomobject]@{
            State = 'Connected'
            ConnectionUsedForInbuiltCmdlets = $true
            ModuleName = $script:HrrMockModuleName
            ModulePrefix = $script:HrrMockModulePrefix
            IsEopSession = $false
        }
    }
    $context = [pscustomobject]@{
        Tenant = 'example.onmicrosoft.com'
        CloudEnvironment = 'Commercial'
        AuthenticationMethod = 'Interactive'
        OnPremisesExchangeUri = $null
        OnPremisesConnected = $true
        ExchangeOnlineConnected = $true
    }
    $integrationOutput = Join-Path ([IO.Path]::GetTempPath()) ('HybridRecipientReconciler_Integration_' + [guid]::NewGuid().ToString('N'))
    try {
        function Get-Command {
            [CmdletBinding()]
            param([string]$Name,[switch]$All)
            if ($Name -eq 'Get-ADObject') { return }
            Microsoft.PowerShell.Core\Get-Command -Name $Name -All:$All -ErrorAction $ErrorActionPreference
        }
        function Get-HrrLdapDirectoryObjects {
            param([string]$Filter,[string[]]$Properties,[string]$DomainController,[string]$SearchBase)
            $script:HrrTestLdapCalls++
            if ($script:HrrTestLdapFailAfterFirst -and $script:HrrTestLdapCalls -gt 1) {
                throw 'Mock LDAP failure after the first page of searches.'
            }
            $script:HrrTestLdapFilter = $Filter
            $script:HrrTestLdapServer = $DomainController
            $script:HrrTestLdapBase = $SearchBase
            [pscustomobject]@{
                DistinguishedName = 'CN=Matched,OU=Users,DC=example,DC=com'
                ObjectClass = @('top', 'person', 'user')
                'msDS-ExternalDirectoryObjectId' = $script:HrrTestLdapId
            }
        }
        $script:HrrTestLdapCalls = 0
        $script:HrrTestLdapFailAfterFirst = $false
        $script:HrrTestLdapId = "User_$cloudObjectId"
        $localWithDn = $matchedOnPrem | Select-Object *
        $localWithDn.ExternalDirectoryObjectId = $cloudObjectId
        $localWithDn | Add-Member -NotePropertyName DistinguishedName `
            -NotePropertyValue 'CN=Matched,OU=Users,DC=example,DC=com'
        $onlineWithId = $matchedOnline | Select-Object *
        $onlineWithId.ExternalDirectoryObjectId = $cloudObjectId
        $script:HrrMockOnPrem = @($localWithDn)
        $script:HrrMockOnline = @($onlineWithId)
        try {
            $savedRecipientFunction = (Get-Command Get-Recipient -ErrorAction Stop).ScriptBlock
            $savedSetterFunction = (Get-Command Set-RemoteMailbox -ErrorAction Stop).ScriptBlock
            Remove-Item Function:\Get-Recipient -ErrorAction Stop
            Remove-Item Function:\Set-RemoteMailbox -ErrorAction Stop
            $onPremForCollision = $localWithDn | Select-Object *
            $onPremForCollision.ExternalDirectoryObjectId = $null
            $onPremForCollision.ExchangeGuid = $null
            $onPremModule = New-Module -Name 'HrrTestOnPremises' -ArgumentList $onPremForCollision -ScriptBlock {
                param($recipient)
                $script:recipient = $recipient
                function Get-Recipient {
                    [CmdletBinding()]
                    param([string]$ResultSize,[string]$Identity)
                    return $script:recipient
                }
                function Set-RemoteMailbox {
                    [CmdletBinding()]
                    param([string]$Identity,[string]$RemoteRoutingAddress)
                    $script:recipient.RemoteRoutingAddress = $RemoteRoutingAddress
                }
                function Get-RemoteMailbox {
                    [CmdletBinding()]
                    param([string]$Identity)
                    return $script:recipient
                }
                Export-ModuleMember -Function Get-Recipient, Set-RemoteMailbox, Get-RemoteMailbox
            }
            $cloudModule = New-Module -Name 'tmpEXO_HrrCollision' -ArgumentList $onlineWithId -ScriptBlock {
                param($recipient)
                $script:recipient = $recipient
                function Get-Recipient {
                    [CmdletBinding()]
                    param([string]$ResultSize,[string]$Identity)
                    return $script:recipient
                }
                function Set-RemoteMailbox {
                    [CmdletBinding()]
                    param([string]$Identity,[string]$RemoteRoutingAddress)
                    throw 'The cloud setter must never be invoked.'
                }
                function Get-RemoteMailbox {
                    [CmdletBinding()]
                    param([string]$Identity)
                    throw 'The cloud verification command must never be invoked.'
                }
                Export-ModuleMember -Function Get-Recipient, Set-RemoteMailbox, Get-RemoteMailbox
            }
            $otherOnPremModule = New-Module -Name 'HrrTestOtherOnPremises' -ScriptBlock {
                function Get-Recipient {
                    [CmdletBinding()]
                    param([string]$ResultSize)
                }
                Export-ModuleMember -Function Get-Recipient
            }
            try {
                Import-Module $onPremModule
                Import-Module $cloudModule
                Assert-Equal (Get-Command Get-Recipient).ModuleName 'tmpEXO_HrrCollision' `
                    'The collision fixture must put the cloud command first'
                $collisionReport = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
                    -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'command-collision') -LogPath ''
                Assert-Equal $collisionReport.Records[0].MatchMethod 'ADExternalDirectoryObjectId' `
                    'Cloud command shadowing must not replace the on-premises inventory'
                Assert-Equal $collisionReport.Records[0].OnPremADExternalDirectoryObjectId "user_$cloudObjectId" `
                    'The correct on-premises DN must populate the AD ID in a full report'
                Assert-Equal ([bool]$collisionReport.Records[0].OnPremExchangeGuid) $false `
                    'An absent on-premises Exchange GUID must not be copied from the cloud'
                Assert-Equal ($collisionReport.Records[0].DiscrepancyType -contains 'ExchangeGuidMissingOnPremises') $true `
                    'An absent on-premises Exchange GUID must be reported as a discrepancy'
                $repair = Invoke-HrrRepairRemoteRoutingAddress -Record $collisionReport.Records[0] `
                    -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' -ExecutionId 'test'
                Assert-Equal $repair.Status 'Success' 'Repair must use the on-premises setter and verification command'

                Remove-Module -ModuleInfo $onPremModule
                function Get-PSSession {
                    [CmdletBinding()]
                    param([string]$State)
                    return @()
                }
                try {
                    $cloudOnlyContext = [pscustomobject]@{ OnPremisesConnected = $true }
                    $null = @(Connect-HrrOnPremisesExchange -Configuration ([pscustomobject]@{
                        OnPremisesExchangeUri = $null
                    }) -Context $cloudOnlyContext 3>&1)
                    Assert-Equal $cloudOnlyContext.OnPremisesConnected $false `
                        'A pre-existing cloud command must not be treated as an on-premises connection'
                } finally {
                    Remove-Item Function:\Get-PSSession -ErrorAction Stop
                }
                $partial = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
                    -CreateMissingOnPremObjects -ReportFormat CSV `
                    -OutputPath (Join-Path $integrationOutput 'cloud-command-only') -LogPath ''
                Assert-Equal $partial.OnPremisesDiscovered 0 'A cloud-only Get-Recipient must not supply on-premises inventory'
                Assert-Equal $partial.RetrievalErrorCount 1 'A cloud-only Get-Recipient must surface a retrieval error'
                Assert-Equal (@($partial.Records | Where-Object Online)[0].RemediationStatus) 'SkippedIncompleteInventory' `
                    'A cloud-only Get-Recipient must block remediation'
                $repairError = $null
                try {
                    Invoke-HrrRepairRemoteRoutingAddress -Record $collisionReport.Records[0] `
                        -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' -ExecutionId 'test' | Out-Null
                } catch { $repairError = $_.Exception.Message }
                Assert-Equal ($repairError -like "*on-premises 'Set-RemoteMailbox' command is unavailable*") $true `
                    'A cloud-only setter must not be used for remediation'

                Import-Module $onPremModule
                Assert-Equal (Get-Command Get-Recipient).ModuleName 'HrrTestOnPremises' `
                    'The reverse collision fixture must put the on-premises command first'
                Assert-Equal (Get-HrrOnPremisesCommand -Name 'Get-Recipient').ModuleName 'HrrTestOnPremises' `
                    'Command selection must not depend on import order'
                $alternateCloudModule = New-Module -Name 'HrrTestAlternateOnline' -ScriptBlock {
                    function Get-Recipient {
                        [CmdletBinding()]
                        param([string]$ResultSize)
                    }
                    Export-ModuleMember -Function Get-Recipient
                }
                try {
                    Import-Module $alternateCloudModule
                    $script:HrrMockModuleName = '/mock/HrrTestAlternateOnline'
                    Assert-Equal (Get-HrrOnPremisesCommand -Name 'Get-Recipient').ModuleName 'HrrTestOnPremises' `
                        'Connection module identity must exclude cloud commands without a tmpEXO prefix'
                    $script:HrrMockModuleName = $null
                    $identityError = $null
                    try { Get-HrrOnPremisesCommand -Name 'Get-Recipient' | Out-Null } catch { $identityError = $_.Exception.Message }
                    Assert-Equal ($identityError -like '*no module identity*') $true `
                        'An online connection with unknown module identity must fail closed'
                } finally {
                    $script:HrrMockModuleName = '/mock/HrrMockExchangeOnline'
                    Remove-Module -ModuleInfo $alternateCloudModule -Force -ErrorAction SilentlyContinue
                }
                Import-Module $otherOnPremModule
                $ambiguousError = $null
                try { Get-HrrOnPremisesCommand -Name 'Get-Recipient' | Out-Null } catch { $ambiguousError = $_.Exception.Message }
                Assert-Equal ($ambiguousError -like '*Multiple possible on-premises*') $true `
                    'Multiple plausible on-premises commands must fail closed'
                $ambiguousCache = @{}
                for ($attempt = 0; $attempt -lt 2; $attempt++) {
                    $cachedError = $null
                    try { Get-HrrAssessmentCommand -Name 'Get-Recipient' -Cache $ambiguousCache | Out-Null } catch { $cachedError = $_.Exception.Message }
                    Assert-Equal ($cachedError -like '*Multiple possible on-premises*') $true `
                        'Cached command resolution errors must remain explicit and block assessment'
                }
            } finally {
                Remove-Module -ModuleInfo $otherOnPremModule, $onPremModule, $cloudModule -Force -ErrorAction SilentlyContinue
                Set-Item Function:\Get-Recipient -Value $savedRecipientFunction
                Set-Item Function:\Set-RemoteMailbox -Value $savedSetterFunction
            }

            $ldapReport = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
                -DomainController 'dc.example.com' -SearchBase 'OU=Users,DC=example,DC=com' `
                -ReportFormat Both -OutputPath (Join-Path $integrationOutput 'ldap') -IncludeTimestamp:$false -LogPath ''
            Assert-Equal $ldapReport.DirectoryLookupSource 'ActiveDirectoryLdap' `
                'Correlation must use LDAP when the AD module is unavailable'
            Assert-Equal $ldapReport.Records[0].OnPremADExternalDirectoryObjectId "user_$cloudObjectId" `
                'LDAP must populate the on-premises AD external ID on a correlated recipient'
            Assert-Equal $ldapReport.Records[0].MatchMethod 'ExternalDirectoryObjectId' `
                'The AD attribute must be populated even when Exchange IDs establish the correlation'
            Assert-Equal $script:HrrTestLdapServer 'dc.example.com' 'LDAP must honor the selected domain controller'
            Assert-Equal $script:HrrTestLdapBase 'OU=Users,DC=example,DC=com' 'LDAP must honor the selected search base'
            Assert-Equal ($script:HrrTestLdapFilter.Contains('(distinguishedName=CN=Matched,OU=Users,DC=example,DC=com)')) $true `
                'LDAP must search for the on-premises recipient by DN'
            $ldapCsv = Import-Csv -LiteralPath (Join-Path $integrationOutput 'ldap/HybridRecipientReconciliation.csv')
            Assert-Equal $ldapCsv[0].OnPremADExternalDirectoryObjectId $cloudObjectId `
                'CSV must contain the retrieved AD external ID'
            $ldapHtml = Get-Content -LiteralPath (Join-Path $integrationOutput 'ldap/HybridRecipientReconciliation_Recipients.html') -Raw
            Assert-Equal $ldapHtml.Contains("user_$cloudObjectId") $false `
                'HTML must not display the recognized prefix'
            Assert-Equal $ldapHtml.Contains($cloudObjectId) $true `
                'HTML must display the retrieved AD GUID'
            $script:HrrTestLdapId = 'User_ffffffff-ffff-ffff-ffff-ffffffffffff'
            $conflictReport = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
                -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'ldap-conflict') -LogPath ''
            Assert-Equal $conflictReport.Records[0].IdentityConflict 'ADExternalDirectoryObjectId' `
                'An AD ID conflict must block a direct Exchange ID correlation'
            $script:HrrTestLdapCalls = 0
            $script:HrrTestLdapFailAfterFirst = $true
            $partialInventory = Get-HrrDirectoryInventory -Online @((1..41) | ForEach-Object { $prefixedOnline }) -AdOnly
            Assert-Equal $partialInventory.Available $false 'A failed LDAP batch must not report a complete inventory'
            Assert-Equal @($partialInventory.Objects).Count 0 'A failed LDAP batch must not return partial results'
            Assert-Equal ($partialInventory.Error -like '*Mock LDAP failure*') $true `
                'A failed LDAP batch must retain its error'
        } finally {
            Remove-Item Function:\Get-HrrLdapDirectoryObjects -ErrorAction Stop
            Remove-Item Function:\Get-Command -ErrorAction Stop
            $script:HrrMockOnPrem = @($matchedOnPrem)
            $script:HrrMockOnline = @($matchedOnline)
        }
        $integrationResult = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
            -ReportFormat Both -OutputPath $integrationOutput -IncludeTimestamp:$false `
            -LogPath (Join-Path $integrationOutput 'audit.jsonl')
        Assert-Equal $integrationResult.Matching 1 'Public report flow must correlate matched recipients'
        Assert-Equal $integrationResult.ExchangeOnlineDiscovered 1 'Public report flow must discover Exchange Online recipients'
        Assert-Equal $integrationResult.RetrievalErrorCount 0 'Public report flow must retain successful retrieval status'
        Assert-Equal ($integrationResult.StageTimingsSeconds.DirectoryLookup -ge 0 -and
            $integrationResult.StageTimingsSeconds.LoggingAndReports -ge 0) $true `
            'The public result must include stage timings in seconds'
        foreach ($stage in @('Comparison', 'AssessmentPreparation', 'Assessment', 'ActionExecution')) {
            $timing = $integrationResult.StageTimingsSeconds.PSObject.Properties[$stage]
            Assert-Equal ($null -ne $timing -and $timing.Value -ge 0) $true `
                "The public result must include a non-negative $stage timing"
        }
        Assert-Equal $integrationResult.Records[0].Online.UserPrincipalName 'matched@example.com' `
            'Exchange Online UPN must be obtained from the active connection by external directory ID'
        Assert-Equal $integrationResult.Records[0].Online.IsDirSynced $true `
            'Exchange Online synchronization state must be obtained from the active connection'
        $script:HrrMockModulePrefix = 'Alt'
        try {
            $prefixedSnapshots = @(Get-HrrRecipientInventory -Side ExchangeOnline)
            Add-HrrExchangeOnlineUserAttributes -Recipients $prefixedSnapshots
            Assert-Equal $prefixedSnapshots[0].UserPrincipalName 'matched@example.com' `
                'The active connection prefix must select its Exchange Online user command'
        } finally {
            $script:HrrMockModulePrefix = ''
        }
        Assert-Equal (Test-Path -LiteralPath (Join-Path $integrationOutput 'HybridRecipientReconciliation.html')) $true `
            'Public report flow must generate the HTML deliverable'
        Assert-Equal (Test-Path -LiteralPath (Join-Path $integrationOutput 'audit.jsonl')) $true `
            'Public report flow must create structured audit events'
        Assert-Equal (@($script:HrrProgressEvents | Where-Object Status -eq 'Discovering on-premises Exchange recipients...').Count -gt 0) $true `
            'Reconciliation must report discovery progress'
        Assert-Equal (@($script:HrrProgressEvents | Where-Object Completed).Count -gt 0) $true `
            'Reconciliation must complete its progress record'

        $script:HrrProgressEvents.Clear()
        $script:HrrMockOnline = @($matchedOnline, $onlineForProvisioning.Raw)
        Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
            -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'comparison-progress') -LogPath '' | Out-Null
        $comparisonProgress = @($script:HrrProgressEvents | Where-Object { $_.Status -like 'Compared *' })
        Assert-Equal $comparisonProgress[-1].Status 'Compared 2 of 2; matches: 1; discrepancies: 1 (comparison so far).' `
            'Comparison progress must count completed matches and discrepancies accurately'
        $script:HrrMockOnline = @($matchedOnline)

        $cloudGuidMismatch = $matchedOnline | Select-Object *
        $cloudGuidMismatch.ExchangeGuid = '55555555-5555-5555-5555-555555555555'
        & $mockExoModule { $script:users = @() }
        $script:HrrMockOnline = @($cloudGuidMismatch)
        $guidPreview = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
            -FixExchangeGuid -RemediationAuthority ExchangeOnline -ReportFormat CSV `
            -OutputPath (Join-Path $integrationOutput 'unknown-sync') -LogPath ''
        Assert-Equal $guidPreview.Records[0].RemediationStatus 'SkippedSynchronizationSafeguard' `
            'Unknown synchronization state must block Exchange Online authoritative GUID repair'
        Assert-Equal @($guidPreview.Records[0].PlannedActions).Count 0 `
            'Unknown synchronization state must not produce a GUID repair action'
        $localForRepair = $matchedOnPrem | Select-Object *
        $localForRepair | Add-Member -NotePropertyName DistinguishedName -NotePropertyValue 'CN=Matched,DC=example,DC=com'
        $localForRepair.RemoteRoutingAddress = 'wrong@tenant.mail.onmicrosoft.com'
        $otherForRepair = $matchedOnPrem | Select-Object *
        $otherForRepair | Add-Member -NotePropertyName DistinguishedName -NotePropertyValue 'CN=Other,DC=example,DC=com'
        $otherForRepair.ExternalDirectoryObjectId = 'other-id'
        $otherForRepair.Alias = 'other'
        $otherForRepair.PrimarySmtpAddress = 'other@example.com'
        $otherForRepair.UserPrincipalName = 'other@example.com'
        $otherForRepair.ExchangeGuid = $cloudGuidMismatch.ExchangeGuid
        $script:HrrMockOnPrem = @($localForRepair, $otherForRepair)
        & $mockExoModule {
            $script:users = @([pscustomobject]@{
                ExternalDirectoryObjectId = 'matched-id'; UserPrincipalName = 'matched@example.com'; IsDirSynced = $false
            })
        }
        try {
            $routePreview = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
                -FixRemoteRoutingAddress -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' -ReportFormat CSV `
                -OutputPath (Join-Path $integrationOutput 'routing-conflict') -LogPath ''
            $routeRecord = @($routePreview.Records | Where-Object { $_.Online.ExternalDirectoryObjectId -eq 'matched-id' })[0]
            Assert-Equal $routeRecord.RemediationStatus 'SkippedConflictingRoutingAddress' `
                'A route already used by another recipient must block the repair plan'
            Assert-Equal @($routeRecord.PlannedActions).Count 0 'A conflicting route must not be planned'
            $conflictGuidPreview = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
                -FixExchangeGuid -RemediationAuthority ExchangeOnline -ReportFormat CSV `
                -OutputPath (Join-Path $integrationOutput 'guid-conflict') -LogPath ''
            $guidRecord = @($conflictGuidPreview.Records | Where-Object { $_.Online.ExternalDirectoryObjectId -eq 'matched-id' })[0]
            Assert-Equal $guidRecord.RemediationStatus 'SkippedConflictingExchangeGuid' `
                'A GUID already used by another recipient must block the repair plan'
            Assert-Equal @($guidRecord.PlannedActions).Count 0 'A conflicting GUID must not be planned'
        } finally {
            $script:HrrMockOnPrem = @($matchedOnPrem)
        }
        & $mockExoModule {
            $script:users = @(
                [pscustomobject]@{ ExternalDirectoryObjectId = 'matched-id'; UserPrincipalName = 'matched@example.com'; IsDirSynced = $true }
                [pscustomobject]@{ ExternalDirectoryObjectId = 'cloud-uid'; UserPrincipalName = 'alex@example.com'; IsDirSynced = $false }
            )
        }
        $script:HrrMockOnline = @($matchedOnline)

        $openLogPath = Join-Path $integrationOutput 'open-log.jsonl'
        Write-HrrJsonLog -Path $openLogPath -Event ([pscustomobject]@{ EventType = 'ExistingEvent' })
        $openLog = [System.IO.File]::Open(
            $openLogPath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::ReadWrite
        )
        try {
            Write-HrrJsonLog -Path $openLogPath -Event ([pscustomobject]@{
                EventType = 'OpenFileRegression'
                ExecutionId = 'offline-test'
            })
        } finally {
            $openLog.Dispose()
        }
        $openLogEvents = @(Get-Content -LiteralPath $openLogPath | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal ($openLogEvents.EventType -join ',') 'ExistingEvent,OpenFileRegression' `
            'JSONL logging must append to a nonempty file while it is open for shared access'
        $previousLocation = Get-Location
        try {
            Set-Location -LiteralPath $integrationOutput
            Write-HrrJsonLog -Path 'relative-audit.jsonl' -Event ([pscustomobject]@{ EventType = 'RelativePath' })
            Write-HrrJsonLog -Path 'relative-audit.jsonl' -Event ([pscustomobject]@{ EventType = 'SecondAppend' })
        } finally {
            Set-Location -LiteralPath $previousLocation.Path
        }
        $relativeEvents = @(Get-Content -LiteralPath (Join-Path $integrationOutput 'relative-audit.jsonl') |
            ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal ($relativeEvents.EventType -join ',') 'RelativePath,SecondAppend' `
            'Repeated writes must append valid JSONL at a PowerShell-relative path'
        $lockedLog = [System.IO.File]::Open($openLogPath, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $lockError = $null
            try {
                Write-HrrJsonLog -Path $openLogPath -Event ([pscustomobject]@{ EventType = 'Locked' })
            } catch {
                $lockError = $_.Exception.Message
            }
            Assert-Equal ([bool]$lockError) $true 'An exclusive log lock must produce an explicit error'
        } finally {
            $lockedLog.Dispose()
        }

        $excludedResult = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
            -ExcludeComparisonType UserMailbox -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'excluded') `
            -LogPath ''
        Assert-Equal $excludedResult.Matching 0 'Comparison exclusions must not be treated as matching objects'
        Assert-Equal ($excludedResult.Records[0].DiscrepancyType -contains 'ExcludedFromComparison') $true `
            'Comparison-excluded objects must remain reportable'

        $script:HrrMockOnPrem = @()
        $script:HrrMockOnline = @($onlineForProvisioning.Raw)
        $previewPath = Join-Path $integrationOutput 'whatif'
        $preview = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
            -CreateMissingOnPremObjects -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' `
            -ReportFormat CSV -OutputPath $previewPath -LogPath ''
        Assert-Equal $preview.Records[0].AdProvisioningStatus 'ExistingADAccountEligibleForExchangeRecipientProvisioning' `
            'WhatIf must identify a suitable existing AD object'
        Assert-Equal $preview.Records[0].RemediationStatus 'WouldRemediate' `
            'WhatIf must preview the proposed Exchange enablement'
        Assert-Equal $preview.Records[0].Online.IsDirSynced $false `
            'A false synchronization state from Exchange Online must be preserved'
        Assert-Equal $preview.Records[0].PlannedActions[0].Changes.ExistingADObject `
            'CN=Alex,OU=Users,DC=example,DC=com' 'WhatIf must identify the exact existing AD object'

        & $mockExoModule { $script:fail = $true }
        try {
            $failedUsers = Invoke-HybridRecipientReconciliation -Context $context -Mode WhatIf `
                -CreateMissingOnPremObjects -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' `
                -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'failed-user-lookup') -LogPath '' `
                -WarningAction SilentlyContinue
            Assert-Equal $failedUsers.ExchangeOnlineDiscovered 1 'A user lookup failure must retain the recipient inventory'
            Assert-Equal $failedUsers.RetrievalErrorCount 1 'A user lookup failure must be reported'
            Assert-Equal $failedUsers.Records[0].RemediationStatus 'SkippedIncompleteInventory' `
                'A user lookup failure must block remediation'
        } finally {
            & $mockExoModule { $script:fail = $false }
        }

        & $mockExoModule {
            $script:users = @(
                [pscustomobject]@{ ExternalDirectoryObjectId = 'cloud-uid'; UserPrincipalName = 'one@example.com'; IsDirSynced = $false }
                [pscustomobject]@{ ExternalDirectoryObjectId = 'CLOUD-UID'; UserPrincipalName = 'two@example.com'; IsDirSynced = $true }
            )
        }
        try {
            $duplicateSnapshots = @(Get-HrrRecipientInventory -Side ExchangeOnline)
            $duplicateWarnings = @(Add-HrrExchangeOnlineUserAttributes -Recipients $duplicateSnapshots 3>&1)
            Assert-Equal ($null -eq $duplicateSnapshots[0].UserPrincipalName) $true `
                'Duplicate user external IDs must not supply a UPN'
            Assert-Equal ($null -eq $duplicateSnapshots[0].IsDirSynced) $true `
                'Duplicate user external IDs must not supply a synchronization state'
            Assert-Equal ($duplicateWarnings.Count -gt 0) $true 'Duplicate user IDs must be reported'
        } finally {
            & $mockExoModule {
                $script:users = @(
                    [pscustomobject]@{ ExternalDirectoryObjectId = 'matched-id'; UserPrincipalName = 'matched@example.com'; IsDirSynced = $true }
                    [pscustomobject]@{ ExternalDirectoryObjectId = 'cloud-uid'; UserPrincipalName = 'alex@example.com'; IsDirSynced = $false }
                )
            }
        }
        $repeatedRecipientSnapshots = @(Get-HrrRecipientInventory -Side ExchangeOnline)
        $repeatedRecipientSnapshots += @(Get-HrrRecipientInventory -Side ExchangeOnline)
        $duplicateWarnings = @(Add-HrrExchangeOnlineUserAttributes -Recipients $repeatedRecipientSnapshots 3>&1)
        Assert-Equal ($null -eq $repeatedRecipientSnapshots[0].IsDirSynced) $true `
            'Duplicate recipient external IDs must not receive user attributes'
        Assert-Equal ($duplicateWarnings.Count -gt 0) $true 'Duplicate recipient IDs must be reported'

        $script:HrrMockOnline = @([pscustomobject]@{
            ExternalDirectoryObjectId = 'matched-id'
            DisplayName = 'Matched Sample'
            Alias = 'matched'
            PrimarySmtpAddress = 'matched@example.com'
            UserPrincipalName = 'matched@example.com'
            RecipientType = 'UserMailbox'
            RecipientTypeDetails = 'UserMailbox'
            ExchangeGuid = '55555555-5555-5555-5555-555555555555'
            IsDirSynced = $true
        })
        $warningLog = Join-Path $integrationOutput 'warning.jsonl'
        Invoke-HybridRecipientReconciliation -Context $context -Mode Report -LogLevel Warning `
            -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'warning') `
            -LogPath $warningLog | Out-Null
        $warningEvents = @(Get-Content -LiteralPath $warningLog | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal ($warningEvents.Count -gt 0 -and @($warningEvents | Where-Object Level -eq 'Information').Count -eq 0) $true `
            'Warning log level must retain warnings and suppress information events'
        $verboseLog = Join-Path $integrationOutput 'verbose.jsonl'
        Invoke-HybridRecipientReconciliation -Context $context -Mode Report -LogLevel Verbose `
            -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'verbose') `
            -LogPath $verboseLog | Out-Null
        $verboseEvents = @(Get-Content -LiteralPath $verboseLog | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal (@($verboseEvents | Where-Object EventType -eq 'ObjectDetails').Count -gt 0) $true `
            'Verbose log level must include detailed object events'
        $timingEvent = @($verboseEvents | Where-Object EventType -eq 'StageTimings')
        Assert-Equal $timingEvent.Count 1 'The log must contain stage timings for the completed run'
        Assert-Equal ($null -ne $timingEvent[0].Seconds.DirectoryLookup -and
            $null -ne $timingEvent[0].Seconds.LoggingAndReports) $true `
            'The timing event must include directory and report durations'

        $notificationScript = Join-Path $integrationOutput 'notify.ps1'
        $notificationMarker = Join-Path $integrationOutput 'notification-status.txt'
        Set-Content -LiteralPath $notificationScript -Value @"
param([Parameter(Mandatory)][object]`$ExecutionSummary)
Set-Content -LiteralPath '$notificationMarker' -Value `$ExecutionSummary.Status
"@ -Encoding UTF8
        $script:HrrMockOnlineFailure = $true
        $notified = Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
            -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'notified') -LogPath '' `
            -FailureNotificationScript $notificationScript
        $script:HrrMockOnlineFailure = $false
        Assert-Equal $notified.RetrievalErrorCount 1 'A retrieval failure must be surfaced in the result'
        Assert-Equal (Get-Content -LiteralPath $notificationMarker -Raw).Trim() 'CompletedWithErrors' `
            'Failure notification must run after a recoverable retrieval failure'
        $executionFailed = $false
        $script:HrrProgressEvents.Clear()
        try {
            Invoke-HybridRecipientReconciliation -FailureNotificationScript $notificationScript `
                -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'execution-failed') -LogPath '' | Out-Null
        } catch {
            $executionFailed = $_.Exception.Message -like '*Tenant is required*'
        }
        Assert-Equal $executionFailed $true 'A fatal configuration error must still fail the invocation'
        Assert-Equal (@($script:HrrProgressEvents | Where-Object Completed).Count -gt 0) $true `
            'A failed reconciliation must complete its progress record'
        Assert-Equal (Get-Content -LiteralPath $notificationMarker -Raw).Trim() 'ExecutionFailed' `
            'Failure notification must run for an unhandled execution error'

        $recipientFunction = (Get-Command Get-Recipient -ErrorAction Stop).ScriptBlock
        Remove-Item Function:\Get-Recipient -ErrorAction Stop
        $script:HrrSavedRecipientFunction = $recipientFunction
        $script:HrrExistingExchangeSession = [pscustomobject]@{
            ConfigurationName = 'Microsoft.Exchange'
            Id = 123
        }
        $script:HrrExistingSessionRemoved = $false
        $script:HrrProxyModuleRemoved = $false
        function Get-PSSession {
            [CmdletBinding()]
            param([string]$State)
            return @($script:HrrExistingExchangeSession)
        }
        function Import-PSSession {
            [CmdletBinding()]
            param(
                [object]$Session,
                [string[]]$CommandName,
                [switch]$DisableNameChecking,
                [switch]$AllowClobber
            )
            Set-Item Function:\script:Get-Recipient -Value $script:HrrSavedRecipientFunction
            return [pscustomobject]@{ Name = 'MockExchangeProxyModule' }
        }
        function Remove-PSSession {
            [CmdletBinding()]
            param([object]$Session)
            $script:HrrExistingSessionRemoved = $true
        }
        function Remove-Module {
            [CmdletBinding()]
            param([object]$ModuleInfo,[switch]$Force)
            $script:HrrProxyModuleRemoved = $true
        }
        try {
            $sessionContext = [pscustomobject]@{
                OnPremisesConnected = $false
                OnPremisesSession = $null
                OnPremisesProxyModule = $null
                OwnedOnPremises = $false
                OwnedExchangeOnline = $false
                PreExistingExchangeOnlineConnectionIds = @()
                ExchangeOnlineConnectionIds = @()
            }
            Connect-HrrOnPremisesExchange -Configuration ([pscustomobject]@{
                OnPremisesExchangeUri = $null
            }) -Context $sessionContext
            Assert-Equal $sessionContext.OnPremisesConnected $true `
                'An open Exchange Management Shell session must be reused without an endpoint URI'
            Assert-Equal ((Get-Command Get-Recipient -ErrorAction SilentlyContinue) -ne $null) $true `
                'Reusing an Exchange Management Shell session must expose recipient cmdlets'
            Disconnect-HrrEnvironment -Context $sessionContext
            Assert-Equal $script:HrrExistingSessionRemoved $false `
                'Disconnecting temporary proxies must not remove the user-owned Exchange session'
            Assert-Equal $script:HrrProxyModuleRemoved $true `
                'Disconnecting must remove the temporary command proxies'
        } finally {
            Remove-Item Function:\script:Get-Recipient -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-PSSession, Function:\Import-PSSession, `
                Function:\Remove-PSSession, Function:\Remove-Module -ErrorAction SilentlyContinue
            Set-Item Function:\Get-Recipient -Value $recipientFunction
        }

        $recipientFunction = (Get-Command Get-Recipient -ErrorAction Stop).ScriptBlock
        Remove-Item Function:\Get-Recipient -ErrorAction Stop
        function Get-PSSession {
            [CmdletBinding()]
            param([string]$State)
            return @()
        }
        try {
            $partialContext = [pscustomobject]@{
                Tenant = 'example.onmicrosoft.com'
                CloudEnvironment = 'Commercial'
                AuthenticationMethod = 'Interactive'
                OnPremisesExchangeUri = $null
                OnPremisesConnected = $false
                ExchangeOnlineConnected = $true
            }
            $connectionConfiguration = [pscustomobject]@{ OnPremisesExchangeUri = $null }
            $connectionWarnings = @(Connect-HrrOnPremisesExchange -Configuration $connectionConfiguration `
                -Context $partialContext 3>&1)
            Assert-Equal $partialContext.OnPremisesConnected $false `
                'Missing on-premises cmdlets and endpoints must leave the on-premises context disconnected'
            Assert-Equal ($connectionWarnings.Count -gt 0) $true `
                'Missing on-premises connectivity must explain that inventory will be incomplete'
            $partialRun = Invoke-HybridRecipientReconciliation -Context $partialContext -Mode Report `
                -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'partial-inventory') `
                -IncludeTimestamp:$false -LogPath '' -WarningVariable partialWarnings -WarningAction SilentlyContinue
            Assert-Equal $partialRun.RetrievalErrorCount 1 `
                'Unavailable on-premises recipient cmdlets must be surfaced as a partial-inventory error'
            Assert-Equal (@($partialWarnings | Where-Object { "$_" -like '*On-premises Exchange recipient discovery failed*' }).Count -gt 0) $true `
                'An on-premises retrieval failure must warn immediately that the report is incomplete'
            Assert-Equal (Test-Path -LiteralPath (Join-Path $integrationOutput 'partial-inventory/HybridRecipientReconciliation.csv')) $true `
                'An on-premises retrieval error must not prevent the Exchange Online report from being generated'
            $script:HrrMockOnline = @($onlineForProvisioning.Raw)
            $partialPreview = Invoke-HybridRecipientReconciliation -Context $partialContext -Mode WhatIf `
                -CreateMissingOnPremObjects -RemoteRoutingDomain 'tenant.mail.onmicrosoft.com' `
                -ReportFormat CSV -OutputPath (Join-Path $integrationOutput 'partial-preview') -LogPath ''
            $partialRecipient = @($partialPreview.Records | Where-Object Online)[0]
            Assert-Equal $partialRecipient.RemediationStatus 'SkippedIncompleteInventory' `
                'An incomplete inventory must block provisioning even when an existing AD object is eligible'
            Assert-Equal @($partialRecipient.PlannedActions).Count 0 `
                'An incomplete inventory must not generate a provisioning action'
        } finally {
            Remove-Item Function:\Get-PSSession -ErrorAction SilentlyContinue
            Set-Item Function:\Get-Recipient -Value $recipientFunction
        }
    } finally {
        Remove-Module -ModuleInfo $mockExoModule -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $integrationOutput) {
            Remove-Item -LiteralPath $integrationOutput -Recurse -Force
        }
    }
}

$globalOnPremModule = New-Module -Name 'HrrGlobalOnPremises' -ScriptBlock {
    function Get-Recipient {
        [CmdletBinding()]
        param([string]$ResultSize)
        [pscustomobject]@{
            DistinguishedName = 'CN=Local,DC=example,DC=com'
            Alias = 'local'
            RecipientTypeDetails = 'RemoteUserMailbox'
        }
    }
    Export-ModuleMember -Function Get-Recipient
}
$globalCloudModule = New-Module -Name 'tmpEXO_HrrGlobal' -ScriptBlock {
    function Get-Recipient {
        [CmdletBinding()]
        param([string]$ResultSize)
        throw 'The cloud recipient command must not be used for on-premises inventory.'
    }
    Export-ModuleMember -Function Get-Recipient
}
$globalOtherModule = New-Module -Name 'HrrGlobalOtherOnPremises' -ScriptBlock {
    function Get-Recipient {
        [CmdletBinding()]
        param([string]$ResultSize)
    }
    Export-ModuleMember -Function Get-Recipient
}
try {
    Import-Module $globalOnPremModule
    Import-Module $globalCloudModule
    & $module {
        $visibleCommands = @(Get-Command Get-Recipient -All)
        Assert-Equal ($visibleCommands | Where-Object ModuleName -eq 'HrrGlobalOnPremises').Count 0 `
            'The fixture must reproduce the command hidden from module scope'
        $inventory = @(Get-HrrRecipientInventory -Side OnPremises)
        Assert-Equal $inventory.Count 1 'The hidden on-premises command must provide the inventory'
        Assert-Equal $inventory[0].Alias 'local' 'The on-premises inventory must not come from Exchange Online'
        $connection = [pscustomobject]@{ OnPremisesConnected = $false }
        Connect-HrrOnPremisesExchange -Configuration ([pscustomobject]@{ OnPremisesExchangeUri = $null }) -Context $connection
        Assert-Equal $connection.OnPremisesConnected $true 'A hidden shell command must be usable without an endpoint URI'
    }
    Import-Module $globalOtherModule
    & $module {
        $ambiguity = $null
        try { Get-HrrRecipientInventory -Side OnPremises | Out-Null } catch { $ambiguity = $_.Exception.Message }
        Assert-Equal ($ambiguity -like '*Multiple possible on-premises*') $true `
            'Multiple hidden on-premises exports must fail closed'
    }
} finally {
    Remove-Module -ModuleInfo $globalOtherModule, $globalCloudModule, $globalOnPremModule -Force -ErrorAction SilentlyContinue
}

$reportGuardFailed = $false
try {
    Invoke-HybridRecipientReconciliation -Mode Report -FixAll -Tenant 'example.onmicrosoft.com' -LogPath ''
} catch {
    $reportGuardFailed = $_.Exception.Message -like '*Report mode is read-only*'
}
Assert-Equal $reportGuardFailed $true 'Report mode must reject remediation requests before connecting'

$authorizationGuardFailed = $false
try {
    Invoke-HybridRecipientReconciliation -Mode Remediate -FixRemoteRoutingAddress -Tenant 'example.onmicrosoft.com' -LogPath ''
} catch {
    $authorizationGuardFailed = $_.Exception.Message -like '*ConfirmRemediation*'
}
Assert-Equal $authorizationGuardFailed $true 'Remediate mode must require explicit authorization'

Write-Output 'All offline HybridRecipientReconciler tests passed.'
