function Get-HrrExchangeEnvironmentName {
    param([Parameter(Mandatory)][string]$CloudEnvironment)

    switch ($CloudEnvironment) {
        'Commercial' { return 'O365Default' }
        'GCC' { return 'O365Default' }
        'GCCHigh' { return 'O365USGovGCCHigh' }
        'DoD' { return 'O365USGovDoD' }
        default { throw "Unsupported cloud environment '$CloudEnvironment'." }
    }
}

function Get-HrrOnPremisesCommand {
    param(
        [Parameter(Mandatory)][string]$Name,
        [switch]$Optional
    )

    $commands = [System.Collections.Generic.List[System.Management.Automation.CommandInfo]]::new()
    foreach ($command in @(Get-Command -Name $Name -All -ErrorAction SilentlyContinue)) {
        if ($command.CommandType -ne 'Alias') { $commands.Add($command) }
    }
    foreach ($module in @(Get-Module -All)) {
        if (-not $module.ExportedCommands.ContainsKey($Name)) { continue }
        $command = $module.ExportedCommands[$Name]
        if ($command.CommandType -eq 'Alias') { continue }
        $alreadyFound = @($commands | Where-Object {
            [object]::ReferenceEquals($_.Module, $command.Module)
        }).Count -gt 0
        if (-not $alreadyFound) { $commands.Add($command) }
    }
    $onlineModules = @()
    if (Get-Command Get-ConnectionInformation -ErrorAction SilentlyContinue) {
        $connections = @(Get-ConnectionInformation -ErrorAction Stop)
        if (@($connections | Where-Object { $_.State -eq 'Connected' -and -not $_.ModuleName }).Count) {
            throw "Cannot distinguish on-premises ${Name}: an Exchange Online connection has no module identity."
        }
        $onlineModules = @($connections | ForEach-Object {
            if ($_.ModuleName) { Split-Path -Path ([string]$_.ModuleName) -Leaf }
        })
    } elseif (Get-Command Get-EXORecipient -ErrorAction SilentlyContinue) {
        throw "Cannot distinguish on-premises $Name from Exchange Online commands without Get-ConnectionInformation."
    }
    $onPremises = @($commands | Where-Object {
        $_.ModuleName -notlike 'tmpEXO_*' -and
        $onlineModules -notcontains $_.ModuleName
    })
    if ($onPremises.Count -gt 1) {
        throw "Multiple possible on-premises '$Name' commands are available. Remove the ambiguity before running reconciliation."
    }
    if ($onPremises.Count -eq 0) {
        if ($Optional) { return }
        throw "The on-premises '$Name' command is unavailable. Connect through Exchange Management Shell or provide an on-premises Exchange URI."
    }
    return $onPremises[0]
}

function Connect-HrrExchangeOnline {
    param(
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][object]$Context
    )

    foreach ($propertyName in @('PreExistingExchangeOnlineConnectionIds', 'ExchangeOnlineConnectionIds')) {
        if (-not $Context.PSObject.Properties[$propertyName]) {
            $Context | Add-Member -NotePropertyName $propertyName -NotePropertyValue @()
        }
    }

    $connectionInfoCommand = Get-Command Get-ConnectionInformation -ErrorAction SilentlyContinue
    if ($connectionInfoCommand) {
        $allExisting = @(Get-ConnectionInformation -ErrorAction Stop | Where-Object { $_.State -eq 'Connected' })
        $existing = @($allExisting | Where-Object {
            $knownTenant = [string](Get-HrrProperty $_ @('TenantID', 'Organization'))
            $knownTenant -and $knownTenant.Equals([string]$Configuration.Tenant, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($existing.Count -gt 0) {
            $Context.ExchangeOnlineConnected = $true
            return
        }
        $Context.PreExistingExchangeOnlineConnectionIds = @(
            $allExisting | ForEach-Object { [string](Get-HrrProperty $_ @('ConnectionId')) } | Where-Object { $_ }
        )
    }
    if (-not (Get-Command Connect-ExchangeOnline -ErrorAction SilentlyContinue)) {
        throw 'ExchangeOnlineManagement is not installed or Connect-ExchangeOnline is unavailable.'
    }
    if (-not $Configuration.Tenant) {
        throw 'Tenant is required when establishing a new Exchange Online connection.'
    }

    $parameters = @{
        Organization = $Configuration.Tenant
        ExchangeEnvironmentName = Get-HrrExchangeEnvironmentName $Configuration.CloudEnvironment
        ShowBanner = $false
        ErrorAction = 'Stop'
    }
    switch ($Configuration.AuthenticationMethod) {
        'Certificate' {
            if (-not $Configuration.ApplicationId -or
                (-not $Configuration.CertificateThumbprint -and -not $Configuration.Certificate)) {
                throw 'Certificate authentication requires ApplicationId and either CertificateThumbprint or Certificate.'
            }
            $parameters.AppId = $Configuration.ApplicationId
            if ($Configuration.Certificate) {
                $parameters.Certificate = $Configuration.Certificate
            } else {
                $parameters.CertificateThumbprint = $Configuration.CertificateThumbprint
            }
        }
        'ManagedIdentity' {
            $parameters.ManagedIdentity = $true
            if ($Configuration.ApplicationId) {
                $parameters.ManagedIdentityAccountId = $Configuration.ApplicationId
            }
        }
        'Interactive' {}
        'DeviceCode' { $parameters.Device = $true }
        default { throw "Unsupported authentication method '$($Configuration.AuthenticationMethod)'." }
    }
    Connect-ExchangeOnline @parameters
    $Context.ExchangeOnlineConnected = $true
    $Context.OwnedExchangeOnline = $true
    if (Get-Command Get-ConnectionInformation -ErrorAction SilentlyContinue) {
        $Context.ExchangeOnlineConnectionIds = @(
            Get-ConnectionInformation -ErrorAction Stop |
                Where-Object { $_.State -eq 'Connected' } |
                ForEach-Object { [string](Get-HrrProperty $_ @('ConnectionId')) } |
                Where-Object { $_ -and $Context.PreExistingExchangeOnlineConnectionIds -notcontains $_ }
        )
    }
}

function Connect-HrrOnPremisesExchange {
    param(
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][object]$Context
    )

    if (Get-HrrOnPremisesCommand -Name 'Get-Recipient' -Optional) {
        $Context.OnPremisesConnected = $true
        return
    }

    $existingExchangeSessions = @()
    if (Get-Command Get-PSSession -ErrorAction SilentlyContinue) {
        $existingExchangeSessions = @(Get-PSSession -State Open -ErrorAction SilentlyContinue |
            Where-Object { $_.ConfigurationName -eq 'Microsoft.Exchange' })
    }
    if ($existingExchangeSessions.Count -gt 1 -and -not $Configuration.OnPremisesExchangeUri) {
        throw 'Multiple open Exchange Management Shell sessions were found. Specify OnPremisesExchangeUri to select an endpoint.'
    }
    if ($existingExchangeSessions.Count -gt 0 -and -not $Configuration.OnPremisesExchangeUri) {
        $session = $existingExchangeSessions[0]
        $commands = @(
            'Get-Recipient', 'Get-User', 'Get-Group', 'Get-RemoteMailbox',
            'Enable-RemoteMailbox', 'Set-RemoteMailbox',
            'Enable-MailUser', 'Set-MailUser',
            'Enable-MailContact', 'Set-MailContact',
            'Enable-DistributionGroup', 'Set-DistributionGroup'
        )
        $proxyModule = Import-PSSession -Session $session -CommandName $commands `
            -DisableNameChecking -AllowClobber -ErrorAction Stop
        if (-not (Get-HrrOnPremisesCommand -Name 'Get-Recipient' -Optional)) {
            Remove-Module -ModuleInfo $proxyModule -Force -ErrorAction SilentlyContinue
            throw 'The open Exchange Management Shell session did not expose Get-Recipient.'
        }
        if (-not $Context.PSObject.Properties['OnPremisesProxyModule']) {
            $Context | Add-Member -NotePropertyName OnPremisesProxyModule -NotePropertyValue $null
        }
        $Context.OnPremisesProxyModule = $proxyModule
        $Context.OnPremisesSession = $session
        $Context.OnPremisesConnected = $true
        return
    }
    if (-not $Configuration.OnPremisesExchangeUri) {
        $Context.OnPremisesConnected = $false
        Write-Warning 'Exchange Management Shell cmdlets and an open Exchange session are unavailable. Continuing with an incomplete on-premises inventory; provide OnPremisesExchangeUri to connect.'
        return
    }
    $connectionUri = [uri]$Configuration.OnPremisesExchangeUri
    if (-not $connectionUri.IsAbsoluteUri -or $connectionUri.Scheme -ne 'https') {
        throw 'OnPremisesExchangeUri must be an absolute HTTPS URI.'
    }
    $parameters = @{
        ConfigurationName = 'Microsoft.Exchange'
        ConnectionUri = $Configuration.OnPremisesExchangeUri
        Authentication = $Configuration.OnPremisesAuthentication
        ErrorAction = 'Stop'
    }
    if ($Configuration.OnPremisesCredential) {
        $parameters.Credential = $Configuration.OnPremisesCredential
    }
    $session = New-PSSession @parameters
    try {
        Import-PSSession -Session $session -DisableNameChecking -AllowClobber -ErrorAction Stop | Out-Null
    } catch {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
        throw
    }
    $Context.OnPremisesSession = $session
    $Context.OnPremisesConnected = $true
    $Context.OwnedOnPremises = $true
}

function Connect-HrrEnvironment {
    param(
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][object]$Context
    )

    Connect-HrrOnPremisesExchange -Configuration $Configuration -Context $Context
    Connect-HrrExchangeOnline -Configuration $Configuration -Context $Context
}

function Disconnect-HrrEnvironment {
    param([Parameter(Mandatory)][object]$Context)

    if ($Context.OwnedExchangeOnline -and (Get-Command Disconnect-ExchangeOnline -ErrorAction SilentlyContinue)) {
        $disconnectCommand = Get-Command Disconnect-ExchangeOnline -ErrorAction Stop
        if ($Context.ExchangeOnlineConnectionIds -and $disconnectCommand.Parameters.ContainsKey('ConnectionId')) {
            foreach ($connectionId in $Context.ExchangeOnlineConnectionIds) {
                try {
                    Disconnect-ExchangeOnline -ConnectionId $connectionId -Confirm:$false -ErrorAction Stop
                } catch {
                    Write-Warning "Unable to disconnect Exchange Online connection '$connectionId': $($_.Exception.Message)"
                }
            }
        } elseif (-not $Context.PreExistingExchangeOnlineConnectionIds -or
            @($Context.PreExistingExchangeOnlineConnectionIds).Count -eq 0) {
            try {
                Disconnect-ExchangeOnline -Confirm:$false -ErrorAction Stop
            } catch {
                Write-Warning "Unable to disconnect the module-created Exchange Online connection: $($_.Exception.Message)"
            }
        } else {
            Write-Warning 'This Exchange Online module cannot disconnect a specific connection. Existing sessions are preserved to avoid disconnecting user-owned sessions.'
        }
    }
    if ($Context.OwnedOnPremises -and $Context.OnPremisesSession) {
        try {
            Remove-PSSession -Session $Context.OnPremisesSession -ErrorAction Stop
        } catch {
            Write-Warning "Unable to remove the module-created on-premises Exchange session: $($_.Exception.Message)"
        }
    }
    if ($Context.PSObject.Properties['OnPremisesProxyModule'] -and $Context.OnPremisesProxyModule) {
        try {
            Remove-Module -ModuleInfo $Context.OnPremisesProxyModule -Force -ErrorAction Stop
        } catch {
            Write-Warning "Unable to remove the temporary Exchange command proxies: $($_.Exception.Message)"
        }
    }
}

function Get-HrrRecipientInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('OnPremises', 'ExchangeOnline')]
        [string]$Side,
        [string[]]$ExcludedTypes = @()
    )

    if ($Side -eq 'ExchangeOnline') {
        $getCommand = Get-Command Get-EXORecipient -ErrorAction SilentlyContinue
        if (-not $getCommand) {
            throw 'Get-EXORecipient is unavailable. Install ExchangeOnlineManagement V3 and connect to Exchange Online.'
        }
        $properties = @(
            'ExternalDirectoryObjectId', 'PrimarySmtpAddress',
            'Alias', 'ExchangeGuid', 'ExternalEmailAddress', 'EmailAddresses',
            'RecipientType', 'RecipientTypeDetails'
        )
        $recipients = @(Get-EXORecipient -ResultSize Unlimited -Properties $properties -ErrorAction Stop)
    } else {
        $getRecipient = Get-HrrOnPremisesCommand -Name 'Get-Recipient'
        $recipients = @(& $getRecipient -ResultSize Unlimited -ErrorAction Stop)
    }

    foreach ($recipient in $recipients) {
        $snapshot = ConvertTo-HrrSnapshot -Recipient $recipient -Side $Side
        if ($ExcludedTypes -notcontains $snapshot.RecipientTypeDetails -and
            $ExcludedTypes -notcontains $snapshot.RecipientType) {
            $snapshot
        }
    }
}

function Add-HrrExchangeOnlineUserAttributes {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Recipients
    )

    if ($Recipients.Count -eq 0) { return }
    if (-not (Get-Command Get-ConnectionInformation -ErrorAction SilentlyContinue)) {
        throw 'Get-ConnectionInformation is unavailable; cannot identify the Exchange Online Get-User command.'
    }
    $connections = @(Get-ConnectionInformation -ErrorAction Stop | Where-Object {
        $_.State -eq 'Connected' -and $_.ConnectionUsedForInbuiltCmdlets -eq $true -and $_.IsEopSession -ne $true
    })
    if ($connections.Count -ne 1 -or -not $connections[0].ModuleName) {
        throw 'Cannot uniquely identify the Exchange Online connection used by Get-EXORecipient.'
    }
    $moduleName = Split-Path -Path ([string]$connections[0].ModuleName) -Leaf
    $commandName = 'Get-' + [string]$connections[0].ModulePrefix + 'User'
    $getUser = Get-Command -Name "$moduleName\$commandName" -ErrorAction Stop
    $users = @(& $getUser -ResultSize Unlimited -ErrorAction Stop)

    $usersById = @{}
    $duplicateUserIds = @{}
    foreach ($user in $users) {
        $id = ConvertTo-HrrNormalizedString (Get-HrrProperty $user @('ExternalDirectoryObjectId'))
        if (-not $id) { continue }
        if ($usersById.ContainsKey($id)) {
            $duplicateUserIds[$id] = $true
        } else {
            $usersById[$id] = $user
        }
    }
    $recipientIdCounts = @{}
    foreach ($recipient in $Recipients) {
        $id = $recipient.ExternalDirectoryObjectId
        if ($id) {
            if (-not $recipientIdCounts.ContainsKey($id)) { $recipientIdCounts[$id] = 0 }
            $recipientIdCounts[$id]++
        }
    }
    $ambiguousCount = 0
    foreach ($recipient in $Recipients) {
        $id = $recipient.ExternalDirectoryObjectId
        if (-not $id -or -not $usersById.ContainsKey($id)) { continue }
        if ($duplicateUserIds.ContainsKey($id) -or $recipientIdCounts[$id] -ne 1) {
            $ambiguousCount++
            continue
        }
        $user = $usersById[$id]
        if (-not $recipient.UserPrincipalName) {
            $recipient.UserPrincipalName = ConvertTo-HrrNormalizedString (Get-HrrProperty $user @('UserPrincipalName'))
        }
        if ($null -eq $recipient.IsDirSynced) {
            $recipient.IsDirSynced = ConvertTo-HrrBoolean (Get-HrrProperty $user @('IsDirSynced'))
        }
    }
    if ($ambiguousCount -gt 0) {
        Write-Warning "Exchange Online user attributes were not merged for $ambiguousCount recipient(s) with duplicate external directory IDs."
    }
}

function Get-HrrLdapDirectoryObjects {
    param(
        [Parameter(Mandatory)][string]$Filter,
        [Parameter(Mandatory)][string[]]$Properties,
        [AllowNull()][string]$DomainController,
        [AllowNull()][string]$SearchBase
    )

    $serverPath = if ($DomainController) { "$DomainController/" } else { '' }
    $rootDse = $null
    $root = $null
    $searcher = $null
    $results = $null
    try {
        if (-not $SearchBase) {
            $rootDse = [System.DirectoryServices.DirectoryEntry]::new("LDAP://${serverPath}RootDSE")
            $SearchBase = [string]$rootDse.Properties['defaultNamingContext'].Value
            if (-not $SearchBase) { throw 'The domain controller did not return a default naming context.' }
        }
        $root = [System.DirectoryServices.DirectoryEntry]::new("LDAP://$serverPath$SearchBase")
        $searcher = [System.DirectoryServices.DirectorySearcher]::new($root)
        $searcher.Filter = $Filter
        $searcher.PageSize = 500
        foreach ($property in @($Properties + 'distinguishedName')) {
            [void]$searcher.PropertiesToLoad.Add($property)
        }
        $results = $searcher.FindAll()
        foreach ($result in $results) {
            $values = [ordered]@{}
            foreach ($property in @($Properties + 'distinguishedName')) {
                $items = @($result.Properties[$property] | ForEach-Object { $_ })
                $values[$property] = if ($property -in @('objectClass', 'proxyAddresses')) {
                    $items
                } elseif ($items.Count -gt 0) {
                    $items[0]
                } else {
                    $null
                }
            }
            [pscustomobject]$values
        }
    } finally {
        if ($null -ne $results) { $results.Dispose() }
        if ($null -ne $searcher) { $searcher.Dispose() }
        if ($null -ne $root) { $root.Dispose() }
        if ($null -ne $rootDse) { $rootDse.Dispose() }
    }
}

function Get-HrrDirectoryInventory {
    param(
        [Parameter(Mandatory)][object[]]$Online,
        [object[]]$OnPrem = @(),
        [AllowNull()][string]$DomainController,
        [AllowNull()][string]$SearchBase,
        [switch]$AdOnly
    )

    $adCommand = Get-Command Get-ADObject -ErrorAction SilentlyContinue
    $ldapError = $null
    $directoryResult = & {
        $all = [System.Collections.Generic.List[object]]::new()
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $filters = [System.Collections.Generic.List[string]]::new()
        foreach ($recipient in $Online) {
            $terms = [System.Collections.Generic.List[string]]::new()
            foreach ($entry in @(
                @{ Attribute = 'mail'; Value = $recipient.PrimarySmtpAddress },
                @{ Attribute = 'msDS-ExternalDirectoryObjectId'; Value = $recipient.ExternalDirectoryObjectId },
                @{ Attribute = 'userPrincipalName'; Value = $recipient.UserPrincipalName },
                @{ Attribute = 'mailNickname'; Value = $recipient.Alias },
                @{ Attribute = 'sAMAccountName'; Value = $recipient.Alias }
            )) {
                if ($entry.Value) {
                    $escaped = Get-HrrLdapEscapedValue ([string]$entry.Value)
                    $terms.Add("($($entry.Attribute)=$escaped)")
                }
            }
            $externalIdValues = @(Get-HrrAdExternalIdSearchValues $recipient)
            if ($externalIdValues.Count -gt 1) {
                $escaped = Get-HrrLdapEscapedValue $externalIdValues[1]
                $terms.Add("(msDS-ExternalDirectoryObjectId=$escaped)")
            }
            foreach ($address in $recipient.EmailAddresses) {
                $text = [string]$address
                if ($text -match '^[A-Za-z][A-Za-z0-9-]*:') {
                    $escaped = Get-HrrLdapEscapedValue $text
                    $terms.Add("(proxyAddresses=$escaped)")
                }
            }
            if ($terms.Count -gt 0) {
                $filters.Add("(|$($terms -join ''))")
            }
        }
        foreach ($recipient in $OnPrem) {
            if ($recipient.DistinguishedName) {
                $escaped = Get-HrrLdapEscapedValue $recipient.DistinguishedName
                $filters.Add("(distinguishedName=$escaped)")
            }
        }
        for ($offset = 0; $offset -lt $filters.Count; $offset += 40) {
            $end = [Math]::Min($offset + 39, $filters.Count - 1)
            $parameters = @{
                LDAPFilter = "(|$(($filters[$offset..$end]) -join ''))"
                Properties = @('mail', 'proxyAddresses', 'userPrincipalName', 'mailNickname', 'sAMAccountName', 'msDS-ExternalDirectoryObjectId', 'objectClass', 'objectGUID', 'groupType', 'Enabled', 'targetAddress')
                ErrorAction = 'Stop'
            }
            $objects = if ($adCommand) {
                if ($DomainController) { $parameters.Server = $DomainController }
                if ($SearchBase) { $parameters.SearchBase = $SearchBase }
                @(Get-ADObject @parameters)
            } else {
                try {
                    @(Get-HrrLdapDirectoryObjects -Filter $parameters.LDAPFilter -Properties $parameters.Properties `
                        -DomainController $DomainController -SearchBase $SearchBase)
                } catch {
                    $ldapError = $_.Exception.Message
                    break
                }
            }
            foreach ($directoryObject in $objects) {
                $snapshot = ConvertTo-HrrSnapshot -Recipient $directoryObject -Side OnPremises
                $uniqueId = if ($snapshot.DistinguishedName) { $snapshot.DistinguishedName } else { $snapshot.Identity }
                if ($uniqueId -and $seen.Add($uniqueId)) {
                    $all.Add($snapshot)
                }
            }
        }
        if (-not $ldapError) {
            $source = if ($adCommand) { 'ActiveDirectoryModule' } else { 'ActiveDirectoryLdap' }
            [pscustomobject]@{ Available = $true; Objects = $all.ToArray(); Source = $source; Error = $null }
        } else {
            [pscustomobject]@{ Available = $false; Objects = @(); Source = 'ActiveDirectoryLdap'; Error = $ldapError }
        }
    }
    if ($directoryResult.Available -or $AdOnly) { return $directoryResult }
    Write-Warning "Active Directory LDAP lookup failed: $($directoryResult.Error). Trying the reduced Exchange directory inventory."

    $getUser = Get-HrrOnPremisesCommand -Name 'Get-User' -Optional
    $getGroup = Get-HrrOnPremisesCommand -Name 'Get-Group' -Optional
    if ($getUser -and $getGroup) {
        try {
            $users = @(& $getUser -ResultSize Unlimited -ErrorAction Stop)
            $groups = @(& $getGroup -ResultSize Unlimited -ErrorAction Stop)
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $objects = @($users + $groups | ForEach-Object {
                $snapshot = ConvertTo-HrrSnapshot -Recipient $_ -Side OnPremises
                $uniqueId = if ($snapshot.DistinguishedName) { $snapshot.DistinguishedName } else { $snapshot.Identity }
                if (-not $uniqueId -or $seen.Add($uniqueId)) { $snapshot }
            })
            return [pscustomobject]@{ Available = $true; Objects = $objects; Source = 'ExchangeDirectoryView'; Error = $null }
        } catch {
            return [pscustomobject]@{ Available = $false; Objects = @(); Source = 'ExchangeDirectoryView'; Error = $_.Exception.Message }
        }
    }
    return [pscustomobject]@{
        Available = $false
        Objects = @()
        Source = 'Unavailable'
        Error = 'ActiveDirectory module and Exchange Get-User/Get-Group inventory cmdlets are unavailable.'
    }
}
