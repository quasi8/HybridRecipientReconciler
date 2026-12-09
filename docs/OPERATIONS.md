# Operations, permissions, and recovery

## Permissions and prerequisites

1. Install ExchangeOnlineManagement V3 on the execution host and confirm that the selected cloud environment is supported by that installed version.
2. For on-premises Exchange, run in Exchange Management Shell or grant remoting access to the configured endpoint.
3. Grant read-only access for report mode to on-premises `Get-Recipient`, Exchange Online `Get-EXORecipient` and `Get-User`, and, when used, read access to the selected AD search base.
4. Grant only the Exchange RBAC roles needed for the specific `Enable-*`, `Set-RemoteMailbox`, and verification commands. Do not grant AD object creation rights for this module; it does not create AD objects.
5. For certificate app-only Exchange Online access, register the application, grant the Exchange application permission required by the tenant's admin model, upload/admin-consent the certificate public key, and make the private key readable only by the scheduled execution identity. Follow current Microsoft deployment guidance for the installed module and cloud.
6. For managed identity, use a supported Azure host and configure the identity and Exchange application access in that tenant.
7. GCC/GCCHigh/DoD availability and authentication capabilities vary by module version and tenant. Validate each environment in a controlled tenant; do not assume public-cloud endpoints apply.

The optional Active Directory module is preferred for authoritative object-class, group-scope, and scoped search results. Without it, `Get-User` and `Get-Group` provide a reduced fallback inventory; a result from that fallback should not be treated as proof that an unmail-enabled contact or every possible AD class is absent.

## Scheduled execution

Example Task Scheduler action (adjust paths, host, tenant, and authentication):

```text
Program:   C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
Arguments: -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "D:\HybridRecipientReconciler\Invoke-HybridRecipientReconciliation.ps1" -Tenant "contoso.onmicrosoft.com" -AuthenticationMethod Certificate -ApplicationId "<app-id>" -CertificateThumbprint "<thumbprint>" -OnPremisesExchangeUri "https://exchange.contoso.com/PowerShell/" -Mode Report -ReportFormat Both -OutputPath "D:\HybridReports" -LogPath "D:\HybridReports\audit.jsonl" -LogLevel Information
Start in:  D:\HybridRecipientReconciler
```

Use the Windows PowerShell 5.1 host for the stated baseline, run as a dedicated least-privilege service account, grant that account private-key access, and alert on exit codes `1` and `2`. Do not pass passwords, tokens, or private-key material in task arguments. For unattended remediation, first schedule report-only runs, review eligibility, run WhatIf, and require an independently controlled approval before using `-Mode Remediate -ConfirmRemediation`.

## Report fields and audit trail

CSV includes identity, the on-premises AD external directory object ID when available, sync, GUID, routing, correlation, proposed changes, scenario, and remediation fields. HTML provides a responsive dashboard with summary cards, navigation, scenario tables, and print styling. The JSON Lines log records execution ID, timestamp, mode, tenant/cloud/authentication method, counts, errors, and remediation before/after details. `-LogLevel` filters events (`Error`, `Warning`, `Information`, or `Verbose`); verbose adds detailed object rows. Authentication secrets and full recipient objects are not serialized into the audit log.

An optional local script can receive failure summaries through `-FailureNotificationScript`. Implement its interface as `param([object]$ExecutionSummary)`; the summary's `Status` distinguishes `CompletedWithErrors` from `ExecutionFailed`. Treat the summary and notification destination as sensitive operational data.

The log file can contain personal/business directory attributes and should be ACL-protected, retained, and disposed of under the organization's audit policy. The report directory should receive equivalent protection.

Reconciliation displays stage-based progress in interactive PowerShell hosts. If Exchange Management Shell cmdlets are unavailable but an open `Microsoft.Exchange` PSSession exists, the module imports temporary command proxies and leaves the underlying session open. If neither is available and no endpoint URI is configured, it warns and continues with an incomplete on-premises inventory so Exchange Online results can still be reported. Results from either side are not proof that a counterpart is missing when an inventory failed; remediation is skipped until both inventories succeed. JSONL appends coordinate writers and retry transient sharing violations; a persistent exclusive file lock remains an explicit logging error.

## Rollback and recovery

- Review the recorded original value before attempting rollback. The audit record is evidence, not an automatic rollback script.
- For an enabled existing AD object, reverse recipient enablement only with the applicable Exchange disable cmdlet after confirming no active mailbox/mail flow dependency. Do not delete the AD object.
- For `RemoteRoutingAddress` or `ExchangeGuid`, restore the recorded previous value with the supported `Set-RemoteMailbox` cmdlet only after validating the source of authority and current recipient state.
- Re-run report mode after each change and validate directory synchronization, mail flow, recipient type, and cloud/on-premises GUID convergence.
- Preserve Exchange/AD backups and use Microsoft's supported Exchange recovery procedures. Do not use direct AD attribute editing as a shortcut.

## Compatibility matrix (capability-based; validate in lab)

| Platform | Intended status | Notes |
|---|---|---|
| Exchange Server Subscription Edition | Primary development target | Verify installed cmdlet parameter sets and hybrid configuration. |
| Exchange Server 2019 | Compatible where cmdlets/parameters exist | Runtime capability checks fail closed if required parameters are absent. |
| Exchange Server 2016 | Compatible where supported by Microsoft's lifecycle/support policy and installed cmdlets | Older deployments may lack features or no longer be supported; validate before use. |
| Exchange Online PowerShell V3 | Required for EXO discovery and connection | Environment and auth parameter support depends on installed V3 release. |
| Active Directory PowerShell module | Optional, preferred for AD search | Provides scoped object-type/group scope validation. |
| EMS `Get-User`/`Get-Group` fallback | Reduced inventory | Cannot prove absence of all non-mail-enabled AD object types. |

## Known limitations

- The initial release supports one Exchange organization, one AD forest, and one tenant. It does not configure multi-forest or multi-organization connections.
- Identity correlation is deterministic and conservative; source-anchor properties not exposed as comparable values cannot establish a match.
- Exchange Online `UserPrincipalName` and `IsDirSynced` are obtained from the active connection's `Get-User` and merged only on unique external directory IDs. They may remain unavailable for non-user recipients or unmatched IDs; GUID repair that requires a known cloud-only state is then skipped. A failed user lookup is reported and blocks remediation.
- Automatic routing-domain discovery only accepts a unique `*.mail.onmicrosoft.com`, `.us`, `.de`, or `.cn` domain found on the cloud recipient. Configure the routing domain explicitly for alternate accepted domains or ambiguous tenants.
- Exchange Online recipient attribute writes are not implemented. Synchronized changes must be corrected on-premises or reviewed manually.
- GUID conflict resolution is intentionally conservative; `Automatic` skips uncertain conflicts. The current supported GUID repair writes the selected Exchange Online GUID to an existing on-premises remote mailbox only when `-RemediationAuthority ExchangeOnline` is selected.
- This initial implementation does not automatically repair UPN, ImmutableId/source anchor, primary SMTP, proxy addresses, AD attributes, dynamic distribution groups, Microsoft 365 groups, or unsupported recipient types.
- The default module report is not a substitute for testing cmdlet behavior against the precise Exchange build, RBAC role assignments, tenant cloud, and synchronization configuration.

## Validation checklist

1. Run `pwsh -NoProfile -File .\tests\Run.Tests.ps1` for offline core tests.
2. In a lab, import the module and verify on-premises/EXO read operations and each cloud environment connection.
3. Confirm expected counts and matching samples against independent Exchange queries.
4. Test duplicates, source-anchor conflicts, null GUIDs, and unsupported types.
5. Confirm no `New-*` directory/principal cmdlet is invoked by searching/auditing the module.
6. Preview each remediation in WhatIf and inspect the target DN and proposed attributes.
7. Test successful and failed verification paths, permission errors, and disconnection cleanup.
8. Re-run Report after approved remediation and review JSONL before/after events.
