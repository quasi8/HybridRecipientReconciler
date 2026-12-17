function Get-HrrAdObjectKind {
    param([Parameter(Mandatory)][object]$DirectoryObject)

    $classes = @(Get-HrrProperty $DirectoryObject.Raw @('ObjectClass', 'objectClass') |
        ForEach-Object { ([string]$_).ToLowerInvariant() })
    if ($classes -contains 'user') { return 'User' }
    if ($classes -contains 'contact') { return 'Contact' }
    if ($classes -contains 'group') { return 'Group' }
    return 'Unknown'
}

function New-HrrAdObjectIndex {
    param([AllowEmptyCollection()][Parameter(Mandatory)][object[]]$DirectoryObjects)

    $indexes = @{
        ExternalDirectoryObjectId = @{}
        PrimarySmtpAddress = @{}
        UserPrincipalName = @{}
        Alias = @{}
        ExchangeGuid = @{}
    }
    for ($i = 0; $i -lt $DirectoryObjects.Count; $i++) {
        $directoryObject = $DirectoryObjects[$i]
        $valuesByName = @{
            ExternalDirectoryObjectId = @($directoryObject.ADExternalDirectoryObjectId, $directoryObject.Raw.'msDS-ExternalDirectoryObjectId')
            PrimarySmtpAddress = @($directoryObject.PrimarySmtpAddress, $directoryObject.Raw.mail, $directoryObject.Raw.proxyAddresses)
            UserPrincipalName = @($directoryObject.UserPrincipalName, $directoryObject.Raw.userPrincipalName)
            Alias = @($directoryObject.Alias, $directoryObject.Raw.mailNickname, $directoryObject.Raw.sAMAccountName)
            ExchangeGuid = @($directoryObject.ExchangeGuid)
        }
        foreach ($name in $valuesByName.Keys) {
            $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($value in @($valuesByName[$name] | ForEach-Object { $_ })) {
                $normalized = ConvertTo-HrrNormalizedString $value -Smtp:($name -ne 'ExternalDirectoryObjectId')
                if ($normalized -and $seen.Add($normalized)) {
                    if (-not $indexes[$name].ContainsKey($normalized)) {
                        $indexes[$name][$normalized] = [System.Collections.Generic.List[int]]::new()
                    }
                    $indexes[$name][$normalized].Add($i)
                }
            }
        }
    }
    return @{ Objects = $DirectoryObjects; Indexes = $indexes }
}

function Get-HrrAdObjectMatch {
    param(
        [Parameter(Mandatory)][object]$Recipient,
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$DirectoryObjects,
        [hashtable]$DirectoryIndex
    )

    if (-not $DirectoryIndex) { $DirectoryIndex = New-HrrAdObjectIndex -DirectoryObjects $DirectoryObjects }
    $adExternalIdValues = @(Get-HrrAdExternalIdSearchValues $Recipient)
    foreach ($key in (Get-HrrCorrelationKeys $Recipient)) {
        $indexName = if ($key.Name -in @('ExternalDirectoryObjectId', 'PrimarySmtpAddress', 'UserPrincipalName', 'Alias')) { $key.Name } else { 'ExchangeGuid' }
        $values = if ($key.Name -eq 'ExternalDirectoryObjectId') { $adExternalIdValues } else { @($key.Value) }
        $matchedIndices = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($value in $values) {
            if ($DirectoryIndex.Indexes[$indexName].ContainsKey([string]$value)) {
                foreach ($index in $DirectoryIndex.Indexes[$indexName][[string]$value]) {
                    [void]$matchedIndices.Add($index)
                }
            }
        }
        if ($matchedIndices.Count -gt 0) {
            return [pscustomobject]@{
                Objects = @($matchedIndices | Sort-Object | ForEach-Object { $DirectoryIndex.Objects[$_] })
                MatchMethod = "AD$($key.Name)"
            }
        }
    }
    return [pscustomobject]@{ Objects = @(); MatchMethod = $null }
}

function Get-HrrProvisioningHandler {
    param([Parameter(Mandatory)][object]$OnlineRecipient)

    $type = [string]$OnlineRecipient.RecipientTypeDetails
    switch -Regex ($type) {
        '^(?i)(UserMailbox|SharedMailbox|RoomMailbox|EquipmentMailbox|RemoteUserMailbox|RemoteSharedMailbox|RemoteRoomMailbox|RemoteEquipmentMailbox)$' {
            return [pscustomobject]@{ AdKind = 'User'; Cmdlet = 'Enable-RemoteMailbox'; RecipientKind = $type }
        }
        '^(?i)(MailUser|GuestMailUser)$' {
            return [pscustomobject]@{ AdKind = 'User'; Cmdlet = 'Enable-MailUser'; RecipientKind = $type }
        }
        '^(?i)(MailContact)$' {
            return [pscustomobject]@{ AdKind = 'Contact'; Cmdlet = 'Enable-MailContact'; RecipientKind = $type }
        }
        '^(?i)(MailUniversalDistributionGroup|MailUniversalSecurityGroup|MailNonUniversalGroup)$' {
            return [pscustomobject]@{ AdKind = 'Group'; Cmdlet = 'Enable-DistributionGroup'; RecipientKind = $type }
        }
        default { return $null }
    }
}

function New-HrrOnPremRecipientIndex {
    param([AllowEmptyCollection()][Parameter(Mandatory)][object[]]$Recipients)

    $index = @{
        PrimarySmtpAddress = @{}
        Alias = @{}
        UserPrincipalName = @{}
        DistinguishedName = @{}
        EmailAddresses = @{}
        RemoteRoutingAddress = @{}
        ExchangeGuid = @{}
        NullPrimarySmtpCount = 0
    }
    foreach ($recipient in $Recipients) {
        foreach ($name in @('PrimarySmtpAddress', 'Alias', 'UserPrincipalName', 'DistinguishedName', 'RemoteRoutingAddress', 'ExchangeGuid')) {
            $value = $recipient.$name
            if ($name -eq 'PrimarySmtpAddress' -and $null -eq $value) {
                $index.NullPrimarySmtpCount++
            } elseif ($null -ne $value -and ($value -ne '' -or $name -eq 'PrimarySmtpAddress')) {
                $key = [string]$value
                if (-not $index[$name].ContainsKey($key)) {
                    $index[$name][$key] = [System.Collections.Generic.List[object]]::new()
                }
                $index[$name][$key].Add($recipient)
            }
        }
        foreach ($address in $recipient.EmailAddresses) {
            $value = ConvertTo-HrrNormalizedString $address -Smtp
            if ($value) { Add-HrrCorrelationIndexEntry -Index $index.EmailAddresses -Key $value -Value $recipient }
        }
    }
    return $index
}

function Test-HrrOnPremRecipientConflict {
    param(
        [Parameter(Mandatory)][hashtable]$Index,
        [Parameter(Mandatory)][object]$Online,
        [AllowNull()][string]$AdIdentity
    )

    if ($null -eq $Online.PrimarySmtpAddress) {
        if ($Index.NullPrimarySmtpCount -gt 0) { return $true }
    } elseif ($Index.PrimarySmtpAddress.ContainsKey([string]$Online.PrimarySmtpAddress)) {
        return $true
    }
    foreach ($name in @('Alias', 'UserPrincipalName')) {
        if ($Online.$name -and $Index[$name].ContainsKey([string]$Online.$name)) { return $true }
    }
    if ($AdIdentity -and $Index.DistinguishedName.ContainsKey($AdIdentity)) { return $true }
    foreach ($address in $Online.EmailAddresses) {
        $value = ConvertTo-HrrNormalizedString $address -Smtp
        if ($value -and $Index.EmailAddresses.ContainsKey($value)) { return $true }
    }
    return $false
}

function Test-HrrOnPremOtherRecipient {
    param(
        [Parameter(Mandatory)][hashtable]$Index,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Value,
        [AllowNull()][object]$DistinguishedName
    )

    if ($Index[$Name].ContainsKey($Value)) {
        foreach ($recipient in $Index[$Name][$Value]) {
            if ($recipient.DistinguishedName -ne $DistinguishedName) { return $true }
        }
    }
    return $false
}

function Get-HrrAssessmentCommand {
    param([Parameter(Mandatory)][string]$Name, [AllowNull()][hashtable]$Cache)

    if ($null -eq $Cache) {
        return Get-HrrOnPremisesCommand -Name $Name -Optional
    }
    if (-not $Cache.ContainsKey($Name)) {
        try {
            $Cache[$Name] = @{ Command = Get-HrrOnPremisesCommand -Name $Name -Optional; Error = $null }
        } catch {
            $Cache[$Name] = @{ Command = $null; Error = $_.Exception.Message }
        }
    }
    if ($Cache[$Name].Error) { throw $Cache[$Name].Error }
    return $Cache[$Name].Command
}

function Get-HrrProvisioningAssessment {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][object]$DirectoryInventory,
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$OnPremRecipients,
        [AllowNull()][string]$RemoteRoutingDomain,
        [string[]]$ExcludedTypes = @(),
        [hashtable]$DirectoryIndex,
        [hashtable]$OnPremIndex,
        [hashtable]$CommandCache
    )

    $record.AdProvisioningStatus = $null
    $record.AdRequiredObjectType = $null
    $record.RecommendedExchangeAction = $null
    $record.AdCorrelationMethod = $null
    $record.AdObjectIdentity = $null
    $record.RemediationChecks = @()
    if (-not $Record.Online -or $Record.OnPrem) {
        return
    }

    if (-not $DirectoryInventory.Available) {
        $handler = Get-HrrProvisioningHandler $Record.Online
        $record.AdProvisioningStatus = 'ManualADProvisioningRequired'
        $record.AdRequiredObjectType = if ($handler) { $handler.AdKind } else { 'Undetermined; verify in Active Directory' }
        $record.RecommendedExchangeAction = if ($handler) { "Verify or provision the correct AD object, then use $($handler.Cmdlet)" } else { 'Verify or provision the correct AD object manually, then enable its Exchange recipient' }
        $record.ErrorMessage = $DirectoryInventory.Error
        Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
        Add-HrrRecordScenario $record 'ADLookupUnavailable'
        return
    }

    $match = Get-HrrAdObjectMatch -Recipient $Record.Online -DirectoryObjects $DirectoryInventory.Objects -DirectoryIndex $DirectoryIndex
    if ($match.Objects.Count -eq 0) {
        if ($DirectoryInventory.Source -notin @('ActiveDirectoryModule', 'ActiveDirectoryLdap')) {
            $handler = Get-HrrProvisioningHandler $Record.Online
            $record.AdProvisioningStatus = 'ManualADProvisioningRequired'
            $record.AdRequiredObjectType = if ($handler) { $handler.AdKind } else { 'Depends on Exchange recipient type' }
            $record.RecommendedExchangeAction = 'Confirm absence with an authoritative AD search; then manually provision the required object'
            $record.ErrorMessage = 'The reduced Exchange directory inventory cannot prove that all non-mail-enabled AD object types are absent.'
            Add-HrrRecordScenario $record 'ADLookupIncomplete'
            Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
            return
        }
        $handler = Get-HrrProvisioningHandler $Record.Online
        if (-not $Record.Online.PrimarySmtpAddress -and -not $Record.Online.UserPrincipalName -and
            -not $Record.Online.Alias -and @($Record.Online.EmailAddresses).Count -eq 0) {
            $record.AdProvisioningStatus = 'ManualADProvisioningRequired'
            $record.AdRequiredObjectType = if ($handler) { $handler.AdKind } else { 'Unable to determine without a stable identity attribute' }
            $record.RecommendedExchangeAction = 'Manually identify the AD object; do not provision automatically'
            $record.ErrorMessage = 'No stable SMTP, UPN, alias, or proxy address is available for AD lookup.'
            Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
            Add-HrrRecordScenario $record 'ManualInvestigationRequired'
            return
        }
        $record.AdProvisioningStatus = 'NoCorrespondingADAccountFound'
        $record.AdRequiredObjectType = if ($handler) { $handler.AdKind } else { 'Depends on Exchange recipient type; unsupported recipient requires investigation' }
        $record.RecommendedExchangeAction = if ($handler) { "Manually provision an existing '$($handler.AdKind)' object, then use $($handler.Cmdlet)" } else { 'Manually provision the required AD object and determine a supported Exchange recipient action' }
        Add-HrrRecordScenario $record 'NoCorrespondingADAccountFound'
        Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
        return
    }
    if ($match.Objects.Count -gt 1) {
        $record.AdProvisioningStatus = 'ExistingADAccountConflictingOrIncompatibleAttributes'
        $record.ErrorMessage = "Multiple AD objects matched using $($match.MatchMethod)."
        Add-HrrRecordScenario $record 'ExistingADAccountConflictingOrIncompatibleAttributes'
        Add-HrrRecordScenario $record 'ManualInvestigationRequired'
        return
    }

    $adObject = $match.Objects[0]
    $handler = Get-HrrProvisioningHandler $Record.Online
    $record.AdCorrelationMethod = $match.MatchMethod
    $record.AdObjectIdentity = $adObject.DistinguishedName
    $record.AdObjectStatus = 'ExistingADAccountWithoutExchangeRecipient'
    if (-not $record.AdObjectIdentity) {
        $record.AdObjectIdentity = [string](Get-HrrProperty $adObject.Raw @('DistinguishedName', 'Identity'))
    }
    $record.AdRequiredObjectType = if ($handler) { $handler.AdKind } else { 'Existing AD object of a supported type' }
    $record.RecommendedExchangeAction = if ($handler) { $handler.Cmdlet } else { 'Manual Exchange recipient provisioning; recipient type is unsupported' }
    $record.OnPremADExternalDirectoryObjectId = $adObject.ADExternalDirectoryObjectId

    if (-not $handler) {
        $record.AdProvisioningStatus = 'ExistingADAccountConflictingOrIncompatibleAttributes'
        Add-HrrRecordScenario $record 'UnsupportedRecipientType'
        Add-HrrRecordScenario $record 'ExistingADAccountConflictingOrIncompatibleAttributes'
        Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
        return
    }

    if (-not $OnPremIndex) { $OnPremIndex = New-HrrOnPremRecipientIndex -Recipients $OnPremRecipients }
    $checks = [System.Collections.Generic.List[string]]::new()
    if ($Record.IdentityConflict) {
        $checks.Add("Recipient correlation is blocked by conflicting $($Record.IdentityConflict) values.")
    }
    if ($Record.Online.ExternalDirectoryObjectId -and $adObject.ADExternalDirectoryObjectId -and
        @(Get-HrrAdExternalIdSearchValues $Record.Online) -notcontains $adObject.ADExternalDirectoryObjectId) {
        $checks.Add('The Exchange Online ExternalDirectoryObjectId conflicts with the AD msDS-ExternalDirectoryObjectId value.')
    }
    if ($match.MatchMethod -eq 'ADAlias') {
        $checks.Add('The AD match is based only on alias; a unique SMTP or UPN match is required for automatic provisioning.')
    }
    $kind = Get-HrrAdObjectKind $adObject
    if ($kind -ne $handler.AdKind) {
        $checks.Add("AD object is '$kind'; expected '$($handler.AdKind)'.")
    }
    $adPrimarySmtp = ConvertTo-HrrNormalizedString (Get-HrrProperty $adObject.Raw @('mail')) -Smtp
    $adUpn = ConvertTo-HrrNormalizedString (Get-HrrProperty $adObject.Raw @('userPrincipalName'))
    $adAlias = ConvertTo-HrrNormalizedString (Get-HrrProperty $adObject.Raw @('mailNickname'))
    if ($adPrimarySmtp -and $Record.Online.PrimarySmtpAddress -and
        $adPrimarySmtp -ne $Record.Online.PrimarySmtpAddress -and
        @($adObject.EmailAddresses | ForEach-Object { ConvertTo-HrrNormalizedString $_ -Smtp }) -notcontains $Record.Online.PrimarySmtpAddress) {
        $checks.Add("Existing AD mail value '$adPrimarySmtp' conflicts with the Exchange Online primary SMTP address.")
    }
    if ($adUpn -and $Record.Online.UserPrincipalName -and $adUpn -ne $Record.Online.UserPrincipalName) {
        $checks.Add("Existing AD UPN '$adUpn' conflicts with the Exchange Online UPN.")
    }
    if ($adAlias -and $Record.Online.Alias -and $adAlias -ne $Record.Online.Alias) {
        $checks.Add("Existing AD alias '$adAlias' conflicts with the Exchange Online alias.")
    }
    $recipientType = [string]$Record.Online.RecipientTypeDetails
    if ($ExcludedTypes -contains $recipientType -or $ExcludedTypes -contains $Record.Online.RecipientType) {
        $checks.Add('Recipient type is excluded from on-premises object provisioning.')
    }
    if (-not $Record.Online.Alias -or -not $Record.Online.PrimarySmtpAddress) {
        $checks.Add('Alias and primary SMTP address are required.')
    }

    if ($handler.Cmdlet -eq 'Enable-RemoteMailbox') {
        if (-not $RemoteRoutingDomain) {
            $checks.Add('A remote routing domain could not be confidently determined.')
        }
        if (-not $Record.Online.ExchangeGuid -or $Record.Online.ExchangeGuid -like 'INVALID:*') {
            $checks.Add('A valid Exchange GUID is required for remote mailbox provisioning.')
        }
        if ($RemoteRoutingDomain -and $Record.Online.Alias) {
            $expectedRoutingAddress = "$($Record.Online.Alias)@$RemoteRoutingDomain".ToLowerInvariant()
            if ($OnPremIndex.RemoteRoutingAddress.ContainsKey($expectedRoutingAddress)) {
                $checks.Add('Another on-premises recipient already uses the proposed remote routing address.')
            }
        }
    } elseif ($handler.Cmdlet -eq 'Enable-MailUser' -and -not $Record.Online.ExternalEmailAddress) {
        $checks.Add('ExternalEmailAddress is required to enable an existing AD user as a mail user.')
    }

    $dn = $record.AdObjectIdentity
    if (-not $dn) {
        $checks.Add('The matched AD object does not expose a distinguished name.')
    }

    if ($kind -eq 'Group') {
        $groupType = Get-HrrProperty $adObject.Raw @('groupType')
        if ($null -eq $groupType -or (([long]$groupType -band 8) -eq 0)) {
            $checks.Add('The AD group is not confirmed to be a universal group.')
        }
        if ($handler.RecipientKind -match '(?i)SecurityGroup' -and
            ($null -eq $groupType -or (([long]$groupType -band 0x80000000L) -eq 0))) {
            $checks.Add('The AD group is not confirmed to be a security group.')
        }
        if ($handler.RecipientKind -match '(?i)DistributionGroup' -and
            $null -ne $groupType -and (([long]$groupType -band 0x80000000L) -ne 0)) {
            $checks.Add('The AD security group does not match the Exchange distribution-group type.')
        }
    }
    if ($handler.Cmdlet -eq 'Enable-MailContact' -and -not $Record.Online.ExternalEmailAddress) {
        $checks.Add('ExternalEmailAddress is required to enable an existing AD contact as a mail contact.')
    }

    if (Test-HrrOnPremRecipientConflict -Index $OnPremIndex -Online $Record.Online -AdIdentity $record.AdObjectIdentity) {
        $checks.Add('An on-premises Exchange recipient already conflicts with this SMTP address, alias, or UPN.')
    }
    if ($Record.Online.ExchangeGuid -and $OnPremIndex.ExchangeGuid.ContainsKey([string]$Record.Online.ExchangeGuid)) {
        $checks.Add('An on-premises Exchange recipient already uses this Exchange GUID.')
    }

    try {
        $enableCommand = Get-HrrAssessmentCommand -Name $handler.Cmdlet -Cache $CommandCache
    } catch {
        $enableCommand = $null
        $checks.Add($_.Exception.Message)
    }
    if (-not $enableCommand) {
        $checks.Add("Required Exchange cmdlet '$($handler.Cmdlet)' is unavailable.")
    } else {
        $requiredEnableParameters = switch ($handler.Cmdlet) {
            'Enable-RemoteMailbox' { @('Identity', 'RemoteRoutingAddress', 'Alias') }
            'Enable-MailUser' { @('Identity', 'ExternalEmailAddress', 'Alias') }
            'Enable-MailContact' { @('Identity', 'ExternalEmailAddress', 'Alias') }
            'Enable-DistributionGroup' { @('Identity', 'Alias') }
        }
        foreach ($requiredParameter in $requiredEnableParameters) {
            if (-not $enableCommand.Parameters.ContainsKey($requiredParameter)) {
                $checks.Add("Exchange cmdlet does not support required parameter '$requiredParameter'.")
            }
        }
        if ($handler.Cmdlet -eq 'Enable-RemoteMailbox') {
            $kindSwitch = switch -Regex ($handler.RecipientKind) {
                '(?i)^SharedMailbox$' { 'Shared'; break }
                '(?i)^RoomMailbox$' { 'Room'; break }
                '(?i)^EquipmentMailbox$' { 'Equipment'; break }
            }
            if ($kindSwitch -and -not $enableCommand.Parameters.ContainsKey($kindSwitch)) {
                $checks.Add("Exchange cmdlet does not support required recipient-type switch '$kindSwitch'.")
            }
            $setterName = 'Set-RemoteMailbox'
        } else {
            $setterName = switch ($handler.Cmdlet) {
                'Enable-MailUser' { 'Set-MailUser' }
                'Enable-MailContact' { 'Set-MailContact' }
                'Enable-DistributionGroup' { 'Set-DistributionGroup' }
            }
        }
        try {
            $setter = Get-HrrAssessmentCommand -Name $setterName -Cache $CommandCache
        } catch {
            $setter = $null
            $checks.Add($_.Exception.Message)
        }
        if (-not $setter) {
            $checks.Add('The required Exchange recipient setter is unavailable.')
        } else {
            foreach ($requiredParameter in @('Identity', 'Alias', 'PrimarySmtpAddress', 'EmailAddresses')) {
                if (-not $setter.Parameters.ContainsKey($requiredParameter)) {
                    $checks.Add("Exchange setter does not support required parameter '$requiredParameter'.")
                }
            }
            if ($Record.Online.ExternalEmailAddress -and
                -not $setter.Parameters.ContainsKey('ExternalEmailAddress')) {
                $checks.Add('Exchange setter cannot preserve the existing ExternalEmailAddress.')
            }
            if ($handler.Cmdlet -eq 'Enable-RemoteMailbox') {
                foreach ($requiredParameter in @('RemoteRoutingAddress', 'ExchangeGuid')) {
                    if (-not $setter.Parameters.ContainsKey($requiredParameter)) {
                        $checks.Add("Set-RemoteMailbox does not support required parameter '$requiredParameter'.")
                    }
                }
            }
        }
    }

    $record.RemediationChecks = @($checks.ToArray())
    if ($checks.Count -eq 0) {
        $record.AdProvisioningStatus = 'ExistingADAccountEligibleForExchangeRecipientProvisioning'
        $record.RemediationEligible = $true
        Add-HrrRecordScenario $record 'ExistingADAccountWithoutExchangeRecipient'
        Add-HrrRecordScenario $record 'ExistingADAccountEligibleForExchangeRecipientProvisioning'
    } else {
        $record.AdProvisioningStatus = 'ExistingADAccountConflictingOrIncompatibleAttributes'
        $record.ErrorMessage = $checks -join ' '
        Add-HrrRecordScenario $record 'ExistingADAccountWithoutExchangeRecipient'
        Add-HrrRecordScenario $record 'ExistingADAccountConflictingOrIncompatibleAttributes'
        Add-HrrRecordScenario $record 'ManualADProvisioningRequired'
    }
}

function Get-HrrRoutingDomain {
    param(
        [Parameter(Mandatory)][object]$Online,
        [AllowNull()][string]$ConfiguredDomain
    )

    if ($ConfiguredDomain) {
        if ($ConfiguredDomain -notmatch '^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$') {
            return [pscustomobject]@{ Domain = $null; Error = "Configured remote routing domain '$ConfiguredDomain' is invalid." }
        }
        return [pscustomobject]@{ Domain = $ConfiguredDomain.ToLowerInvariant(); Error = $null }
    }

    $domains = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $addresses = @($Online.ExternalEmailAddress) + @($Online.EmailAddresses)
    foreach ($address in $addresses) {
        $normalizedAddress = ConvertTo-HrrNormalizedString $address -Smtp
        if ($normalizedAddress -match '^[^@]+@([a-z0-9-]+\.mail\.onmicrosoft\.(?:com|us|de|cn))$') {
            [void]$domains.Add($Matches[1].ToLowerInvariant())
        }
    }
    if ($domains.Count -eq 1) {
        return [pscustomobject]@{ Domain = @($domains)[0]; Error = $null }
    }
    if ($domains.Count -gt 1) {
        return [pscustomobject]@{ Domain = $null; Error = 'Multiple tenant routing domains were found; configure RemoteRoutingDomain explicitly.' }
    }
    return [pscustomobject]@{ Domain = $null; Error = 'No confident tenant remote routing domain was found; configure RemoteRoutingDomain explicitly.' }
}

function Invoke-HrrCreateExistingAdRecipient {
    param(
        [Parameter(Mandatory)][object]$Record,
        [AllowEmptyString()][string]$RemoteRoutingDomain,
        [Parameter(Mandatory)][string]$OperationId
    )

    $handler = Get-HrrProvisioningHandler $Record.Online
    $identity = $Record.AdObjectIdentity
    $params = @{ Identity = $identity; ErrorAction = 'Stop' }
    switch ($handler.Cmdlet) {
        'Enable-RemoteMailbox' {
            $params.RemoteRoutingAddress = "$($Record.Online.Alias)@$RemoteRoutingDomain"
            if ($handler.RecipientKind -match '^(?i)SharedMailbox$') { $params.Shared = $true }
            if ($handler.RecipientKind -match '^(?i)RoomMailbox$') { $params.Room = $true }
            if ($handler.RecipientKind -match '^(?i)EquipmentMailbox$') { $params.Equipment = $true }
            if ($Record.Online.Alias) { $params.Alias = $Record.Online.Alias }
        }
        'Enable-MailUser' {
            $params.ExternalEmailAddress = $Record.Online.ExternalEmailAddress
            if ($Record.Online.Alias) { $params.Alias = $Record.Online.Alias }
        }
        'Enable-MailContact' {
            $params.ExternalEmailAddress = $Record.Online.ExternalEmailAddress
            if ($Record.Online.Alias) { $params.Alias = $Record.Online.Alias }
        }
        'Enable-DistributionGroup' {
            if ($Record.Online.Alias) { $params.Alias = $Record.Online.Alias }
        }
        default { throw "No safe provisioning handler exists for '$($Record.Online.RecipientTypeDetails)'." }
    }

    $command = Get-HrrOnPremisesCommand -Name $handler.Cmdlet
    $setterName = switch ($handler.Cmdlet) {
        'Enable-RemoteMailbox' { 'Set-RemoteMailbox' }
        'Enable-MailUser' { 'Set-MailUser' }
        'Enable-MailContact' { 'Set-MailContact' }
        'Enable-DistributionGroup' { 'Set-DistributionGroup' }
    }
    $setterCommand = Get-HrrOnPremisesCommand -Name $setterName
    $verifyName = if ($handler.Cmdlet -eq 'Enable-RemoteMailbox') { 'Get-RemoteMailbox' } else { 'Get-Recipient' }
    $verifyCommand = Get-HrrOnPremisesCommand -Name $verifyName
    foreach ($key in @($params.Keys)) {
        if (-not $command.Parameters.ContainsKey($key)) {
            throw "Required Exchange enablement parameter '$key' is unavailable."
        }
    }
    $setterParameters = @{
        Identity = $identity
        Alias = $Record.Online.Alias
        PrimarySmtpAddress = $Record.Online.PrimarySmtpAddress
        EmailAddresses = @($Record.Online.EmailAddresses)
        ErrorAction = 'Stop'
    }
    if ($handler.Cmdlet -eq 'Enable-RemoteMailbox') {
        $remote = "$($Record.Online.Alias)@$RemoteRoutingDomain"
        $setterParameters.RemoteRoutingAddress = $remote
        $setterParameters.ExchangeGuid = [guid]$Record.Online.ExchangeGuid
    } elseif ($Record.Online.ExternalEmailAddress) {
        $setterParameters.ExternalEmailAddress = $Record.Online.ExternalEmailAddress
    }
    foreach ($key in @($setterParameters.Keys)) {
        if (-not $setterCommand.Parameters.ContainsKey($key)) {
            throw "Required Exchange setter parameter '$key' is unavailable."
        }
    }
    & $command @params
    & $setterCommand @setterParameters
    $verified = & $verifyCommand -Identity $identity -ErrorAction Stop
    if (-not $verified) {
        throw 'Exchange recipient provisioning returned without a retrievable recipient.'
    }
    $verifiedSnapshot = ConvertTo-HrrSnapshot -Recipient $verified -Side OnPremises
    if ($verifiedSnapshot.Alias -ne $Record.Online.Alias -or
        $verifiedSnapshot.PrimarySmtpAddress -ne $Record.Online.PrimarySmtpAddress) {
        throw 'Exchange recipient creation verification failed for alias or primary SMTP address.'
    }
    if ($handler.Cmdlet -eq 'Enable-RemoteMailbox' -and
        ($verifiedSnapshot.RemoteRoutingAddress -ne "$($Record.Online.Alias)@$RemoteRoutingDomain".ToLowerInvariant() -or
         $verifiedSnapshot.ExchangeGuid -ne $Record.Online.ExchangeGuid)) {
        throw 'Remote mailbox creation verification failed for routing address or Exchange GUID.'
    }
    $Record.RemediationStatus = 'ExchangeRecipientCreationSuccessful'
    $Record.AdProvisioningStatus = 'ExchangeRecipientCreationSuccessful'
    $Record.RemediationAction = $handler.Cmdlet
    Add-HrrRecordScenario $Record 'ExchangeRecipientCreationSuccessful'
    return [pscustomobject]@{
        ExecutionId = $OperationId
        Timestamp = [DateTime]::UtcNow.ToString('o')
        Action = $handler.Cmdlet
        Identity = $identity
        Before = $null
        After = [string]$verified.Identity
        Status = 'Success'
        Error = $null
    }
}

function Invoke-HrrRepairRemoteRoutingAddress {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$RemoteRoutingDomain,
        [Parameter(Mandatory)][string]$ExecutionId
    )

    if (-not $Record.OnPrem -or (Get-HrrRecipientFamily $Record.OnPrem) -ne 'Mailbox') {
        throw 'A correlated on-premises mailbox recipient is required.'
    }
    $expected = "$($Record.OnPrem.Alias)@$RemoteRoutingDomain"
    if ($expected -notmatch '^[^@\s]+@[^@\s]+$') {
        throw 'The derived remote routing address is invalid.'
    }
    $command = Get-HrrOnPremisesCommand -Name 'Set-RemoteMailbox'
    $verifyCommand = Get-HrrOnPremisesCommand -Name 'Get-RemoteMailbox'
    if (-not $command.Parameters.ContainsKey('RemoteRoutingAddress')) {
        throw 'Set-RemoteMailbox does not support RemoteRoutingAddress in this Exchange environment.'
    }
    $before = $Record.OnPrem.RemoteRoutingAddress
    & $command -Identity $Record.OnPrem.DistinguishedName -RemoteRoutingAddress $expected -ErrorAction Stop
    $verified = & $verifyCommand -Identity $Record.OnPrem.DistinguishedName -ErrorAction Stop
    $after = ConvertTo-HrrNormalizedString (Get-HrrProperty $verified @('RemoteRoutingAddress')) -Smtp
    if ($after -ne $expected.ToLowerInvariant()) {
        throw "Remote routing address verification failed; expected '$expected', received '$after'."
    }
    $Record.OnPremRemoteRoutingAddress = $after
    $Record.RemediationStatus = 'Success'
    return [pscustomobject]@{
        ExecutionId = $ExecutionId
        Timestamp = [DateTime]::UtcNow.ToString('o')
        Action = 'FixRemoteRoutingAddress'
        Identity = $Record.OnPrem.DistinguishedName
        Before = $before
        After = $after
        Status = 'Success'
        Error = $null
    }
}

function Invoke-HrrRepairExchangeGuid {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$ExecutionId,
        [Parameter(Mandatory)][ValidateSet('OnPremises', 'ExchangeOnline', 'Automatic')][string]$Authority
    )

    if ($Authority -eq 'Automatic') {
        throw 'Automatic authority cannot confidently resolve an Exchange GUID conflict; select an authoritative source explicitly.'
    }
    if ($Authority -ne 'ExchangeOnline') {
        throw 'On-premises authority does not authorize replacing the authoritative on-premises Exchange GUID; synchronized cloud-side changes require synchronization or manual repair.'
    }
    if ($null -eq $Record.Online.IsDirSynced -or [bool]$Record.Online.IsDirSynced) {
        throw 'Exchange Online authority is not eligible for GUID repair when synchronization state is true or unknown.'
    }
    if (-not $Record.OnPrem -or (Get-HrrRecipientFamily $Record.OnPrem) -ne 'Mailbox') {
        throw 'A correlated on-premises mailbox recipient is required.'
    }
    $guid = ConvertTo-HrrGuid $Record.Online.ExchangeGuid
    if (-not $guid -or $guid -like 'INVALID:*') {
        throw 'The selected authoritative Exchange Online GUID is missing or invalid.'
    }
    $command = Get-HrrOnPremisesCommand -Name 'Set-RemoteMailbox'
    $verifyCommand = Get-HrrOnPremisesCommand -Name 'Get-RemoteMailbox'
    if (-not $command.Parameters.ContainsKey('ExchangeGuid')) {
        throw 'Set-RemoteMailbox does not support ExchangeGuid in this Exchange environment.'
    }
    $before = $Record.OnPrem.ExchangeGuid
    & $command -Identity $Record.OnPrem.DistinguishedName -ExchangeGuid ([guid]$guid) -ErrorAction Stop
    $verified = & $verifyCommand -Identity $Record.OnPrem.DistinguishedName -ErrorAction Stop
    $after = ConvertTo-HrrGuid (Get-HrrProperty $verified @('ExchangeGuid'))
    if ($after -ne $guid) {
        throw "Exchange GUID verification failed; expected '$guid', received '$after'."
    }
    $Record.OnPremExchangeGuid = $after
    $Record.RemediationStatus = 'Success'
    return [pscustomobject]@{
        ExecutionId = $ExecutionId
        Timestamp = [DateTime]::UtcNow.ToString('o')
        Action = 'FixExchangeGuid'
        Identity = $Record.OnPrem.DistinguishedName
        Before = $before
        After = $after
        Status = 'Success'
        Error = $null
    }
}

function Write-HrrJsonLog {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$Event
    )
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $directory = Split-Path -Parent $fullPath
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop | Out-Null
    }
    $serializedEvent = $Event | ConvertTo-Json -Depth 8 -Compress
    $mutexPath = $fullPath
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $mutexPath = $mutexPath.ToUpperInvariant()
    }
    $hashAlgorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $pathHash = [System.BitConverter]::ToString(
            $hashAlgorithm.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($mutexPath))
        ).Replace('-', '')
    } finally {
        $hashAlgorithm.Dispose()
    }

    $mutex = [System.Threading.Mutex]::new($false, "HybridRecipientReconciler_Log_$pathHash")
    $ownsMutex = $false
    $stream = $null
    $writer = $null
    try {
        try {
            $ownsMutex = $mutex.WaitOne([TimeSpan]::FromSeconds(30))
        } catch [System.Threading.AbandonedMutexException] {
            $ownsMutex = $true
        }
        if (-not $ownsMutex) {
            throw "Timed out waiting to write to JSONL log '$fullPath'."
        }

        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            try {
                $stream = [System.IO.File]::Open(
                    $fullPath,
                    [System.IO.FileMode]::Append,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::ReadWrite
                )
                break
            } catch [System.IO.IOException] {
                if ($attempt -eq 4) {
                    throw "Unable to append to JSONL log '$fullPath' after retries: $($_.Exception.Message)"
                }
                Start-Sleep -Milliseconds (100 * ($attempt + 1))
            }
        }
        $writer = [System.IO.StreamWriter]::new($stream, [System.Text.UTF8Encoding]::new($false))
        $writer.WriteLine($serializedEvent)
        $writer.Flush()
    } finally {
        try {
            if ($writer) {
                $writer.Dispose()
            } elseif ($stream) {
                $stream.Dispose()
            }
        } finally {
            try {
                if ($ownsMutex) {
                    $mutex.ReleaseMutex()
                }
            } finally {
                $mutex.Dispose()
            }
        }
    }
}

function Test-HrrLogLevel {
    param(
        [Parameter(Mandatory)][ValidateSet('Error', 'Warning', 'Information', 'Verbose')][string]$ConfiguredLevel,
        [Parameter(Mandatory)][ValidateSet('Error', 'Warning', 'Information', 'Verbose')][string]$EventLevel
    )
    $rank = @{ Error = 1; Warning = 2; Information = 3; Verbose = 4 }
    return ($rank[$EventLevel] -le $rank[$ConfiguredLevel])
}

function Export-HrrCsvRows {
    param(
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Columns
    )
    if ($Rows.Count -eq 0) {
        $header = '"' + ($Columns -join '","') + '"'
        Set-Content -LiteralPath $Path -Value $header -Encoding UTF8 -ErrorAction Stop
        return
    }

    $parameters = @{
        LiteralPath = $Path
        Encoding = 'UTF8'
        ErrorAction = 'Stop'
    }
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $parameters.NoTypeInformation = $true
    }
    $Rows | Export-Csv @parameters
}

function ConvertTo-HrrCountTable {
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string]$LabelProperty
    )

    $header = [System.Net.WebUtility]::HtmlEncode($LabelProperty)
    $tableRows = foreach ($row in $Rows) {
        $label = [System.Net.WebUtility]::HtmlEncode([string]$row.$LabelProperty)
        $count = [System.Net.WebUtility]::HtmlEncode([string]$row.Count)
        "<tr><td>$label</td><td>$count</td></tr>"
    }
    return "<table><thead><tr><th scope='col'>$header</th><th scope='col'>Count</th></tr></thead><tbody>$($tableRows -join '')</tbody></table>"
}

function ConvertTo-HrrDetailTable {
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [switch]$Interactive,
        [switch]$HeadersOnly
    )

    $columns = @($Rows[0].PSObject.Properties.Name)
    $table = [System.Text.StringBuilder]::new()
    [void]$table.Append($(if ($Interactive) { '<table id="all-recipient-table"><thead><tr>' } else { '<table><thead><tr>' }))
    foreach ($column in $columns) {
        $header = [System.Net.WebUtility]::HtmlEncode([string]$column)
        if ($Interactive) {
            [void]$table.Append("<th scope='col'><span>$header</span><button type='button' class='sort-button' hidden>$header</button></th>")
        } else {
            [void]$table.Append("<th scope='col'>$header</th>")
        }
    }
    [void]$table.Append('</tr></thead><tbody>')
    if (-not $HeadersOnly) {
        foreach ($row in $Rows) {
            [void]$table.Append('<tr>')
            foreach ($column in $columns) {
                $value = [System.Net.WebUtility]::HtmlEncode([string]$row.$column)
                if ($value -and $column -in @('OnPremProxyAddresses', 'OnlineProxyAddresses', 'ProxyAddressDifferences')) {
                    $label = if ($column -eq 'ProxyAddressDifferences') { 'Show differences' } else { 'Show addresses' }
                    $regionLabel = switch ($column) {
                        'OnPremProxyAddresses' { 'On-premises proxy addresses' }
                        'OnlineProxyAddresses' { 'Exchange Online proxy addresses' }
                        'ProxyAddressDifferences' { 'Proxy address differences' }
                    }
                    [void]$table.Append("<td class='proxy-cell'><details><summary>$label</summary><div class='proxy-values' role='region' aria-label='$regionLabel' tabindex='0'>$value</div></details></td>")
                } else {
                    [void]$table.Append("<td>$value</td>")
                }
            }
            [void]$table.Append('</tr>')
        }
    }
    [void]$table.Append('</tbody></table>')
    return $table.ToString()
}

function Export-HrrReports {
    param(
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$Records,
        [Parameter(Mandatory)][object]$Metadata,
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][ValidateSet('HTML', 'CSV', 'Both')][string]$Format,
        [switch]$SeparateScenarioCsv,
        [switch]$IncludeTimestamp
    )

    if (-not (Test-Path -LiteralPath $OutputPath)) {
        New-Item -ItemType Directory -Path $OutputPath -Force -ErrorAction Stop | Out-Null
    }
    $suffix = if ($IncludeTimestamp) { "_$($Metadata.StartedAt.ToString('yyyyMMdd_HHmmss'))" } else { '' }
    $base = "HybridRecipientReconciliation$suffix"
    $files = [System.Collections.Generic.List[string]]::new()

    if ($Format -in @('CSV', 'Both')) {
        $rows = @($Records | ForEach-Object {
            $row = Get-HrrReportRow $_
            $row | Add-Member -NotePropertyName ExecutionId -NotePropertyValue $Metadata.ExecutionId -PassThru |
                Add-Member -NotePropertyName ExecutionTimestampUtc -NotePropertyValue $Metadata.StartedAt.ToUniversalTime().ToString('o') -PassThru |
                Add-Member -NotePropertyName ExecutionMode -NotePropertyValue $Metadata.Mode -PassThru
        })
        $csvPath = Join-Path $OutputPath "$base.csv"
        $columns = @(
            'DisplayName', 'Alias', 'PrimarySmtpAddress', 'UserPrincipalName', 'RecipientType',
            'ExternalDirectoryObjectId', 'OnPremADExternalDirectoryObjectId', 'IsDirSynced',
            'OnPremExchangeGuid', 'OnlineExchangeGuid',
            'OnPremRemoteRoutingAddress', 'OnlineRoutingAddress', 'OnlineExternalEmailAddress',
            'OnPremProxyAddresses', 'OnlineProxyAddresses', 'ProxyAddressDifferences',
            'MatchMethod', 'MatchConfidence', 'ProposedChanges', 'ReconciliationStatus',
            'DiscrepancyType', 'AdObjectStatus', 'AdProvisioningStatus', 'AdRequiredObjectType',
            'RecommendedExchangeAction', 'AdCorrelationMethod', 'AdObjectIdentity', 'RemediationChecks',
            'RemediationEligible', 'RemediationAction', 'RemediationStatus', 'ErrorMessage',
            'ExecutionId', 'ExecutionTimestampUtc', 'ExecutionMode'
        )
        Export-HrrCsvRows -Rows $rows -Path $csvPath -Columns $columns
        $files.Add($csvPath)
        if ($SeparateScenarioCsv) {
            foreach ($scenario in @($Records.DiscrepancyType | ForEach-Object { $_ } | Sort-Object -Unique)) {
                $safeScenario = $scenario -replace '[^A-Za-z0-9_-]', '_'
                $scenarioPath = Join-Path $OutputPath "${base}_$safeScenario.csv"
                $scenarioRows = @($Records | Where-Object { $_.DiscrepancyType -contains $scenario } |
                    ForEach-Object {
                        $row = Get-HrrReportRow $_
                        $row | Add-Member -NotePropertyName ExecutionId -NotePropertyValue $Metadata.ExecutionId -PassThru |
                            Add-Member -NotePropertyName ExecutionTimestampUtc -NotePropertyValue $Metadata.StartedAt.ToUniversalTime().ToString('o') -PassThru |
                            Add-Member -NotePropertyName ExecutionMode -NotePropertyValue $Metadata.Mode -PassThru
                    })
                Export-HrrCsvRows -Rows $scenarioRows -Path $scenarioPath -Columns $columns
                $files.Add($scenarioPath)
            }
        }
    }

    if ($Format -in @('HTML', 'Both')) {
        $detailFileName = "${base}_Recipients.html"
        $detailLink = [System.Net.WebUtility]::HtmlEncode($detailFileName)
        $summary = [pscustomobject]@{
            ExecutionId = $Metadata.ExecutionId
            StartedAtUtc = $Metadata.StartedAt.ToUniversalTime().ToString('o')
            Mode = $Metadata.Mode
            OnPremisesDiscovered = $Metadata.OnPremisesDiscovered
            ExchangeOnlineDiscovered = $Metadata.ExchangeOnlineDiscovered
            Correlated = @($Records | Where-Object { $_.MatchConfidence -in @('High', 'Medium', 'Low') }).Count
            Matching = @($Records | Where-Object ReconciliationStatus -eq 'Match').Count
            WithDiscrepancies = @($Records | Where-Object ReconciliationStatus -eq 'Discrepancy').Count
            RemediationAttempts = $Metadata.RemediationAttempts
            RemediationEligible = @($Records | Where-Object RemediationEligible).Count
            RemediationSuccesses = $Metadata.RemediationSuccesses
            RemediationFailures = $Metadata.RemediationFailures
        }
        $scenarioCounts = @($Records | ForEach-Object { $_.DiscrepancyType } |
            Group-Object | Sort-Object Name | ForEach-Object {
                [pscustomobject]@{ Scenario = $_.Name; Count = $_.Count }
            })
        $recipientTypeCounts = @($Records | Group-Object RecipientType | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{ RecipientType = if ($_.Name) { $_.Name } else { 'Unknown' }; Count = $_.Count }
        })
        $syncStatusCounts = @($Records | Group-Object {
            if ($null -eq $_.IsDirSynced) { 'Unknown' }
            elseif ([bool]$_.IsDirSynced) { 'Synchronized' }
            else { 'CloudOnly/NotSynchronized' }
        } | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{ SynchronizationStatus = $_.Name; Count = $_.Count }
        })
        $summaryCards = @(
            [pscustomobject]@{ Label = 'On-premises'; Value = $summary.OnPremisesDiscovered; Sub = 'Recipients discovered'; Tone = 'cyan' }
            [pscustomobject]@{ Label = 'Exchange Online'; Value = $summary.ExchangeOnlineDiscovered; Sub = 'Recipients discovered'; Tone = 'blue' }
            [pscustomobject]@{ Label = 'Correlated'; Value = $summary.Correlated; Sub = 'Identity linked; may have discrepancies'; Tone = 'green' }
            [pscustomobject]@{ Label = 'Matching'; Value = $summary.Matching; Sub = 'No detected discrepancies'; Tone = 'green' }
            [pscustomobject]@{ Label = 'Discrepancies'; Value = $summary.WithDiscrepancies; Sub = 'Recipients require review'; Tone = 'orange' }
            [pscustomobject]@{ Label = 'Remediation eligible'; Value = $summary.RemediationEligible; Sub = 'Eligible provisioning or selected actions'; Tone = 'purple' }
            [pscustomobject]@{ Label = 'Remediation attempts'; Value = $summary.RemediationAttempts; Sub = 'Authorized operations'; Tone = 'blue' }
            [pscustomobject]@{ Label = 'Remediation successes'; Value = $summary.RemediationSuccesses; Sub = 'Verified operations'; Tone = 'green' }
            [pscustomobject]@{ Label = 'Remediation failures'; Value = $summary.RemediationFailures; Sub = 'See audit log'; Tone = 'red' }
        )
        $cardsHtml = @($summaryCards | ForEach-Object {
            $label = [System.Net.WebUtility]::HtmlEncode([string]$_.Label)
            $value = [System.Net.WebUtility]::HtmlEncode([string]$_.Value)
            $sub = [System.Net.WebUtility]::HtmlEncode([string]$_.Sub)
            "<article class='card $($_.Tone)'><div class='label'>$label</div><div class='value'>$value</div><div class='sub'>$sub</div></article>"
        }) -join "`n"
        $navHtml = @(
            '<a href="#summary">Dashboard</a>'
            '<a href="#scenario-counts">Scenarios</a>'
            '<a href="#recipient-types">Recipient types</a>'
            '<a href="#sync-status">Synchronization</a>'
            "<a href='$detailLink'>All recipients</a>"
        ) -join "`n"
        $scenarioCountsHtml = if ($scenarioCounts.Count -gt 0) {
            ConvertTo-HrrCountTable -Rows $scenarioCounts -LabelProperty 'Scenario'
        } else {
            '<div class="alert alert-info">No reconciliation scenarios were reported.</div>'
        }
        $recipientTypeCountsHtml = if ($recipientTypeCounts.Count -gt 0) {
            ConvertTo-HrrCountTable -Rows $recipientTypeCounts -LabelProperty 'RecipientType'
        } else {
            '<div class="alert alert-info">No recipient types were discovered.</div>'
        }
        $syncStatusCountsHtml = if ($syncStatusCounts.Count -gt 0) {
            ConvertTo-HrrCountTable -Rows $syncStatusCounts -LabelProperty 'SynchronizationStatus'
        } else {
            '<div class="alert alert-info">No synchronization states were discovered.</div>'
        }
        $sections = [System.Collections.Generic.List[string]]::new()
        foreach ($scenarioCount in $scenarioCounts) {
            $scenario = [string]$scenarioCount.Scenario
            $safeScenario = [System.Net.WebUtility]::HtmlEncode($scenario)
            $scenarioId = 'scenario-' + ($scenario -replace '[^A-Za-z0-9_-]', '-')
            $sections.Add("<section class='card scenario' id='$scenarioId'><h3 class='section-title'>$safeScenario <span class='count'>($($scenarioCount.Count))</span></h3>")
            $scenarioFragment = [uri]::EscapeDataString($scenario)
            $sections.Add("<a href='$detailLink#scenario=$scenarioFragment'>View recipients for $safeScenario</a></section>")
        }
        $allDetailsHtml = if ($Records.Count -gt 0) {
            $detailRows = @($Records | ForEach-Object { Get-HrrReportRow $_ })
            $detailTable = ConvertTo-HrrDetailTable -Rows $detailRows -Interactive -HeadersOnly
            $fallbackTable = ConvertTo-HrrDetailTable -Rows $detailRows
            $detailColumns = @($detailRows[0].PSObject.Properties.Name)
            $dataRows = [System.Collections.Generic.List[object]]::new()
            foreach ($detailRow in $detailRows) {
                $values = @($detailColumns | ForEach-Object { [string]$detailRow.$_ })
                $dataRows.Add($values)
            }
            $json = ConvertTo-Json -InputObject $dataRows.ToArray() -Depth 4 -Compress
            $json = $json.Replace('<', '\u003c').Replace('>', '\u003e').Replace('&', '\u0026')
            @"
<div id="detail-controls" class="detail-controls" hidden>
<label for="detail-search">Filter recipients</label>
<input id="detail-search" type="search" placeholder="Search recipient details">
<label for="detail-column">Search column</label>
<select id="detail-column"><option value="">All columns</option></select>
<label for="detail-scenario">Scenario</label>
<select id="detail-scenario"><option value="">All scenarios</option></select>
<label for="detail-type">Recipient type</label>
<select id="detail-type"><option value="">All recipient types</option></select>
<label for="detail-status">Reconciliation status</label>
<select id="detail-status"><option value="">All statuses</option></select>
<label for="detail-sync">Synchronization</label>
<select id="detail-sync"><option value="">All synchronization states</option></select>
<label for="detail-eligible">Remediation eligible</label>
<select id="detail-eligible"><option value="">All eligibility states</option></select>
<label for="detail-page-size">Rows per page</label>
<select id="detail-page-size"><option>50</option><option selected>100</option><option>250</option><option>500</option></select>
<button id="detail-clear" type="button">Clear filters</button>
<span id="detail-count" role="status" aria-live="polite"></span>
</div>
<p class="table-hint">Scroll within the table to keep column headings visible. Select a heading to sort; expand proxy cells to see the full values.</p>
<div id="detail-table-wrap" class="table-wrap detail-table-wrap" role="region" aria-label="All recipient details" tabindex="0" hidden>$detailTable</div>
<div id="detail-pagination" class="detail-controls" hidden>
<button id="detail-prev" type="button">Previous</button><span id="detail-page"></span><button id="detail-next" type="button">Next</button>
</div>
<noscript><p class="table-hint">Enable JavaScript for filters, sorting, and pagination. All rows are shown below.</p><div class="table-wrap detail-table-wrap" role="region" aria-label="All recipient details" tabindex="0">$fallbackTable</div></noscript>
<script type="application/json" id="recipient-data">$json</script>
"@
        } else {
            '<div class="alert alert-info">No recipients to display.</div>'
        }
        $script = @'
(function () {
  var table = document.getElementById('all-recipient-table');
  if (!table) return;
  var controls = document.getElementById('detail-controls');
  var search = document.getElementById('detail-search');
  var column = document.getElementById('detail-column');
  var scenario = document.getElementById('detail-scenario');
  var count = document.getElementById('detail-count');
  var pageSize = document.getElementById('detail-page-size');
  var previous = document.getElementById('detail-prev');
  var next = document.getElementById('detail-next');
  var pageLabel = document.getElementById('detail-page');
  var headers = Array.prototype.slice.call(table.tHead.rows[0].cells);
  var columns = headers.map(function (header) { return header.querySelector('span').textContent.trim(); });
  var scenarioColumn = columns.indexOf('DiscrepancyType');
  var proxyLabels = {
    OnPremProxyAddresses: 'On-premises proxy addresses',
    OnlineProxyAddresses: 'Exchange Online proxy addresses',
    ProxyAddressDifferences: 'Proxy address differences'
  };
  var body = table.tBodies[0];
  var rows = JSON.parse(document.getElementById('recipient-data').textContent).map(function (values, index) {
    return { values: values, searchValues: values.map(function (value) { return value.toLowerCase(); }), index: index };
  });
  var collator = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });
  var sortedColumn = -1;
  var direction = 1;
  var timer;
  var page = 0;
  var filtered = rows;
  var filters = [
    { element: document.getElementById('detail-type'), column: columns.indexOf('RecipientType') },
    { element: document.getElementById('detail-status'), column: columns.indexOf('ReconciliationStatus') },
    { element: document.getElementById('detail-sync'), column: columns.indexOf('IsDirSynced') },
    { element: document.getElementById('detail-eligible'), column: columns.indexOf('RemediationEligible') }
  ];
  function renderPage() {
    var size = Number(pageSize.value);
    var pages = Math.max(1, Math.ceil(filtered.length / size));
    page = Math.min(page, pages - 1);
    var start = page * size;
    var fragment = document.createDocumentFragment();
    filtered.slice(start, start + size).forEach(function (row) {
      var tr = document.createElement('tr');
      row.values.forEach(function (value, index) {
        var cell = document.createElement('td');
        if (value && Object.prototype.hasOwnProperty.call(proxyLabels, columns[index])) {
          cell.className = 'proxy-cell';
          var details = document.createElement('details');
          var summary = document.createElement('summary');
          var content = document.createElement('div');
          summary.textContent = columns[index] === 'ProxyAddressDifferences' ? 'Show differences' : 'Show addresses';
          content.className = 'proxy-values';
          content.setAttribute('role', 'region');
          content.setAttribute('aria-label', proxyLabels[columns[index]]);
          content.tabIndex = 0;
          content.textContent = value;
          details.appendChild(summary);
          details.appendChild(content);
          cell.appendChild(details);
        } else {
          cell.textContent = value;
        }
        tr.appendChild(cell);
      });
      fragment.appendChild(tr);
    });
    while (body.firstChild) body.removeChild(body.firstChild);
    body.appendChild(fragment);
    var first = filtered.length ? start + 1 : 0;
    var last = Math.min(start + size, filtered.length);
    count.textContent = 'Showing ' + first + '-' + last + ' of ' + filtered.length + ' matching recipients (' + rows.length + ' total)';
    pageLabel.textContent = 'Page ' + (page + 1) + ' of ' + pages;
    previous.disabled = page === 0;
    next.disabled = page >= pages - 1;
  }
  function filterRows() {
    var query = search.value.trim().toLowerCase();
    var selected = column.value;
    filtered = rows.filter(function (row) {
      var matchesText = !query || (selected === '' ? row.searchValues.some(function (value) {
        return value.indexOf(query) !== -1;
      }) : row.searchValues[Number(selected)].indexOf(query) !== -1);
      return matchesText && (!scenario.value || row.values[scenarioColumn].split(';').some(function (value) {
        return value.trim() === scenario.value;
      })) && filters.every(function (filter) {
        return !filter.element.value || row.values[filter.column] === filter.element.value.slice(2);
      });
    });
    page = 0;
    renderPage();
  }
  if (scenarioColumn >= 0) {
    var scenarios = Object.create(null);
    rows.forEach(function (row) {
      row.values[scenarioColumn].split(';').forEach(function (value) {
        value = value.trim();
        if (value) scenarios[value] = true;
      });
    });
    Object.keys(scenarios).sort(collator.compare).forEach(function (value) {
      var option = document.createElement('option');
      option.value = value;
      option.textContent = value;
      scenario.appendChild(option);
    });
  }
  filters.forEach(function (filter) {
    var values = Object.create(null);
    rows.forEach(function (row) { values[row.values[filter.column]] = true; });
    Object.keys(values).sort(collator.compare).forEach(function (value) {
      var option = document.createElement('option');
      option.value = 'v:' + value;
      option.textContent = value || 'Unknown / blank';
      filter.element.appendChild(option);
    });
    filter.element.addEventListener('change', filterRows);
  });
  headers.forEach(function (header, index) {
    var label = header.querySelector('span');
    var button = header.querySelector('button');
    var option = document.createElement('option');
    option.value = String(index);
    option.textContent = label.textContent;
    column.appendChild(option);
    button.addEventListener('click', function () {
      direction = sortedColumn === index ? -direction : 1;
      sortedColumn = index;
      headers.forEach(function (item) { item.removeAttribute('aria-sort'); });
      header.setAttribute('aria-sort', direction === 1 ? 'ascending' : 'descending');
      rows.sort(function (a, b) {
        var left = a.values[index], right = b.values[index];
        if (!left || !right) return left ? -1 : right ? 1 : a.index - b.index;
        return direction * collator.compare(left, right) || a.index - b.index;
      });
      filterRows();
    });
    label.hidden = true;
    button.hidden = false;
  });
  search.addEventListener('input', function () {
    clearTimeout(timer);
    timer = setTimeout(filterRows, 150);
  });
  column.addEventListener('change', filterRows);
  scenario.addEventListener('change', filterRows);
  pageSize.addEventListener('change', function () { page = 0; renderPage(); });
  previous.addEventListener('click', function () { page--; renderPage(); });
  next.addEventListener('click', function () { page++; renderPage(); });
  document.getElementById('detail-clear').addEventListener('click', function () {
    search.value = '';
    column.value = '';
    scenario.value = '';
    filters.forEach(function (filter) { filter.element.value = ''; });
    filterRows();
  });
  var scenarioFromLink = new URLSearchParams(location.hash.slice(1)).get('scenario');
  if (scenarioFromLink && Array.prototype.some.call(scenario.options, function (option) { return option.value === scenarioFromLink; })) {
    scenario.value = scenarioFromLink;
  }
  controls.hidden = false;
  document.getElementById('detail-table-wrap').hidden = false;
  document.getElementById('detail-pagination').hidden = false;
  filterRows();
}());
'@
        $style = @'
:root {
  --bg: #0f172a; --surface: #1e293b; --surface2: #334155; --border: #475569;
  --text: #e2e8f0; --muted: #94a3b8; --accent: #3b82f6; --green: #22c55e;
  --orange: #f97316; --red: #ef4444; --purple: #a855f7; --cyan: #06b6d4;
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--text); font: 15px/1.6 'Segoe UI', system-ui, sans-serif; }
a { color: #93c5fd; }
.header { position: sticky; top: 0; z-index: 3; display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; padding: 20px 28px; background: linear-gradient(135deg,#1e3a5f 0%,#0f172a 100%); border-bottom: 1px solid var(--border); }
.header h1 { margin: 0; font-size: 1.4rem; font-weight: 650; }
.header h1 span { color: var(--cyan); }
.meta { color: var(--muted); font-size: .85rem; }
.nav { position: sticky; top: 75px; z-index: 2; display: flex; overflow-x: auto; gap: 4px; padding: 0 24px; background: var(--surface); border-bottom: 1px solid var(--border); }
.nav a { flex: 0 0 auto; padding: 11px 14px; color: var(--muted); text-decoration: none; border-bottom: 2px solid transparent; }
.nav a:hover { color: var(--text); background: var(--surface2); border-bottom-color: var(--accent); }
.container { max-width: 1500px; margin: auto; padding: 24px; }
.section-title { margin: 0 0 16px; padding-bottom: 8px; border-bottom: 1px solid var(--border); font-size: 1.12rem; }
.card-grid { display: grid; grid-template-columns: repeat(auto-fit,minmax(190px,1fr)); gap: 14px; margin-bottom: 24px; }
.card { min-width: 0; padding: 18px; background: var(--surface); border: 1px solid var(--border); border-radius: 8px; }
.card .label { color: var(--muted); font-size: .76rem; letter-spacing: .06em; text-transform: uppercase; }
.card .value { margin-top: 4px; font-size: 1.8rem; font-weight: 700; }
.card .sub, .count { color: var(--muted); font-size: .84rem; }
.card.green .value { color: var(--green); } .card.blue .value { color: var(--accent); }
.card.orange .value { color: var(--orange); } .card.red .value { color: var(--red); }
.card.purple .value { color: var(--purple); } .card.cyan .value { color: var(--cyan); }
.report-grid { display: grid; grid-template-columns: repeat(auto-fit,minmax(min(100%,420px),1fr)); gap: 16px; margin-bottom: 24px; }
.report-grid .card { overflow: hidden; }
.table-wrap { overflow-x: auto; margin: 0 -2px; }
.detail-table-wrap { max-height: 65vh; overflow: auto; }
.detail-table-wrap th { position: sticky; top: 0; z-index: 1; }
table { width: 100%; min-width: 760px; border-collapse: collapse; table-layout: auto; font-size: .84rem; }
.report-grid table { min-width: 0; table-layout: fixed; }
.report-grid th { position: static; white-space: normal; overflow-wrap: anywhere; }
.report-grid th:last-child, .report-grid td:last-child { width: 4.5rem; text-align: right; }
th { position: static; background: var(--surface2); color: var(--text); text-align: left; white-space: nowrap; border-bottom: 2px solid var(--border); }
th, td { padding: 9px 11px; vertical-align: top; border-bottom: 1px solid var(--border); overflow-wrap: anywhere; }
td.proxy-cell { width: 14rem; min-width: 14rem; max-width: 14rem; }
.proxy-cell summary { cursor: pointer; color: var(--cyan); }
.proxy-values { max-height: 10rem; overflow: auto; margin-top: 6px; overflow-wrap: anywhere; }
tr:hover td { background: rgba(59,130,246,.08); }
.scenario { margin: 18px 0; }
.scenario .section-title { overflow-wrap: anywhere; }
.table-hint { margin: 0 0 8px; color: var(--muted); font-size: .82rem; }
.detail-controls:not([hidden]) { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; margin-bottom: 12px; }
.detail-controls input, .detail-controls select, .detail-controls button { max-width: 100%; padding: 6px; color: var(--text); background: var(--surface2); border: 1px solid var(--border); border-radius: 4px; }
.detail-controls button:disabled { opacity: .5; }
.sort-button { padding: 0; color: inherit; background: none; border: 0; font: inherit; font-weight: 600; cursor: pointer; }
.sort-button:not([hidden]) { display: inline; }
th[aria-sort="ascending"] .sort-button::after { content: ' \2191'; }
th[aria-sort="descending"] .sort-button::after { content: ' \2193'; }
.alert { padding: 14px 16px; color: var(--muted); background: var(--surface); border: 1px solid var(--border); border-left: 4px solid var(--cyan); border-radius: 6px; }
footer { margin-top: 28px; padding: 16px 0; color: var(--muted); border-top: 1px solid var(--border); font-size: .82rem; }
@media (max-width: 680px) { .header { position: static; padding: 16px; } .nav { top: 0; padding: 0 8px; } .container { padding: 16px 10px; } }
@media print { body { background: #fff; color: #111; } .header, .nav { position: static; background: #f2f5f9; color: #111; } .nav { display: none; } .card { break-inside: avoid; background: #fff; border-color: #bbb; } .card .label, .card .sub, .count, footer { color: #444; } table { min-width: 0; font-size: 8pt; } th { position: static; background: #e8eef5; color: #111; } th, td { border-color: #bbb; } .proxy-values { max-height: none; overflow: visible; } .scenario { break-inside: avoid; } }
'@
        $executionIdHtml = [System.Net.WebUtility]::HtmlEncode([string]$Metadata.ExecutionId)
        $modeHtml = [System.Net.WebUtility]::HtmlEncode([string]$Metadata.Mode)
        $startedAtHtml = [System.Net.WebUtility]::HtmlEncode([string]$summary.StartedAtUtc)
        $dashboardLink = [System.Net.WebUtility]::HtmlEncode("$base.html")
        $html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Hybrid Recipient Reconciliation</title><style>$style</style></head>
<body>
<header class="header"><h1><span>&#8644;</span> Hybrid Recipient Reconciliation</h1>
<div class="meta">Generated $startedAtHtml &middot; Mode $modeHtml</div></header>
<nav class="nav">$navHtml</nav>
<main class="container">
<section id="summary"><h2 class="section-title">Executive summary</h2><div class="card-grid">$cardsHtml</div></section>
<div class="report-grid">
<section class="card" id="scenario-counts"><h2 class="section-title">Counts by scenario</h2><div class="table-wrap">$scenarioCountsHtml</div></section>
<section class="card" id="recipient-types"><h2 class="section-title">Counts by recipient type</h2><div class="table-wrap">$recipientTypeCountsHtml</div></section>
<section class="card" id="sync-status"><h2 class="section-title">Counts by synchronization status</h2><div class="table-wrap">$syncStatusCountsHtml</div></section>
</div>
<section id="recipient-details"><h2 class="section-title">Recipient details</h2>
<p><a href="$detailLink">Open all recipient details</a></p>
<h3 class="section-title">Details by scenario</h3>
$($sections -join "`n")
</section>
<footer>Execution $executionIdHtml &middot; Started $startedAtHtml &middot; $modeHtml</footer>
</main></body></html>
"@
        $detailHtml = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>All recipient details - Hybrid Recipient Reconciliation</title><style>$style</style></head>
<body>
<header class="header"><h1>All recipient details</h1><div class="meta">Generated $startedAtHtml &middot; Mode $modeHtml</div></header>
<nav class="nav"><a href="$dashboardLink">Dashboard</a></nav>
<main class="container">
<section class="card"><h2 class="section-title">All recipient details</h2>
$allDetailsHtml
</section>
<footer>Execution $executionIdHtml &middot; Started $startedAtHtml &middot; $modeHtml</footer>
</main><script>$script</script></body></html>
"@
        $htmlPath = Join-Path $OutputPath "$base.html"
        Set-Content -LiteralPath $htmlPath -Value $html -Encoding UTF8 -ErrorAction Stop
        $files.Add($htmlPath)
        $detailPath = Join-Path $OutputPath $detailFileName
        Set-Content -LiteralPath $detailPath -Value $detailHtml -Encoding UTF8 -ErrorAction Stop
        $files.Add($detailPath)
    }
    return $files.ToArray()
}
