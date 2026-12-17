function Get-HrrProperty {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $InputObject,
        [Parameter(Mandatory)]
        [string[]] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    foreach ($candidateName in $Name) {
        $property = $InputObject.PSObject.Properties[$candidateName]
        if ($null -ne $property) {
            return $property.Value
        }
    }
    return $null
}

function ConvertTo-HrrNormalizedString {
    param(
        [AllowNull()]
        [object] $Value,
        [switch] $Smtp
    )

    if ($null -eq $Value) {
        return $null
    }
    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) {
        return $null
    }
    if ($Smtp -and $text -match '^(?i)smtp:') {
        $text = $text.Substring(5)
    }
    return $text.ToLowerInvariant()
}

function ConvertTo-HrrGuid {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return $null
    }
    $text = ([string]$Value).Trim()
    if (-not $text -or $text -eq [guid]::Empty.ToString()) {
        return $null
    }
    $parsed = [guid]::Empty
    if ([guid]::TryParse($text, [ref]$parsed) -and $parsed -ne [guid]::Empty) {
        return $parsed.ToString()
    }
    return "INVALID:$text"
}

function ConvertTo-HrrBoolean {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $Value }
    $parsed = $false
    if ([bool]::TryParse(([string]$Value).Trim(), [ref]$parsed)) {
        return $parsed
    }
    return $null
}

function Get-HrrRecipientFamily {
    param([AllowNull()][object]$Recipient)

    $type = [string](Get-HrrProperty $Recipient @('RecipientTypeDetails', 'RecipientType'))
    if ($type -match '(?i)UserMailbox|SharedMailbox|RoomMailbox|EquipmentMailbox|RemoteMailbox|LinkedMailbox|MailEnabledUniversalSecurityGroup') {
        if ($type -match '(?i)Mailbox') { return 'Mailbox' }
        return 'Group'
    }
    if ($type -match '(?i)MailContact|Contact') { return 'Contact' }
    if ($type -match '(?i)MailUser|MailEnabledUser') { return 'MailUser' }
    if ($type -match '(?i)Group|Distribution') { return 'Group' }
    return 'Unknown'
}

function Get-HrrRecipientClass {
    param([AllowNull()][object]$Recipient)

    $type = [string](Get-HrrProperty $Recipient @('RecipientTypeDetails', 'RecipientType'))
    if ($type -match '(?i)RoomMailbox') { return 'Mailbox:Room' }
    if ($type -match '(?i)EquipmentMailbox') { return 'Mailbox:Equipment' }
    if ($type -match '(?i)SharedMailbox') { return 'Mailbox:Shared' }
    if ($type -match '(?i)(UserMailbox|RemoteUserMailbox|LinkedMailbox)') { return 'Mailbox:User' }
    if ($type -match '(?i)(MailUniversalSecurityGroup|MailEnabledUniversalSecurityGroup)') { return 'Group:Security' }
    if ($type -match '(?i)(MailUniversalDistributionGroup|DistributionGroup)') { return 'Group:Distribution' }
    if ($type -match '(?i)(GroupMailbox|Microsoft365Group|UnifiedGroup)') { return 'Group:Microsoft365' }
    if ($type -match '(?i)(DynamicDistributionGroup)') { return 'Group:DynamicDistribution' }
    if ($type -match '(?i)PublicFolder') { return 'PublicFolder' }
    if ($type -match '(?i)(MailContact|Contact)') { return 'Contact' }
    if ($type -match '(?i)(MailUser|MailEnabledUser)') { return 'MailUser' }
    return 'Unknown'
}

function Get-HrrAdExternalIdSearchValues {
    param([Parameter(Mandatory)][object]$Recipient)

    $id = $Recipient.ExternalDirectoryObjectId
    if (-not $id) { return @() }
    $values = @($id)
    $parsed = [guid]::Empty
    if ([guid]::TryParseExact($id, 'D', [ref]$parsed) -and $parsed -ne [guid]::Empty) {
        $prefix = switch (Get-HrrRecipientFamily $Recipient) {
            'Mailbox' { 'user' }
            'MailUser' { 'user' }
            'Group' { 'group' }
        }
        if ($prefix) { $values += "${prefix}_$id" }
    }
    return $values
}

function ConvertTo-HrrDisplayAdExternalId {
    param([AllowNull()][object]$Value)

    $text = [string]$Value
    if ($text -match '^(?i:user|group)_(.+)$') {
        $parsed = [guid]::Empty
        if ([guid]::TryParseExact($Matches[1], 'D', [ref]$parsed) -and $parsed -ne [guid]::Empty) {
            return $parsed.ToString()
        }
    }
    return $Value
}

function ConvertTo-HrrSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Recipient,
        [Parameter(Mandatory)]
        [ValidateSet('OnPremises', 'ExchangeOnline')]
        [string] $Side
    )

    $smtpValue = Get-HrrProperty $Recipient @('PrimarySmtpAddress', 'WindowsEmailAddress')
    $externalAddresses = @(Get-HrrProperty $Recipient @('EmailAddresses', 'proxyAddresses'))
    if (-not $smtpValue) {
        $primaryProxy = $externalAddresses | ForEach-Object { [string]$_ } |
            Where-Object { $_ -cmatch '^SMTP:' } | Select-Object -First 1
        if ($primaryProxy) {
            $smtpValue = $primaryProxy.Substring(5)
        }
    }
    $isDirSynced = ConvertTo-HrrBoolean (Get-HrrProperty $Recipient @('IsDirSynced'))
    $guid = ConvertTo-HrrGuid (Get-HrrProperty $Recipient @('ExchangeGuid'))
    $dn = Get-HrrProperty $Recipient @('DistinguishedName', 'Distinguishedname')
    $identity = if ($Side -eq 'ExchangeOnline') {
        Get-HrrProperty $Recipient @('ExternalDirectoryObjectId', 'Guid', 'Identity', 'DistinguishedName')
    } elseif ($dn) {
        [string]$dn
    } else {
        foreach ($name in @('ExternalDirectoryObjectId', 'Guid', 'Identity', 'DistinguishedName')) {
            $value = Get-HrrProperty $Recipient @($name)
            if (-not [string]::IsNullOrWhiteSpace([string]$value)) {
                [string]$value
                break
            }
        }
    }
    $externalEmail = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('ExternalEmailAddress', 'ExternalEmailAddressValue')) -Smtp
    $onlineRoutingAddress = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('RemoteRoutingAddress')) -Smtp
    if ($Side -eq 'ExchangeOnline' -and -not $onlineRoutingAddress) {
        if ($externalEmail -match '^[^@]+@[^@]+\.mail\.onmicrosoft\.(?:com|us|de|cn)$') {
            $onlineRoutingAddress = $externalEmail
        } else {
            $routingAddresses = @($externalAddresses | ForEach-Object {
                $address = ConvertTo-HrrNormalizedString $_ -Smtp
                if ($address -match '^[^@]+@[^@]+\.mail\.onmicrosoft\.(?:com|us|de|cn)$') { $address }
            } | Sort-Object -Unique)
            if ($routingAddresses.Count -eq 1) {
                $onlineRoutingAddress = $routingAddresses[0]
            }
        }
    }

    [pscustomobject]@{
        Side                       = $Side
        Identity                   = [string]$identity
        DisplayName                = [string](Get-HrrProperty $Recipient @('DisplayName', 'Name'))
        Alias                      = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('Alias', 'mailNickname', 'SamAccountName'))
        PrimarySmtpAddress         = ConvertTo-HrrNormalizedString $smtpValue -Smtp
        UserPrincipalName          = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('UserPrincipalName', 'UPN'))
        ExternalDirectoryObjectId  = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('ExternalDirectoryObjectId'))
        ADExternalDirectoryObjectId = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('msDS-ExternalDirectoryObjectId', 'ADExternalDirectoryObjectId'))
        ImmutableId                = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('ImmutableId', 'OnPremisesImmutableId', 'msDS-ConsistencyGuid'))
        ExchangeGuid               = $guid
        RemoteRoutingAddress       = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('RemoteRoutingAddress'))
        TargetAddress              = ConvertTo-HrrNormalizedString (Get-HrrProperty $Recipient @('TargetAddress'))
        ExternalEmailAddress       = $externalEmail
        OnlineRoutingAddress       = $onlineRoutingAddress
        RecipientType              = [string](Get-HrrProperty $Recipient @('RecipientType'))
        RecipientTypeDetails       = [string](Get-HrrProperty $Recipient @('RecipientTypeDetails', 'ObjectClass'))
        DistinguishedName          = [string]$dn
        IsDirSynced                = $isDirSynced
        EmailAddresses             = @($externalAddresses | ForEach-Object { [string]$_ })
        Raw                        = $Recipient
    }
}

function Get-HrrCorrelationKeys {
    param([Parameter(Mandatory)][object]$Snapshot)

    $keys = @(
        @{ Name = 'ExternalDirectoryObjectId'; Value = $Snapshot.ExternalDirectoryObjectId; Priority = 1 }
        @{ Name = 'ImmutableId'; Value = $Snapshot.ImmutableId; Priority = 2 }
        @{ Name = 'PrimarySmtpAddress'; Value = $Snapshot.PrimarySmtpAddress; Priority = 3 }
        @{ Name = 'UserPrincipalName'; Value = $Snapshot.UserPrincipalName; Priority = 4 }
        @{ Name = 'ExchangeGuid'; Value = $(if ($Snapshot.ExchangeGuid -and $Snapshot.ExchangeGuid -notlike 'INVALID:*') { $Snapshot.ExchangeGuid.ToLowerInvariant() }); Priority = 5 }
        @{ Name = 'Alias'; Value = $Snapshot.Alias; Priority = 6 }
    )
    return @($keys | Where-Object { $_.Value })
}

function Test-HrrStrongIdentityConflict {
    param(
        [Parameter(Mandatory)][object]$Left,
        [Parameter(Mandatory)][object]$Right
    )

    foreach ($propertyName in @('ExternalDirectoryObjectId', 'ImmutableId')) {
        $leftValue = $Left.$propertyName
        $rightValue = $Right.$propertyName
        if ($leftValue -and $rightValue -and $leftValue -ne $rightValue) {
            return $propertyName
        }
    }
    return $null
}

function Add-HrrCorrelationIndexEntry {
    param([hashtable]$Index, [AllowNull()][object]$Key, [object]$Value)

    if (-not $Key) { return }
    $indexKey = [string]$Key
    if (-not $Index.ContainsKey($indexKey)) {
        $Index[$indexKey] = [System.Collections.Generic.List[object]]::new()
    }
    $Index[$indexKey].Add($Value)
}

function Get-HrrCorrelations {
    param(
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$OnPrem,
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$Online,
        [AllowEmptyCollection()]
        [object[]]$DirectoryObjects = @(),
        [int]$ProgressId = -1
    )

    $results = [System.Collections.Generic.List[object]]::new()
    $claimedOnPrem = @{}
    $indexes = @{}
    $onPremByDn = @{}
    $directoryByDn = @{}
    $directoryByExternalId = @{}
    $indexNames = @('ExternalDirectoryObjectId', 'ImmutableId', 'PrimarySmtpAddress', 'UserPrincipalName', 'ExchangeGuid', 'Alias')
    $indexTotal = $OnPrem.Count + $DirectoryObjects.Count
    $indexCount = 0
    foreach ($local in $OnPrem) {
        $family = Get-HrrRecipientFamily $local
        if (-not $indexes.ContainsKey($family)) {
            $indexes[$family] = @{}
            foreach ($name in $indexNames) { $indexes[$family][$name] = @{} }
        }
        foreach ($name in $indexNames) {
            Add-HrrCorrelationIndexEntry -Index $indexes[$family][$name] -Key $local.$name -Value $local
        }
        Add-HrrCorrelationIndexEntry -Index $onPremByDn -Key $local.DistinguishedName -Value $local
        $indexCount++
        if ($ProgressId -ge 0 -and ($indexCount -eq 1 -or $indexCount -eq $indexTotal -or $indexCount % 100 -eq 0)) {
            Write-Progress -Id $ProgressId -Activity 'Hybrid recipient reconciliation' `
                -Status ("Indexing on-premises and AD objects {0} of {1}..." -f $indexCount, $indexTotal) `
                -PercentComplete (68 + [int](2 * $indexCount / [Math]::Max(1, $indexTotal)))
        }
    }
    foreach ($directoryObject in $DirectoryObjects) {
        Add-HrrCorrelationIndexEntry -Index $directoryByDn -Key $directoryObject.DistinguishedName -Value $directoryObject
        Add-HrrCorrelationIndexEntry -Index $directoryByExternalId -Key $directoryObject.ADExternalDirectoryObjectId -Value $directoryObject
        $indexCount++
        if ($ProgressId -ge 0 -and ($indexCount -eq 1 -or $indexCount -eq $indexTotal -or $indexCount % 100 -eq 0)) {
            Write-Progress -Id $ProgressId -Activity 'Hybrid recipient reconciliation' `
                -Status ("Indexing on-premises and AD objects {0} of {1}..." -f $indexCount, $indexTotal) `
                -PercentComplete (68 + [int](2 * $indexCount / [Math]::Max(1, $indexTotal)))
        }
    }
    $cloudCount = 0
    foreach ($cloud in $Online) {
        if ($ProgressId -ge 0 -and ($cloudCount -eq 0 -or $cloudCount % 100 -eq 0)) {
            Write-Progress -Id $ProgressId -Activity 'Hybrid recipient reconciliation' `
                -Status ("Correlating Exchange Online recipients {0} of {1}..." -f $cloudCount, $Online.Count) `
                -PercentComplete (70 + [int](5 * $cloudCount / [Math]::Max(1, $Online.Count)))
        }
        $cloudCount++
        $cloudFamily = Get-HrrRecipientFamily $cloud
        $candidates = @()
        $matchMethod = $null
        $identityConflict = $null
        $keys = Get-HrrCorrelationKeys $cloud
        foreach ($key in $keys) {
            $matches = @(
                if ($indexes.ContainsKey($cloudFamily) -and $indexes[$cloudFamily][$key.Name].ContainsKey([string]$key.Value)) {
                    $indexes[$cloudFamily][$key.Name][[string]$key.Value]
                }
            )
            if ($matches.Count -eq 0) {
                if ($key.Name -eq 'ExternalDirectoryObjectId') {
                    $adIdMatches = @(
                        foreach ($adId in (Get-HrrAdExternalIdSearchValues $cloud)) {
                            if ($directoryByExternalId.ContainsKey([string]$adId)) {
                                $directoryByExternalId[[string]$adId]
                            }
                        }
                    )
                    if ($adIdMatches.Count -gt 1) {
                        $matchMethod = 'ADExternalDirectoryObjectId'
                        $identityConflict = 'DuplicateADExternalDirectoryObjectId'
                        break
                    } elseif ($adIdMatches.Count -eq 1) {
                        $adDn = $adIdMatches[0].DistinguishedName
                        $adMatchedRecipients = @(
                            if ($adDn -and $onPremByDn.ContainsKey([string]$adDn)) {
                                $onPremByDn[[string]$adDn]
                            }
                        )
                        if ($adMatchedRecipients.Count -gt 1) {
                            $matchMethod = 'ADExternalDirectoryObjectId'
                            $identityConflict = 'DuplicateADRecipientMapping'
                            break
                        } elseif ($adMatchedRecipients.Count -eq 1) {
                            $candidate = $adMatchedRecipients[0]
                            if ((Get-HrrRecipientFamily $candidate) -ne $cloudFamily) {
                                continue
                            }
                            $conflict = Test-HrrStrongIdentityConflict -Left $cloud -Right $candidate
                            if ($conflict) {
                                $matchMethod = 'ADExternalDirectoryObjectId'
                                $identityConflict = $conflict
                                break
                            }
                            $candidate.ADExternalDirectoryObjectId = $adIdMatches[0].ADExternalDirectoryObjectId
                            $candidates = @($candidate)
                            $matchMethod = 'ADExternalDirectoryObjectId'
                            break
                        }
                    }
                }
                continue
            }
            if ($matches.Count -gt 1) {
                $candidates = $matches
                $matchMethod = $key.Name
                break
            }

            $candidate = $matches[0]
            $adForCandidate = @(
                if ($candidate.DistinguishedName -and $directoryByDn.ContainsKey([string]$candidate.DistinguishedName)) {
                    $directoryByDn[[string]$candidate.DistinguishedName]
                }
            )
            if ($adForCandidate.Count -gt 1) {
                $identityConflict = 'AmbiguousADObjectMapping'
                break
            }
            if ($adForCandidate.Count -eq 1) {
                $adExternalId = $adForCandidate[0].ADExternalDirectoryObjectId
                if ($cloud.ExternalDirectoryObjectId -and $adExternalId -and
                    @(Get-HrrAdExternalIdSearchValues $cloud) -notcontains $adExternalId) {
                    $identityConflict = 'ADExternalDirectoryObjectId'
                    break
                }
                $candidate.ADExternalDirectoryObjectId = $adExternalId
            }
            $conflict = Test-HrrStrongIdentityConflict -Left $cloud -Right $candidate
            if ($conflict) {
                $identityConflict = $conflict
                break
            }
            $candidates = @($candidate)
            $matchMethod = $key.Name
            break
        }

        if ($candidates.Count -eq 1) {
            $keyId = [string]$candidates[0].Identity
            if ([string]::IsNullOrWhiteSpace($keyId)) {
                $results.Add([pscustomobject]@{
                    Online = $cloud; OnPrem = $null; MatchMethod = $matchMethod
                    MatchConfidence = 'Ambiguous'; IdentityConflict = 'MissingOnPremisesIdentity'
                    Scenario = @('DuplicateOrAmbiguousMatch', 'ManualInvestigationRequired')
                })
                continue
            }
            if ($claimedOnPrem.ContainsKey($keyId)) {
                $prior = $claimedOnPrem[$keyId]
                if ($prior) {
                    $prior.OnPrem = $null
                    $prior.MatchConfidence = 'Ambiguous'
                    $prior.IdentityConflict = 'ManyToOne'
                    $prior.Scenario = @('DuplicateOrAmbiguousMatch')
                }
                $results.Add([pscustomobject]@{
                    Online = $cloud; OnPrem = $null; MatchMethod = $matchMethod
                    MatchConfidence = 'Ambiguous'; IdentityConflict = 'ManyToOne'
                    Scenario = @('DuplicateOrAmbiguousMatch')
                })
                continue
            }
            $matchedResult = [pscustomobject]@{
                Online = $cloud; OnPrem = $candidates[0]; MatchMethod = $matchMethod
                MatchConfidence = if ($matchMethod -in @('ExternalDirectoryObjectId', 'ADExternalDirectoryObjectId', 'ImmutableId')) { 'High' } elseif ($matchMethod -in @('PrimarySmtpAddress', 'UserPrincipalName', 'ExchangeGuid')) { 'Medium' } else { 'Low' }
                IdentityConflict = $null; Scenario = @()
            }
            $claimedOnPrem[$keyId] = $matchedResult
            $results.Add($matchedResult)
        } elseif ($candidates.Count -gt 1) {
            $results.Add([pscustomobject]@{
                Online = $cloud; OnPrem = $null; MatchMethod = $matchMethod
                MatchConfidence = 'Ambiguous'; IdentityConflict = 'DuplicateIdentifier'
                Scenario = @('DuplicateOrAmbiguousMatch')
            })
        } else {
            $scenario = if ($identityConflict -in @('ExternalDirectoryObjectId', 'ADExternalDirectoryObjectId')) {
                @('ExternalDirectoryObjectIdMismatch', 'ManualInvestigationRequired')
            } elseif ($identityConflict -like 'DuplicateAD*' -or $identityConflict -in @('DuplicateADRecipientMapping', 'AmbiguousADObjectMapping')) {
                @('DuplicateOrAmbiguousMatch', 'ManualInvestigationRequired')
            } elseif ($identityConflict) {
                @('ImmutableIdMismatch', 'ManualInvestigationRequired')
            } else {
                @('OnlyInExchangeOnline')
            }
            $results.Add([pscustomobject]@{
                Online = $cloud; OnPrem = $null; MatchMethod = $null
                MatchConfidence = 'None'; IdentityConflict = $identityConflict
                Scenario = $scenario
            })
        }
    }

    if ($ProgressId -ge 0 -and $Online.Count -gt 0) {
        Write-Progress -Id $ProgressId -Activity 'Hybrid recipient reconciliation' `
            -Status ("Correlating Exchange Online recipients {0} of {1}..." -f $cloudCount, $Online.Count) `
            -PercentComplete 75
    }
    $matchedIds = @{}
    foreach ($result in $results) {
        if ($result.OnPrem) {
            $matchedIds[[string]$result.OnPrem.Identity] = $true
        }
    }
    foreach ($local in $OnPrem) {
        if (-not $matchedIds.ContainsKey([string]$local.Identity)) {
            $results.Add([pscustomobject]@{
                Online = $null; OnPrem = $local; MatchMethod = $null
                MatchConfidence = 'None'; IdentityConflict = $null
                Scenario = @('OnlyOnPremises')
            })
        }
    }
    return $results.ToArray()
}

function Add-HrrScenario {
    param(
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][System.Collections.Generic.List[string]]$Scenarios,
        [Parameter(Mandatory)][string]$Scenario
    )
    if (-not $Scenarios.Contains($Scenario)) {
        $Scenarios.Add($Scenario)
    }
}

function Add-HrrRecordScenario {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$Scenario
    )
    if (@($Record.DiscrepancyType) -notcontains $Scenario) {
        $Record.DiscrepancyType = @($Record.DiscrepancyType) + $Scenario
    }
    if ($Scenario -ne 'MatchingNoDiscrepancies') {
        $Record.ReconciliationStatus = 'Discrepancy'
    }
}

function Add-HrrPlannedAction {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][object]$Changes
    )
    $action = [pscustomobject]@{
        Type = $Type
        Description = $Description
        Changes = $Changes
    }
    $Record.PlannedActions = @($Record.PlannedActions) + $action
    $Record.RemediationEligible = $true
    $Record.RemediationAction = (@($Record.PlannedActions | ForEach-Object Description) -join '; ')
    $Record.ProposedChanges = @($Record.PlannedActions | ForEach-Object Changes)
}

function Compare-HrrPair {
    param([Parameter(Mandatory)][object]$Correlation)

    $scenarios = [System.Collections.Generic.List[string]]::new()
    foreach ($scenario in $Correlation.Scenario) {
        Add-HrrScenario $scenarios $scenario
    }
    $cloud = $Correlation.Online
    $local = $Correlation.OnPrem
    if ($cloud -and $local) {
        if ((Get-HrrRecipientFamily $local) -eq 'Mailbox' -and (Get-HrrRecipientFamily $cloud) -eq 'Mailbox') {
            $cloudGuid = $cloud.ExchangeGuid
            $localGuid = $local.ExchangeGuid
            if ($cloudGuid -like 'INVALID:*' -or $localGuid -like 'INVALID:*') {
                Add-HrrScenario $scenarios 'InvalidExchangeGuid'
            } elseif (-not $localGuid) {
                Add-HrrScenario $scenarios 'ExchangeGuidMissingOnPremises'
            } elseif (-not $cloudGuid) {
                Add-HrrScenario $scenarios 'ExchangeGuidMissingOnline'
            } elseif ($localGuid -ne $cloudGuid) {
                Add-HrrScenario $scenarios 'ExchangeGuidMismatch'
            }
        }

        if ($local.RecipientTypeDetails -match '^(?i)Remote.*Mailbox$') {
            if ($local.RemoteRoutingAddress -and $cloud.OnlineRoutingAddress -and $local.RemoteRoutingAddress -ne $cloud.OnlineRoutingAddress) {
                Add-HrrScenario $scenarios 'RemoteRoutingAddressMismatch'
            } elseif (-not $local.RemoteRoutingAddress) {
                Add-HrrScenario $scenarios 'RemoteRoutingAddressMissingOnPremises'
            } elseif (-not $cloud.OnlineRoutingAddress) {
                Add-HrrScenario $scenarios 'RemoteRoutingAddressMissingOnline'
            }
        }

        if ($local.ExternalDirectoryObjectId -and $cloud.ExternalDirectoryObjectId -and $local.ExternalDirectoryObjectId -ne $cloud.ExternalDirectoryObjectId) {
            Add-HrrScenario $scenarios 'ExternalDirectoryObjectIdMismatch'
        }
        if ($local.UserPrincipalName -and $cloud.UserPrincipalName -and $local.UserPrincipalName -ne $cloud.UserPrincipalName) {
            Add-HrrScenario $scenarios 'UserPrincipalNameMismatch'
        }
        if ($local.Alias -and $cloud.Alias -and $local.Alias -ne $cloud.Alias) {
            Add-HrrScenario $scenarios 'AliasMismatch'
        }
        if ($local.PrimarySmtpAddress -and $cloud.PrimarySmtpAddress -and $local.PrimarySmtpAddress -ne $cloud.PrimarySmtpAddress) {
            Add-HrrScenario $scenarios 'PrimarySmtpAddressMismatch'
        }
        if ($local.TargetAddress -and $local.RemoteRoutingAddress -and
            $local.TargetAddress -ne $local.RemoteRoutingAddress) {
            Add-HrrScenario $scenarios 'TargetAddressMismatch'
        }
        if ($local.RemoteRoutingAddress -and $local.RemoteRoutingAddress -notmatch '^[^@\s]+@[^@\s]+$') {
            Add-HrrScenario $scenarios 'InvalidRemoteRoutingAddress'
        }
        if ((Get-HrrRecipientClass $local) -ne (Get-HrrRecipientClass $cloud)) {
            Add-HrrScenario $scenarios 'RecipientTypeMismatch'
        }
        if ($null -ne $cloud.IsDirSynced -and -not [bool]$cloud.IsDirSynced) {
            Add-HrrScenario $scenarios 'UnexpectedIsDirSyncedStatus'
        }
    }

    $displayObject = if ($cloud) { $cloud } else { $local }
    $localSmtpAddresses = @($local.EmailAddresses | Where-Object { [string]$_ -match '^(?i:smtp:)' } |
        ForEach-Object { ConvertTo-HrrNormalizedString $_ -Smtp } | Sort-Object -Unique)
    $cloudSmtpAddresses = @($cloud.EmailAddresses | Where-Object { [string]$_ -match '^(?i:smtp:)' } |
        ForEach-Object { ConvertTo-HrrNormalizedString $_ -Smtp } | Sort-Object -Unique)
    $proxyAddressDifferences = @()
    if ($cloud -and $local) {
        $proxyAddressDifferences = @(
            Compare-Object -ReferenceObject $localSmtpAddresses -DifferenceObject $cloudSmtpAddresses |
                ForEach-Object { $_.SideIndicator + ':' + $_.InputObject }
        )
    }
    if ($proxyAddressDifferences.Count -gt 0) {
        Add-HrrScenario $scenarios 'ProxyAddressDifference'
    }
    if ($cloud -and $local -and $scenarios.Count -eq 0) {
        Add-HrrScenario $scenarios 'MatchingNoDiscrepancies'
    }
    [pscustomobject]@{
        DisplayName = $displayObject.DisplayName
        Alias = $displayObject.Alias
        PrimarySmtpAddress = $displayObject.PrimarySmtpAddress
        UserPrincipalName = $displayObject.UserPrincipalName
        RecipientType = $displayObject.RecipientTypeDetails
        ExternalDirectoryObjectId = $displayObject.ExternalDirectoryObjectId
        OnPremADExternalDirectoryObjectId = $local.ADExternalDirectoryObjectId
        IsDirSynced = $cloud.IsDirSynced
        IdentityConflict = $Correlation.IdentityConflict
        OnPremExchangeGuid = $local.ExchangeGuid
        OnlineExchangeGuid = $cloud.ExchangeGuid
        OnPremRemoteRoutingAddress = $local.RemoteRoutingAddress
        OnlineRoutingAddress = $cloud.OnlineRoutingAddress
        OnlineExternalEmailAddress = $cloud.ExternalEmailAddress
        OnPremProxyAddresses = @($local.EmailAddresses)
        OnlineProxyAddresses = @($cloud.EmailAddresses)
        ProxyAddressDifferences = $proxyAddressDifferences
        MatchMethod = $Correlation.MatchMethod
        MatchConfidence = $Correlation.MatchConfidence
        ReconciliationStatus = if ($scenarios.Count -eq 1 -and $scenarios[0] -eq 'MatchingNoDiscrepancies') { 'Match' } else { 'Discrepancy' }
        DiscrepancyType = @($scenarios.ToArray())
        RemediationEligible = $false
        RemediationAction = $null
        RemediationStatus = 'NotRequested'
        AdObjectStatus = $null
        AdProvisioningStatus = $null
        AdRequiredObjectType = $null
        RecommendedExchangeAction = $null
        AdCorrelationMethod = $null
        AdObjectIdentity = $null
        RemediationChecks = @()
        RemoteRoutingDomain = $null
        PlannedActions = @()
        ProposedChanges = @()
        ErrorMessage = $null
        Online = $cloud
        OnPrem = $local
    }
}

function Get-HrrLdapEscapedValue {
    param([Parameter(Mandatory)][string]$Value)
    return $Value.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace(([char]0).ToString(), '\00')
}

function Get-HrrReportRow {
    param([Parameter(Mandatory)][object]$Record)

    [pscustomobject]@{
        DisplayName = $Record.DisplayName
        Alias = $Record.Alias
        PrimarySmtpAddress = $Record.PrimarySmtpAddress
        UserPrincipalName = $Record.UserPrincipalName
        RecipientType = $Record.RecipientType
        ExternalDirectoryObjectId = $Record.ExternalDirectoryObjectId
        OnPremADExternalDirectoryObjectId = ConvertTo-HrrDisplayAdExternalId $Record.OnPremADExternalDirectoryObjectId
        IsDirSynced = $Record.IsDirSynced
        OnPremExchangeGuid = $Record.OnPremExchangeGuid
        OnlineExchangeGuid = $Record.OnlineExchangeGuid
        OnPremRemoteRoutingAddress = $Record.OnPremRemoteRoutingAddress
        OnlineRoutingAddress = $Record.OnlineRoutingAddress
        OnlineExternalEmailAddress = $Record.OnlineExternalEmailAddress
        OnPremProxyAddresses = @($Record.OnPremProxyAddresses) -join ';'
        OnlineProxyAddresses = @($Record.OnlineProxyAddresses) -join ';'
        ProxyAddressDifferences = @($Record.ProxyAddressDifferences) -join ';'
        MatchMethod = $Record.MatchMethod
        MatchConfidence = $Record.MatchConfidence
        ProposedChanges = @($Record.ProposedChanges | ForEach-Object {
            ConvertTo-Json -InputObject $_ -Depth 5 -Compress
        }) -join ';'
        ReconciliationStatus = $Record.ReconciliationStatus
        DiscrepancyType = ($Record.DiscrepancyType -join ';')
        AdObjectStatus = $Record.AdObjectStatus
        AdProvisioningStatus = $Record.AdProvisioningStatus
        AdRequiredObjectType = $Record.AdRequiredObjectType
        RecommendedExchangeAction = $Record.RecommendedExchangeAction
        AdCorrelationMethod = $Record.AdCorrelationMethod
        AdObjectIdentity = $Record.AdObjectIdentity
        RemediationChecks = @($Record.RemediationChecks) -join ';'
        RemediationEligible = $Record.RemediationEligible
        RemediationAction = $Record.RemediationAction
        RemediationStatus = $Record.RemediationStatus
        ErrorMessage = $Record.ErrorMessage
    }
}
