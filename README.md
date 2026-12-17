# Hybrid Recipient Reconciler

PowerShell module for auditing and cautiously reconciling recipients across one on-premises Exchange organization, one AD forest, and one Exchange Online tenant. The primary target is Exchange Server Subscription Edition; compatibility checks are capability-based where possible.

## Safety boundary

The module never creates an AD user, group, contact, or other security principal. `-CreateMissingOnPremObjects` is restricted to Exchange `Enable-*` cmdlets targeting one uniquely matched, already-existing AD object. It does not call `New-ADUser`, `New-ADGroup`, `New-ADObject`, `New-Mailbox`, `New-RemoteMailbox`, `New-MailContact`, or other AD-object-creating cmdlets.

If no suitable object exists, the report says which AD object type is needed and recommends manual provisioning. Automatic Exchange recipient enablement is limited to types with a dedicated supported handler and successful safety checks. Microsoft 365 groups and unknown recipient types require manual handling.

Report mode is the default and is read-only. WhatIf mode reports planned changes. Remediate mode requires both an explicit action switch and `-ConfirmRemediation`; PowerShell `ShouldProcess` confirmation and `-WhatIf` remain in effect. Test in a non-production hybrid environment before enabling writes.

## Contents

- `HybridRecipientReconciler.psd1` / `.psm1`: module manifest and loader.
- `Private/`: correlation, connection, reporting, discovery, eligibility, and remediation logic.
- `Public/`: the supported connection and reconciliation commands.
- `Invoke-HybridRecipientReconciliation.ps1`: scheduled-run entry point with process exit codes.
- `tests/Run.Tests.ps1`: offline core regression tests; no Exchange or AD connection needed.
- `docs/`: matching, scenarios, permissions, operations, limitations, and recovery.
- `Examples/`: synthetic sample CSV and HTML reports.

## Requirements and installation

- Windows PowerShell 5.1 is the syntax/runtime baseline.
- Exchange Online PowerShell V3 module (`ExchangeOnlineManagement`).
- Exchange Management Shell session or a remote Exchange PowerShell endpoint.
- The Active Directory PowerShell module is optional. When it is unavailable, the module attempts a read-only LDAP lookup using Windows Directory Services. If LDAP also fails, it can use on-premises `Get-User` and `Get-Group` for a reduced inventory, which may not see unmail-enabled contacts or all AD object types.
- Read-only report execution requires Exchange recipient read access in both environments and Exchange Online `Get-User` access for UPN and synchronization metadata. AD lookup requires read access to the configured search base.
- Remediation additionally requires appropriate on-premises Exchange RBAC to run the selected `Enable-*` / `Set-RemoteMailbox` commands against existing objects.
- Exchange Online app-only authentication requires an appropriately registered app, certificate available to the process identity, Exchange application permissions, and tenant admin consent. Managed identity requires a supported host and Exchange configuration. Do not put credentials or private keys in source files or command-line arguments.

Import from an Exchange Management Shell:

```powershell
Import-Module .\HybridRecipientReconciler.psd1
```

Or use the standalone entry point, which establishes connections when needed:

```powershell
.\Invoke-HybridRecipientReconciliation.ps1 -Tenant contoso.onmicrosoft.com `
  -AuthenticationMethod Certificate -ApplicationId '<app-id>' `
  -CertificateThumbprint '<certificate-thumbprint>' `
  -OnPremisesExchangeUri 'https://exchange.contoso.com/PowerShell/' `
  -ReportFormat Both
```

The certificate is resolved from the executing account's certificate store by Exchange Online PowerShell. Use Task Scheduler's “Run whether user is logged on or not” and grant the task identity access to the certificate private key. Managed identity is available only in supported hosting environments.

## Authentication and connections

`Connect-HybridRecipientEnvironment` supports certificate, managed identity, interactive, and device-code authentication. The module reuses an existing connected Exchange Online session and existing Exchange Management Shell cmdlets. It creates a remote session only when `-OnPremisesExchangeUri` is supplied and removes only sessions it created.

On-premises Exchange commands are selected separately from Exchange Online commands, regardless of import order. If the on-premises command is unavailable or multiple possible commands are present, inventory or remediation fails safely instead of selecting an ambiguous command. Remove conflicting sessions or modules and retry.
An on-premises discovery failure is also shown as a warning and in the `InsufficientPermissionsOrRetrievalError` report scenario; the report is incomplete and remediation is skipped.

Cloud choices are `Commercial`, `GCC`, `GCCHigh`, and `DoD`. Environment names are passed through Exchange Online PowerShell's `-ExchangeEnvironmentName`; confirm support against the installed ExchangeOnlineManagement module and tenant cloud before deployment. GCC uses the module's public environment setting; GCC High and DoD use their dedicated settings.

For a long-lived run with explicit connection lifecycle:

```powershell
$context = Connect-HybridRecipientEnvironment -Tenant contoso.onmicrosoft.com `
  -AuthenticationMethod Certificate -ApplicationId '<app-id>' `
  -CertificateThumbprint '<thumbprint>' `
  -OnPremisesExchangeUri 'https://exchange.contoso.com/PowerShell/'
try {
    Invoke-HybridRecipientReconciliation -Context $context -Mode Report `
      -OutputPath 'D:\HybridReports' -ReportFormat Both
} finally {
    Disconnect-HybridRecipientEnvironment -Context $context
}
```

## Typical runs

Read-only report (default mode):

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com `
  -ReportFormat Both -OutputPath 'D:\HybridReports' `
  -RemoteRoutingDomain contoso.mail.onmicrosoft.com
```

Eligibility and action preview:

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode WhatIf `
  -CreateMissingOnPremObjects -FixRemoteRoutingAddress `
  -RemoteRoutingDomain contoso.mail.onmicrosoft.com
```

WhatIf displays the proposed targets/attributes and does not change Exchange or AD. Use an explicit domain when tenant-domain discovery is ambiguous or when the organization uses a non-default routing domain.

Correct only on-premises remote routing addresses:

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Remediate `
  -ConfirmRemediation -FixRemoteRoutingAddress `
  -RemoteRoutingDomain contoso.mail.onmicrosoft.com
```

Create Exchange recipients only against eligible, existing AD objects:

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Remediate `
  -ConfirmRemediation -CreateMissingOnPremObjects `
  -RemoteRoutingDomain contoso.mail.onmicrosoft.com
```

Fix an Exchange GUID using the Exchange Online value as explicitly selected authority:

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Remediate `
  -ConfirmRemediation -FixExchangeGuid -RemediationAuthority ExchangeOnline
```

`OnPremises` is the default authority. The implementation never writes Exchange Online recipient attributes directly. When the selected authority cannot be applied through a supported on-premises cmdlet, it records a skip/manual-review reason. `Automatic` skips GUID conflicts that cannot be resolved confidently.

FixAll enables only the implemented operations, while retaining exclusions and all eligibility checks:

```powershell
Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode WhatIf `
  -FixAll -RemoteRoutingDomain contoso.mail.onmicrosoft.com

Invoke-HybridRecipientReconciliation -Tenant contoso.onmicrosoft.com -Mode Remediate `
  -ConfirmRemediation -FixAll -RemoteRoutingDomain contoso.mail.onmicrosoft.com
```

## Operating notes

- Set `-DomainController` and `-SearchBase` to constrain optional AD searches. They do not limit Exchange recipient discovery; there is currently no per-user subset option for a report.
- Exclusions are separate for on-premises discovery, Exchange Online discovery, comparison, reporting, remediation, and Exchange recipient creation. Type names are Exchange `RecipientType` or `RecipientTypeDetails` values.
- `-SeparateScenarioCsv` writes a master CSV and a CSV per scenario. HTML output contains a dashboard and a separate `_Recipients.html` page; keep both files together for the links to work. HTML and CSV filenames are timestamped by default.
- The recipient details page supports text, scenario, recipient type, reconciliation status, synchronization, and remediation eligibility filters. Filters can be combined; click a column heading to sort. Pagination limits the number of rendered rows, and headings stay visible while scrolling within the table. Proxy address and difference cells are compact; expand them to see complete values. Scenario links on the dashboard open the filtered details page. JavaScript is needed for filtering, sorting, and pagination; without it all rows remain visible but scenario links do not apply a filter. CSV exports are unaffected.
- **Correlated** means an identity was linked, not that its attributes match. **Matching** requires no detected discrepancies; inspect the scenario counts and `DiscrepancyType` for the reasons. Mailbox GUID checks apply to mailboxes, and remote-routing checks apply to on-premises remote mailboxes.
- **Remediation eligible** counts online-only recipients passing provisioning checks and correlated recipients with a selected, safe planned action. In Report mode no repair actions are selected; use WhatIf with the relevant action switches to assess repairs. Check `RemediationStatus`, `RemediationChecks`, and `ErrorMessage` for skips or missing prerequisites. A zero count does not mean every discrepancy can be repaired automatically.
- `Invoke-HybridRecipientReconciliation` displays stage-based progress while connecting, discovering, indexing and correlating recipients, comparing, assessing, and generating reports. Comparison shows checked, matching, and discrepant counts so far; subsequent assessment, exclusions, or retrieval errors can change final report totals. If on-premises Exchange cmdlets and an open Exchange Management Shell session are unavailable and no URI is supplied, it warns and continues with a partial report rather than stopping before Exchange Online discovery.
- JSON Lines audit events are appended to `-LogPath` with shared file access, per-path writer coordination, and bounded retries; a persistent exclusive lock or other file error is reported explicitly. `-LogLevel` accepts `Error`, `Warning`, `Information` (default), or `Verbose`. Verbose adds detailed per-object report fields. Logs do not contain credentials, tokens, certificates, or complete recipient objects.
- The result's `StageTimingsSeconds` and the `StageTimings` event in the JSON Lines log show time spent connecting, discovering Exchange recipients, looking up AD, correlating, assessing, and writing output. `ComparisonAndAssessment` is the combined duration; `Comparison`, `AssessmentPreparation` (including any fallback directory lookup and index building), `Assessment`, and `ActionExecution` break it down and should not be added to it. The event is logged at the execution summary's level. AD searches run in batches of 40 filter groups, so directory response time and the number of recipients can materially affect runtime; Exchange retrieval and logging can also be significant. For example, inspect the latest timing event with `Get-Content <log-path> | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object EventType -eq 'StageTimings' | Select-Object -Last 1 -ExpandProperty Seconds`.
- Where available, the optional AD lookup compares Exchange Online `ExternalDirectoryObjectId` with AD `msDS-ExternalDirectoryObjectId`, including the `User_<GUID>` and `Group_<GUID>` forms for compatible recipient types; a match is high-confidence and a conflict blocks automatic remediation. `OnPremADExternalDirectoryObjectId` is blank if the AD attribute is empty, AD access or read permission is unavailable, the object is outside the search scope or not found by the lookup, or the AD object cannot be uniquely associated. The module does not populate this attribute; do not copy cloud IDs into AD merely to fill the report. An empty value does not prevent correlation via other identifiers. See [Identity correlation](docs/IDENTITY-CORRELATION.md) for a read-only check.
- `-FailureNotificationScript` optionally invokes a local PowerShell script when retrieval, AD lookup, or remediation fails, and when execution terminates with an error. The script must accept an `-ExecutionSummary` object parameter; the object includes status, execution ID, errors, and report paths when available.
- Exit code from the entry point is `0` for a completed run without reported failures, `1` for an unhandled execution failure, and `2` for remediation failures, recipient retrieval errors, or unavailable AD lookup for cloud-only recipients.
- Scheduled execution should start in a controlled working directory, use absolute report/log paths, use a dedicated least-privilege account, and alert on nonzero process exit codes.

See [Identity correlation](docs/IDENTITY-CORRELATION.md), [Scenario reference](docs/SCENARIOS.md), and [Operations and recovery](docs/OPERATIONS.md).
