# Scenario reference

Reports allow multiple scenario labels on a recipient; no single discrepancy hides others.

| Scenario | Meaning / default response |
|---|---|
| `MatchingNoDiscrepancies` | A unique compatible correlation with no detected comparison discrepancy. |
| `ExchangeGuidMismatch` | Both valid GUIDs differ; do not infer which is correct from presence alone. |
| `ExchangeGuidMissingOnPremises` / `ExchangeGuidMissingOnline` | One side of a mailbox pair has no Exchange GUID. Invalid GUID values have their own label. |
| `RemoteRoutingAddressMismatch` | On-premises remote route and cloud external email address differ. |
| `RemoteRoutingAddressMissingOnPremises` / `RemoteRoutingAddressMissingOnline` | A pair with an on-premises remote mailbox lacks the corresponding routing value. |
| `OnlyOnPremises` / `OnlyInExchangeOnline` | No unique cross-environment match was established. |
| `DuplicateOrAmbiguousMatch` | Duplicate identifier or a one-to-many/many-to-one candidate. Manual resolution is required. |
| `ExternalDirectoryObjectIdMismatch` | Strong online/on-prem identity values conflict. |
| `UserPrincipalNameMismatch` / `PrimarySmtpAddressMismatch` | Identity attributes differ; these are report-only. |
| `UnexpectedIsDirSyncedStatus` | A correlated object reports `IsDirSynced = false`; investigate source-of-authority state. |
| `RecipientTypeMismatch` | Compatible correlation exists but mailbox/group/contact/mail-user families disagree. |
| `ExcludedFromComparison` / `UnsupportedRecipientType` | The object was retained for reporting but excluded from a configured stage or has no supported comparison/provisioning handler. |
| `InsufficientPermissionsOrRetrievalError` | Recipient retrieval failed in an environment; the error is included. |
| `ManualInvestigationRequired` | Identity or attributes do not support safe automation. |

Online-only recipients receive separate provisioning classifications:

- `ExistingADAccountWithoutExchangeRecipient`
- `ExistingADAccountEligibleForExchangeRecipientProvisioning`
- `ExistingADAccountConflictingOrIncompatibleAttributes`
- `NoCorrespondingADAccountFound`
- `ManualADProvisioningRequired`
- `ExchangeRecipientCreationSuccessful`
- `ExchangeRecipientCreationFailed`

An AD lookup unavailable classification is also reported rather than falsely claiming that no object exists. Eligibility requires a unique existing object of the correct AD type, a supported recipient-specific Exchange `Enable-*` handler, required attributes, no identity conflict, and no existing Exchange recipient conflict. Groups must be confirmed universal. Mailbox creation requires a valid online Exchange GUID and an explicit or confidently discovered routing domain. No AD principal is ever created.

## Provisioning handlers

| Exchange Online recipient | Existing AD object | Exchange handler |
|---|---|---|
| User/shared/room/equipment mailbox | Existing user | `Enable-RemoteMailbox` (recipient-specific mailbox switches when supported) |
| Mail user | Existing user | `Enable-MailUser` |
| Mail contact | Existing contact | `Enable-MailContact` |
| Universal distribution/security group | Existing universal group | `Enable-DistributionGroup` |
| Microsoft 365 group, dynamic group, unknown type | Not automatically provisioned | Manual provisioning |

Actual cmdlet capabilities are checked at runtime. Unsupported parameters or Exchange-version differences cause the plan to fail closed, not to fall back to an object-creating `New-*` command.
