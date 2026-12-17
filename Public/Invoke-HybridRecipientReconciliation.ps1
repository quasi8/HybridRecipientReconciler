function Test-HrrTypeExcluded {
    param([AllowNull()][object]$Recipient,[string[]]$ExcludedTypes = @())
    if ($null -eq $Recipient) { return $false }
    return ($ExcludedTypes -contains $Recipient.RecipientType -or
        $ExcludedTypes -contains $Recipient.RecipientTypeDetails)
}

function New-HrrOutputRecord {
    param(
        [AllowNull()][object]$OnPrem,
        [AllowNull()][object]$Online,
        [string[]]$Scenarios,
        [string]$ErrorMessage
    )
    $correlation = [pscustomobject]@{
        OnPrem = $OnPrem
        Online = $Online
        MatchMethod = $null
        MatchConfidence = 'None'
        IdentityConflict = $null
        Scenario = $Scenarios
    }
    $record = Compare-HrrPair $correlation
    if ($ErrorMessage) {
        $record.ErrorMessage = $ErrorMessage
    }
    return $record
}

function Invoke-HybridRecipientReconciliation {
    <#
    .SYNOPSIS
    Compares Exchange recipients and optionally performs explicitly authorized, guarded remediation.

    .DESCRIPTION
    Report mode is read-only and the default. WhatIf mode builds a proposed action plan without changes.
    Remediate mode requires both a selected remediation switch and -ConfirmRemediation. Creation handlers
    only enable Exchange recipients on an already-existing, uniquely matched AD object; no AD security
    principal creation cmdlet is used by this module.

    .EXAMPLE
    Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Report -ReportFormat Both

    .EXAMPLE
    Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode WhatIf `
      -CreateMissingOnPremObjects -FixRemoteRoutingAddress -RemoteRoutingDomain contoso.mail.onmicrosoft.com

    .EXAMPLE
    Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Remediate `
      -ConfirmRemediation -FixRemoteRoutingAddress -RemoteRoutingDomain contoso.mail.onmicrosoft.com
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [ValidateSet('Report', 'WhatIf', 'Remediate')]
        [string]$Mode = 'Report',

        [psobject]$Context,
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
        [string]$OutputPath = (Join-Path $PWD 'Reports'),
        [switch]$SeparateScenarioCsv,
        [bool]$IncludeTimestamp = $true,
        [string]$LogPath = (Join-Path $PWD 'Logs/HybridRecipientReconciler.jsonl'),
        [ValidateSet('Error', 'Warning', 'Information', 'Verbose')]
        [string]$LogLevel = 'Information',
        [string]$FailureNotificationScript
    )

    $actionsRequested = $FixAll -or $CreateMissingOnPremObjects -or $FixExchangeGuid -or $FixRemoteRoutingAddress
    if ($Mode -eq 'Report' -and $actionsRequested) {
        throw 'Report mode is read-only. Select WhatIf or Remediate to evaluate or perform requested actions.'
    }
    if ($Mode -eq 'Remediate' -and -not $actionsRequested) {
        throw 'Remediate mode requires at least one of -CreateMissingOnPremObjects, -FixExchangeGuid, -FixRemoteRoutingAddress, or -FixAll.'
    }
    if ($Mode -eq 'Remediate' -and -not $ConfirmRemediation) {
        throw 'Remediate mode requires explicit authorization with -ConfirmRemediation.'
    }
    if ($FailureNotificationScript -and -not (Test-Path -LiteralPath $FailureNotificationScript -PathType Leaf)) {
        throw "Failure notification script '$FailureNotificationScript' does not exist."
    }
    if (($OnPremisesExchangeUri -or $Tenant) -and -not $Context) {
        if (-not $Tenant) {
            throw 'Tenant is required when the function must establish an Exchange Online connection.'
        }
    }

    $effectiveCreate = [bool]($CreateMissingOnPremObjects -or $FixAll)
    $effectiveGuid = [bool]($FixExchangeGuid -or $FixAll)
    $effectiveRouting = [bool]($FixRemoteRoutingAddress -or $FixAll)
    $executionId = [guid]::NewGuid().ToString()
    $startedAt = [DateTime]::UtcNow
    $progressId = 1
    $progressActivity = 'Hybrid recipient reconciliation'
    $notificationAttempted = $false
    $ownedContext = $false
    $connectionContext = $Context
    $audit = [System.Collections.Generic.List[object]]::new()
    $records = [System.Collections.Generic.List[object]]::new()
    $onPrem = @()
    $online = @()
    $onPremError = $null
    $onlineError = $null
    $directory = [pscustomobject]@{ Available = $false; Objects = @(); Source = 'Unavailable'; Error = 'AD search not performed.' }
    $stageTimer = [Diagnostics.Stopwatch]::StartNew()
    $stageTimings = [ordered]@{}
    $metadata = [ordered]@{
        ExecutionId = $executionId
        StartedAt = $startedAt
        Mode = $Mode
        Tenant = if ($connectionContext) { $connectionContext.Tenant } else { $Tenant }
        CloudEnvironment = if ($connectionContext) { $connectionContext.CloudEnvironment } else { $CloudEnvironment }
        AuthenticationMethod = if ($connectionContext) { $connectionContext.AuthenticationMethod } else { $AuthenticationMethod }
        OnPremisesDiscovered = 0
        ExchangeOnlineDiscovered = 0
        Compared = 0
        Discrepancies = 0
        RemediationAttempts = 0
        RemediationSuccesses = 0
        RemediationFailures = 0
    }

    try {
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Preparing Exchange connections...' -PercentComplete 5
        if (-not $connectionContext) {
            if (-not $Tenant) {
                throw 'Tenant is required unless an established -Context is supplied.'
            }
            $connectionContext = [pscustomobject]@{
                Tenant = $metadata.Tenant
                CloudEnvironment = $metadata.CloudEnvironment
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
            $ownedContext = $true
            Connect-HrrEnvironment -Configuration $connectionContext -Context $connectionContext
        } else {
            Write-Progress -Id $progressId -Activity $progressActivity `
                -Status 'Using the supplied Exchange connection context...' -PercentComplete 12
        }
        $stageTimings.Connections = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        $stageTimer.Restart()

        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Discovering on-premises Exchange recipients...' -PercentComplete 20
        try {
            $onPrem = @(Get-HrrRecipientInventory -Side OnPremises -ExcludedTypes $ExcludeOnPremisesDiscoveryType)
        } catch {
            $onPremError = $_.Exception.Message
            Write-Warning "On-premises Exchange recipient discovery failed: $onPremError The report is incomplete and remediation will be skipped."
        }
        $stageTimings.OnPremisesDiscovery = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        $stageTimer.Restart()
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status ("On-premises discovery complete: {0} recipients." -f $onPrem.Count) -PercentComplete 35
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Discovering Exchange Online recipients...' -PercentComplete 40
        try {
            $online = @(Get-HrrRecipientInventory -Side ExchangeOnline -ExcludedTypes $ExcludeExchangeOnlineDiscoveryType)
        } catch {
            $onlineError = $_.Exception.Message
        }
        if (-not $onlineError -and $online.Count -gt 0) {
            Write-Progress -Id $progressId -Activity $progressActivity `
                -Status 'Retrieving Exchange Online user identity and synchronization attributes...' -PercentComplete 50
            try {
                Add-HrrExchangeOnlineUserAttributes -Recipients $online
            } catch {
                $onlineError = "User attribute lookup failed: $($_.Exception.Message)"
                Write-Warning "Exchange Online recipients were retrieved, but $onlineError Remediation will be skipped."
            }
            $stageTimings.ExchangeOnlineDiscovery = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
            $stageTimer.Restart()
        }
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status ("Exchange Online discovery complete: {0} recipients." -f $online.Count) -PercentComplete 55
        $metadata.OnPremisesDiscovered = $onPrem.Count
        $metadata.ExchangeOnlineDiscovered = $online.Count
        $compareOnPrem = @($onPrem | Where-Object { -not (Test-HrrTypeExcluded $_ $ExcludeComparisonType) })
        $compareOnline = @($online | Where-Object { -not (Test-HrrTypeExcluded $_ $ExcludeComparisonType) })
        $directoryInventoryLoadedForCorrelation = $false
        $directoryAttemptedForCorrelation = $false
        $directoryCommandAvailable = [bool](Get-Command Get-ADObject -ErrorAction SilentlyContinue)
        if ($compareOnline.Count -gt 0) {
            $directoryAttemptedForCorrelation = $true
            Write-Progress -Id $progressId -Activity $progressActivity `
                -Status 'Looking up optional Active Directory identifiers...' -PercentComplete 60
            try {
                $directory = Get-HrrDirectoryInventory -Online $compareOnline -OnPrem $compareOnPrem `
                    -DomainController $DomainController -SearchBase $SearchBase -AdOnly
            } catch {
                $directory = [pscustomobject]@{ Available = $false; Objects = @(); Source = 'ActiveDirectory'; Error = $_.Exception.Message }
            }
            if (-not $directory.Available) {
                Write-Warning "Optional Active Directory identifier lookup failed: $($directory.Error). On-premises AD external IDs may be unavailable."
            }
            $directoryInventoryLoadedForCorrelation = $directory.Available -or $directoryCommandAvailable
        }
        $stageTimings.DirectoryLookup = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        $stageTimer.Restart()
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Preparing recipient correlation...' -PercentComplete 68
        $correlations = @(Get-HrrCorrelations -OnPrem $compareOnPrem -Online $compareOnline `
            -DirectoryObjects @($directory.Objects) -ProgressId $progressId)
        $stageTimings.Correlation = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        $stageTimer.Restart()
        $correlationIndex = 0
        $correlationTotal = $correlations.Count
        $comparisonMatches = 0
        $comparisonDiscrepancies = 0
        foreach ($correlation in $correlations) {
            $record = Compare-HrrPair $correlation
            if ((Test-HrrTypeExcluded $(if ($record.Online) { $record.Online } else { $record.OnPrem }) $ExcludeComparisonType)) {
                Add-HrrRecordScenario $record 'ExcludedFromComparison'
            }
            $knownTypes = @(
                'UserMailbox', 'SharedMailbox', 'RoomMailbox', 'EquipmentMailbox',
                'RemoteUserMailbox', 'RemoteSharedMailbox', 'RemoteRoomMailbox',
                'RemoteEquipmentMailbox', 'MailUser', 'GuestMailUser', 'MailContact',
                'MailUniversalDistributionGroup', 'MailUniversalSecurityGroup',
                'MailNonUniversalGroup', 'DistributionGroup', 'DynamicDistributionGroup',
                'GroupMailbox', 'PublicFolder'
            )
            $typeToCheck = if ($record.Online) { $record.Online } else { $record.OnPrem }
            if ($typeToCheck -and $typeToCheck.RecipientTypeDetails -notin $knownTypes) {
                Add-HrrRecordScenario $record 'UnsupportedRecipientType'
            }
            $records.Add($record)
            $correlationIndex++
            if ($record.ReconciliationStatus -eq 'Match') {
                $comparisonMatches++
            } else {
                $comparisonDiscrepancies++
            }
            if ($correlationIndex -eq 1 -or $correlationIndex -eq $correlationTotal -or $correlationIndex % 100 -eq 0) {
                $correlationPercent = 75 + [int](5 * $correlationIndex / [Math]::Max(1, $correlationTotal))
                Write-Progress -Id $progressId -Activity $progressActivity `
                    -Status ("Compared {0} of {1}; matches: {2}; discrepancies: {3} (comparison so far)." -f `
                        $correlationIndex, $correlationTotal, $comparisonMatches, $comparisonDiscrepancies) `
                    -PercentComplete $correlationPercent
            }
        }
        foreach ($excludedRecipient in @($onPrem | Where-Object { Test-HrrTypeExcluded $_ $ExcludeComparisonType })) {
            $records.Add((New-HrrOutputRecord -OnPrem $excludedRecipient -Scenarios @('ExcludedRecipientType', 'ExcludedFromComparison')))
        }
        foreach ($excludedRecipient in @($online | Where-Object { Test-HrrTypeExcluded $_ $ExcludeComparisonType })) {
            $records.Add((New-HrrOutputRecord -Online $excludedRecipient -Scenarios @('ExcludedRecipientType', 'ExcludedFromComparison')))
        }

        if ($onPremError) {
            $records.Add((New-HrrOutputRecord -Scenarios @('InsufficientPermissionsOrRetrievalError') -ErrorMessage "On-premises: $onPremError"))
        }
        if ($onlineError) {
            $records.Add((New-HrrOutputRecord -Scenarios @('InsufficientPermissionsOrRetrievalError') -ErrorMessage "Exchange Online: $onlineError"))
        }

        $comparisonEnded = $stageTimer.Elapsed.TotalSeconds
        $stageTimings.Comparison = [Math]::Round($comparisonEnded, 3)
        $onlineOnly = @($records | Where-Object { $_.Online -and -not $_.OnPrem })
        if ($onlineOnly.Count -gt 0 -and -not $directoryInventoryLoadedForCorrelation) {
            Write-Progress -Id $progressId -Activity $progressActivity `
                -Status 'Assessing existing AD objects for cloud-only recipients...' -PercentComplete 82
            try {
                $directory = Get-HrrDirectoryInventory -Online @($onlineOnly.Online) `
                    -DomainController $DomainController -SearchBase $SearchBase
            } catch {
                $directory = [pscustomobject]@{ Available = $false; Objects = @(); Source = 'ActiveDirectory'; Error = $_.Exception.Message }
            }
        } elseif ($onlineOnly.Count -eq 0 -and -not $directoryAttemptedForCorrelation) {
            $directory = [pscustomobject]@{ Available = $true; Objects = @(); Source = 'NotRequired'; Error = $null }
        }

        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Preparing and validating remediation assessments...' -PercentComplete 84
        $directoryIndex = if ($onlineOnly.Count -gt 0 -and $directory.Available -and -not ($onPremError -or $onlineError)) {
            New-HrrAdObjectIndex -DirectoryObjects @($directory.Objects)
        } else { $null }
        $onPremIndex = if (($directoryIndex -or $effectiveRouting -or $effectiveGuid) -and -not ($onPremError -or $onlineError)) {
            New-HrrOnPremRecipientIndex -Recipients $onPrem
        } else { $null }
        $assessmentCommandCache = @{}
        $assessmentStarted = $stageTimer.Elapsed.TotalSeconds
        $stageTimings.AssessmentPreparation = [Math]::Round($assessmentStarted - $comparisonEnded, 3)
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Planning and validating requested remediation...' -PercentComplete 84
        $assessmentIndex = 0
        foreach ($record in $records) {
            if ($assessmentIndex -eq 0 -or $assessmentIndex % 100 -eq 0) {
                $assessmentPercent = 84 + [int](4 * $assessmentIndex / [Math]::Max(1, $records.Count))
                Write-Progress -Id $progressId -Activity $progressActivity `
                    -Status ("Evaluating recipients {0} of {1}..." -f $assessmentIndex, $records.Count) `
                    -PercentComplete $assessmentPercent
            }
            $assessmentIndex++
            if ($record.DiscrepancyType -contains 'ExcludedFromComparison') {
                continue
            }
            if (($onPremError -or $onlineError) -and ($record.Online -or $record.OnPrem)) {
                $record.RemediationEligible = $false
                $record.RemediationStatus = 'SkippedIncompleteInventory'
                $record.RemediationChecks = @($record.RemediationChecks + 'Both Exchange inventories must be complete before remediation can be assessed.')
                continue
            }
            if ($record.Online -and -not $record.OnPrem) {
                $routing = if ($AutoDiscoverRemoteRoutingDomain) {
                    Get-HrrRoutingDomain -Online $record.Online -ConfiguredDomain $RemoteRoutingDomain
                } elseif ($RemoteRoutingDomain) {
                    Get-HrrRoutingDomain -Online $record.Online -ConfiguredDomain $RemoteRoutingDomain
                } else {
                    [pscustomobject]@{ Domain = $null; Error = 'Auto discovery is disabled and no RemoteRoutingDomain was supplied.' }
                }
                $record.RemoteRoutingDomain = $routing.Domain
                if ($routing.Error -and (Get-HrrProvisioningHandler $record.Online).Cmdlet -eq 'Enable-RemoteMailbox') {
                    $record.ErrorMessage = $routing.Error
                }
                Get-HrrProvisioningAssessment -Record $record -DirectoryInventory $directory `
                    -OnPremRecipients $onPrem -RemoteRoutingDomain $routing.Domain `
                    -ExcludedTypes @($ExcludeRemediationType + $ExcludeObjectCreationType) `
                    -DirectoryIndex $directoryIndex -OnPremIndex $onPremIndex -CommandCache $assessmentCommandCache
                if ((Test-HrrTypeExcluded $record.Online $ExcludeObjectCreationType) -or
                    (Test-HrrTypeExcluded $record.Online $ExcludeRemediationType)) {
                    $record.RemediationEligible = $false
                    $record.RemediationChecks = @($record.RemediationChecks + 'Recipient type is excluded from remediation.')
                    $record.RemediationStatus = 'SkippedExcludedType'
                    Add-HrrRecordScenario $record 'ExcludedRecipientType'
                }
                if ($effectiveCreate -and $record.RemediationEligible) {
                    $route = if ($record.RemoteRoutingDomain) { "$($record.Online.Alias)@$($record.RemoteRoutingDomain)" } else { $null }
                    $changes = [pscustomobject]@{
                        ExistingADObject = $record.AdObjectIdentity
                        ExchangeCmdlet = $record.RecommendedExchangeAction
                        RecipientType = $record.Online.RecipientTypeDetails
                        Alias = $record.Online.Alias
                        PrimarySmtpAddress = $record.Online.PrimarySmtpAddress
                        RemoteRoutingAddress = $route
                        ExchangeGuid = $record.Online.ExchangeGuid
                    }
                    Add-HrrPlannedAction -Record $record -Type 'CreateExistingAdRecipient' `
                        -Description "Create Exchange recipient on existing AD object using $($record.RecommendedExchangeAction)" `
                        -Changes $changes
                }
                continue
            }

            if (-not $record.Online -or -not $record.OnPrem) { continue }
            if (Test-HrrTypeExcluded $record.Online $ExcludeRemediationType) {
                $record.RemediationStatus = 'SkippedExcludedType'
                $record.RemediationChecks = @($record.RemediationChecks + 'Recipient type is excluded from remediation.')
                Add-HrrRecordScenario $record 'ExcludedRecipientType'
                continue
            }
            if ($record.MatchConfidence -notin @('High', 'Medium')) {
                if ($effectiveGuid -or $effectiveRouting) {
                    $record.RemediationStatus = 'SkippedLowConfidenceCorrelation'
                    $record.ErrorMessage = 'A high- or medium-confidence unique correlation is required before modifying the on-premises recipient.'
                }
                continue
            }
            if ($effectiveRouting) {
                $routing = Get-HrrRoutingDomain -Online $record.Online -ConfiguredDomain $RemoteRoutingDomain
                $record.RemoteRoutingDomain = $routing.Domain
                $expected = if ($routing.Domain -and $record.OnPrem.Alias) { "$($record.OnPrem.Alias)@$($routing.Domain)".ToLowerInvariant() } else { $null }
                if ($expected -and $record.OnPrem.RemoteRoutingAddress -ne $expected) {
                    if ($record.OnPrem.RecipientTypeDetails -notmatch '^(?i)Remote.*Mailbox$') {
                        $record.RemediationStatus = 'SkippedUnsupportedOnPremRecipient'
                        $record.ErrorMessage = 'Remote routing repair requires a remote mailbox recipient; no other recipient type is modified.'
                    } else {
                        if (Test-HrrOnPremOtherRecipient -Index $onPremIndex -Name 'RemoteRoutingAddress' `
                            -Value $expected -DistinguishedName $record.OnPrem.DistinguishedName) {
                            $record.RemediationStatus = 'SkippedConflictingRoutingAddress'
                            $record.ErrorMessage = 'Another on-premises recipient already uses the proposed remote routing address.'
                        } else {
                            Add-HrrPlannedAction -Record $record -Type 'FixRemoteRoutingAddress' `
                                -Description "Set-RemoteMailbox RemoteRoutingAddress to $expected" `
                                -Changes ([pscustomobject]@{
                                    Attribute = 'RemoteRoutingAddress'
                                    Before = $record.OnPrem.RemoteRoutingAddress
                                    After = $expected
                                })
                        }
                    }
                } elseif (-not $expected -and $routing.Error) {
                    $record.RemediationStatus = 'SkippedUnresolvedRoutingDomain'
                    $record.ErrorMessage = $routing.Error
                }
            }
            if ($effectiveGuid -and $record.OnPrem.ExchangeGuid -ne $record.Online.ExchangeGuid) {
                $onlineGuid = ConvertTo-HrrGuid $record.Online.ExchangeGuid
                if ($record.OnPrem.RecipientTypeDetails -notmatch '^(?i)Remote.*Mailbox$') {
                    $record.RemediationStatus = 'SkippedUnsupportedOnPremRecipient'
                    $record.ErrorMessage = 'Exchange GUID repair requires a remote mailbox recipient.'
                } elseif ($onlineGuid -and $onlineGuid -notlike 'INVALID:*') {
                    if ($RemediationAuthority -eq 'ExchangeOnline') {
                        if ($record.Online.IsDirSynced -eq $false) {
                            if (Test-HrrOnPremOtherRecipient -Index $onPremIndex -Name 'ExchangeGuid' `
                                -Value $onlineGuid -DistinguishedName $record.OnPrem.DistinguishedName) {
                                $record.RemediationStatus = 'SkippedConflictingExchangeGuid'
                                $record.ErrorMessage = 'Another on-premises recipient already uses the selected Exchange Online GUID.'
                            } else {
                                Add-HrrPlannedAction -Record $record -Type 'FixExchangeGuid' `
                                    -Description 'Set on-premises RemoteMailbox ExchangeGuid from selected Exchange Online authority' `
                                    -Changes ([pscustomobject]@{
                                        Attribute = 'ExchangeGuid'
                                        Before = $record.OnPrem.ExchangeGuid
                                        After = $onlineGuid
                                    })
                            }
                        } else {
                            $record.RemediationStatus = 'SkippedSynchronizationSafeguard'
                            $record.ErrorMessage = 'Exchange Online reports the object synchronized or synchronization state is unknown; do not override the on-premises source of authority.'
                        }
                    } else {
                        $record.RemediationStatus = 'SkippedAuthorityRequiresReview'
                        $record.ErrorMessage = 'Selected authority does not authorize an Exchange Online-side Exchange GUID write; no supported cloud-side write is performed.'
                    }
                } else {
                    $record.RemediationStatus = 'SkippedInvalidOnlineExchangeGuid'
                    $record.ErrorMessage = 'Exchange Online Exchange GUID is missing or invalid; it cannot be selected as the authoritative value.'
                }
            }
        }

        $stageTimings.Assessment = [Math]::Round($stageTimer.Elapsed.TotalSeconds - $assessmentStarted, 3)
        $actionStarted = $stageTimer.Elapsed.TotalSeconds
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status ("Evaluating recipients {0} of {1}..." -f $assessmentIndex, $records.Count) -PercentComplete 88
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Executing or previewing authorized actions...' -PercentComplete 89
        foreach ($record in $records) {
            foreach ($plannedAction in @($record.PlannedActions)) {
                if ($Mode -eq 'WhatIf') {
                    $record.RemediationStatus = 'WouldRemediate'
                    continue
                }
                if ($Mode -ne 'Remediate') { continue }

                $metadata.RemediationAttempts++
                $target = if ($record.AdObjectIdentity) { $record.AdObjectIdentity } elseif ($record.OnPrem) { $record.OnPrem.DistinguishedName } else { $record.PrimarySmtpAddress }
                if (-not $PSCmdlet.ShouldProcess($target, $plannedAction.Description)) {
                    $record.RemediationStatus = 'WhatIfOrDeclined'
                    continue
                }
                try {
                    $operation = switch ($plannedAction.Type) {
                        'CreateExistingAdRecipient' {
                            Invoke-HrrCreateExistingAdRecipient -Record $record `
                                -RemoteRoutingDomain ([string]$record.RemoteRoutingDomain) -OperationId $executionId
                        }
                        'FixExchangeGuid' {
                            Invoke-HrrRepairExchangeGuid -Record $record -ExecutionId $executionId -Authority $RemediationAuthority
                        }
                        'FixRemoteRoutingAddress' {
                            Invoke-HrrRepairRemoteRoutingAddress -Record $record `
                                -RemoteRoutingDomain $record.RemoteRoutingDomain -ExecutionId $executionId
                        }
                        default { throw "No safe handler exists for planned action '$($plannedAction.Type)'." }
                    }
                    $audit.Add($operation)
                    $metadata.RemediationSuccesses++
                    if ($plannedAction.Type -ne 'CreateExistingAdRecipient') {
                        $record.RemediationStatus = 'Success'
                    }
                } catch {
                    $record.RemediationStatus = 'Failed'
                    $record.ErrorMessage = $_.Exception.Message
                    if ($plannedAction.Type -eq 'CreateExistingAdRecipient') {
                        $record.AdProvisioningStatus = 'ExchangeRecipientCreationFailed'
                        Add-HrrRecordScenario $record 'ExchangeRecipientCreationFailed'
                    }
                    $audit.Add([pscustomobject]@{
                        ExecutionId = $executionId
                        Timestamp = [DateTime]::UtcNow.ToString('o')
                        Action = $plannedAction.Description
                        Identity = $target
                        Before = $plannedAction.Changes
                        After = $null
                        Status = 'Failure'
                        Error = $_.Exception.Message
                    })
                    $metadata.RemediationFailures++
                }
            }
        }

        $stageTimings.ActionExecution = [Math]::Round($stageTimer.Elapsed.TotalSeconds - $actionStarted, 3)
        $stageTimings.ComparisonAndAssessment = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        $stageTimer.Restart()
        $metadata.Compared = $records.Count
        $metadata.Discrepancies = @($records | Where-Object ReconciliationStatus -eq 'Discrepancy').Count
        $retrievalErrorCount = @(@($onPremError, $onlineError) | Where-Object { $_ }).Count
        $adLookupFailureCount = @($records | Where-Object { $_.DiscrepancyType -contains 'ADLookupUnavailable' }).Count
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Writing audit events and generating reports...' -PercentComplete 94
        $summaryLevel = if ($metadata.RemediationFailures -gt 0) { 'Error' } elseif ($retrievalErrorCount -gt 0 -or $adLookupFailureCount -gt 0) { 'Warning' } else { 'Information' }
        if ($LogPath) {
            if (Test-HrrLogLevel -ConfiguredLevel $LogLevel -EventLevel $summaryLevel) {
                Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                    Level = $summaryLevel
                    ExecutionId = $executionId
                    Timestamp = [DateTime]::UtcNow.ToString('o')
                    EventType = 'ExecutionSummary'
                    Mode = $Mode
                    Tenant = $metadata.Tenant
                    CloudEnvironment = $metadata.CloudEnvironment
                    AuthenticationMethod = $metadata.AuthenticationMethod
                    OnPremisesConnected = $connectionContext.OnPremisesConnected
                    ExchangeOnlineConnected = $connectionContext.ExchangeOnlineConnected
                    OnPremisesEndpoint = $connectionContext.OnPremisesExchangeUri
                    DirectoryLookupSource = $directory.Source
                    OnPremisesDiscovered = $onPrem.Count
                    ExchangeOnlineDiscovered = $online.Count
                    Compared = $metadata.Compared
                    Discrepancies = $metadata.Discrepancies
                    RemediationAttempts = $metadata.RemediationAttempts
                    RemediationSuccesses = $metadata.RemediationSuccesses
                    RemediationFailures = $metadata.RemediationFailures
                    RetrievalErrors = @($onPremError, $onlineError) | Where-Object { $_ }
                    Operations = $audit.ToArray()
                })
            }
            foreach ($record in $records) {
                $eventLevel = if ($record.RemediationStatus -eq 'Failed') { 'Error' } elseif ($record.ReconciliationStatus -eq 'Discrepancy') { 'Warning' } else { 'Information' }
                if (-not (Test-HrrLogLevel -ConfiguredLevel $LogLevel -EventLevel $eventLevel)) { continue }
                $row = Get-HrrReportRow $record
                Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                    Level = $eventLevel
                    ExecutionId = $executionId
                    Timestamp = [DateTime]::UtcNow.ToString('o')
                    EventType = 'ObjectCompared'
                    Object = [pscustomobject]@{
                        PrimarySmtpAddress = $row.PrimarySmtpAddress
                        RecipientType = $row.RecipientType
                        MatchMethod = $row.MatchMethod
                        MatchConfidence = $row.MatchConfidence
                        ReconciliationStatus = $row.ReconciliationStatus
                        DiscrepancyType = $row.DiscrepancyType
                        RemediationStatus = $row.RemediationStatus
                    }
                })
                if (Test-HrrLogLevel -ConfiguredLevel $LogLevel -EventLevel 'Verbose') {
                    Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                        Level = 'Verbose'
                        ExecutionId = $executionId
                        Timestamp = [DateTime]::UtcNow.ToString('o')
                        EventType = 'ObjectDetails'
                        Object = $row
                    })
                }
            }
            foreach ($operation in $audit) {
                $eventLevel = if ($operation.Status -eq 'Failure') { 'Error' } else { 'Information' }
                if (Test-HrrLogLevel -ConfiguredLevel $LogLevel -EventLevel $eventLevel) {
                    Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                        Level = $eventLevel
                        ExecutionId = $executionId
                        Timestamp = [DateTime]::UtcNow.ToString('o')
                        EventType = 'RemediationOperation'
                        Operation = $operation
                    })
                }
            }
        }

        $reportRecords = @($records | Where-Object {
            -not (Test-HrrTypeExcluded $(if ($_.Online) { $_.Online } else { $_.OnPrem }) $ExcludeReportingType)
        })
        $reportFiles = Export-HrrReports -Records $reportRecords -Metadata ([pscustomobject]$metadata) `
            -OutputPath $OutputPath -Format $ReportFormat -SeparateScenarioCsv:$SeparateScenarioCsv `
            -IncludeTimestamp:$IncludeTimestamp
        $stageTimings.LoggingAndReports = [Math]::Round($stageTimer.Elapsed.TotalSeconds, 3)
        if ($LogPath -and (Test-HrrLogLevel -ConfiguredLevel $LogLevel -EventLevel $summaryLevel)) {
            Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                Level = $summaryLevel
                ExecutionId = $executionId
                Timestamp = [DateTime]::UtcNow.ToString('o')
                EventType = 'StageTimings'
                Seconds = [pscustomobject]$stageTimings
            })
        }
        Write-Progress -Id $progressId -Activity $progressActivity `
            -Status 'Reports generated.' -PercentComplete 100
        if ($FailureNotificationScript -and
            ($metadata.RemediationFailures -gt 0 -or $retrievalErrorCount -gt 0 -or $adLookupFailureCount -gt 0)) {
            $notification = [pscustomobject]@{
                ExecutionId = $executionId
                Mode = $Mode
                Status = 'CompletedWithErrors'
                RemediationFailures = $metadata.RemediationFailures
                RetrievalErrorCount = $retrievalErrorCount
                ADLookupFailureCount = $adLookupFailureCount
                ReportFiles = $reportFiles
            }
            $notificationAttempted = $true
            & $FailureNotificationScript -ExecutionSummary $notification | Out-Null
        }

        [pscustomobject]@{
            ExecutionId = $executionId
            Mode = $Mode
            StartedAt = $startedAt
            OnPremisesDiscovered = $onPrem.Count
            ExchangeOnlineDiscovered = $online.Count
            Correlated = @($records | Where-Object { $_.MatchConfidence -in @('High', 'Medium', 'Low') }).Count
            Matching = @($records | Where-Object ReconciliationStatus -eq 'Match').Count
            Discrepancies = $metadata.Discrepancies
            RemediationAttempts = $metadata.RemediationAttempts
            RemediationSuccesses = $metadata.RemediationSuccesses
            RemediationFailures = $metadata.RemediationFailures
            RetrievalErrorCount = $retrievalErrorCount
            DirectoryLookupAvailable = $directory.Available
            DirectoryLookupSource = $directory.Source
            StageTimingsSeconds = [pscustomobject]$stageTimings
            Records = $records.ToArray()
            Audit = $audit.ToArray()
            ReportFiles = $reportFiles
        }
    } catch {
        $executionFailure = $_.Exception.Message
        if ($LogPath) {
            try {
                Write-HrrJsonLog -Path $LogPath -Event ([pscustomobject]@{
                    ExecutionId = $executionId
                    Timestamp = [DateTime]::UtcNow.ToString('o')
                    EventType = 'ExecutionFailure'
                    Mode = $Mode
                    Message = $_.Exception.Message
                })
            } catch {
                throw "Execution failed: $executionFailure; audit logging failed: $($_.Exception.Message)"
            }
        }
        if ($FailureNotificationScript -and -not $notificationAttempted) {
            $notificationAttempted = $true
            try {
                & $FailureNotificationScript -ExecutionSummary ([pscustomobject]@{
                    ExecutionId = $executionId
                    Mode = $Mode
                    Status = 'ExecutionFailed'
                    ErrorMessage = $executionFailure
                    ReportFiles = @()
                }) | Out-Null
            } catch {
                throw "Execution failed: $executionFailure; failure notification script failed: $($_.Exception.Message)"
            }
        }
        throw
    } finally {
        Write-Progress -Id $progressId -Activity $progressActivity -Completed
        if ($ownedContext) {
            Disconnect-HrrEnvironment -Context $connectionContext
        }
    }
}
