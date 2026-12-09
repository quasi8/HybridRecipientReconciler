# Project: Exchange Hybrid Recipient Reconciliation and Remediation Framework

## Role

Act as a senior Microsoft Exchange architect, Active Directory engineer, and advanced PowerShell developer.

Design and develop a production-grade, modular PowerShell framework for auditing, comparing, and remediating recipient inconsistencies between Exchange Server on-premises and Exchange Online.

The primary development and testing platform is Exchange Server Subscription Edition (SE). However, the script must be designed for compatibility with other supported Exchange Server versions, including Exchange 2016 and 2019, wherever technically supported.

The solution must be suitable for interactive administration and unattended scheduled execution.

## 1. Execution Architecture

Develop the solution around three distinct execution modes:

**Report Mode**
- Read-only comparison.
- No directory or Exchange modifications.
- Generate requested reports.

**WhatIf Mode**
- Perform all reconciliation and remediation eligibility checks.
- Simulate proposed changes.
- Show the exact objects and attributes that would be modified or created.
- Do not make actual changes.

**Remediate Mode**
- Execute explicitly authorized remediation operations.
- Verify changes after execution.
- Record before-and-after values.
- Log successes, failures, and skipped operations.

Report Mode must be the default.

Remediation must never occur unless explicitly authorized.

## 2. Exchange Connectivity and Authentication

The framework must support connecting to:

- On-premises Exchange Server.
- Exchange Online.
- Active Directory where required for recipient and directory operations.

### Exchange Online authentication

Support configurable authentication mechanisms suitable for interactive and unattended execution:

- Certificate-based app-only authentication.
- Managed Identity authentication where supported.
- Interactive modern authentication.
- Device code authentication where supported by the installed module and environment.

For scheduled execution, prioritize certificate-based app authentication and managed identity.

Provide parameters for:

- Application/client ID.
- Certificate thumbprint.
- Certificate object or certificate authentication configuration.
- Tenant ID or organization.
- Authentication method.
- Exchange environment.
- Credential configuration where applicable.

Do not store credentials or certificates directly in the script.

### Microsoft cloud environments

Support configurable Exchange Online environments, including:

- Commercial Microsoft 365.
- GCC.
- GCC High.
- DoD.

Use supported Exchange Online PowerShell environment settings and appropriate tenant endpoints.

Do not hardcode commercial Microsoft 365 endpoints or assume all tenants use the same remote routing domain.

### On-premises connectivity

Support:

- Running from an Exchange Management Shell.
- Connecting through an on-premises Exchange remote PowerShell session.
- Configurable Exchange server or connection URI.
- Appropriate authentication configuration.

Allow the script to reuse existing Exchange sessions where appropriate.

Include connection validation, connection failure handling, and clean disconnection.

## 3. Recipient Discovery

Discover and compare recipient objects across both environments.

The script must support reporting on all relevant recipient types, including:

- User mailboxes.
- Shared mailboxes.
- Room mailboxes.
- Equipment mailboxes.
- Remote mailboxes.
- Mail-enabled users.
- Mail-enabled contacts.
- Distribution groups.
- Mail-enabled security groups.
- Microsoft 365 groups.
- Other supported Exchange recipient types where applicable.

Provide configurable inclusion and exclusion parameters.

The default behavior should be to discover and report all supported recipient types.

Recipient type exclusions must be configurable independently for:

1. Discovery.
2. Comparison.
3. Reporting.
4. Remediation.
5. On-premises object creation.

An excluded recipient type should not automatically be excluded from reporting unless explicitly configured.

## 4. Recipient Identity Correlation

Implement a robust identity correlation engine.

Use the following preferred matching order:

1. ExternalDirectoryObjectId.
2. ImmutableId or an appropriate source anchor where available and reliably comparable.
3. Primary SMTP address.
4. UserPrincipalName.
5. Exchange GUID where appropriate.
6. Alias/mailNickname.
7. Other suitable directory identifiers.

Matching must be type-aware and account for the different properties available in Exchange Online and on-premises Exchange.

Important requirements:

- Normalize SMTP addresses and UPNs before comparison.
- Where available, retrieve Exchange Online `ExternalDirectoryObjectId` and the on-premises AD `msDS-ExternalDirectoryObjectId` attribute, normalize both values, and compare them. A verified match is a high-confidence correlation. If either value is absent, continue with the remaining matching strategies. If both values exist and conflict, flag the recipient for review and prohibit automatic remediation.
- AD attribute retrieval is optional and must not make the Active Directory PowerShell module a mandatory dependency.
- Handle null or missing properties.
- Detect duplicate identifiers.
- Identify potential one-to-many and many-to-one matches.
- Detect ambiguous matches.
- Avoid automatically matching objects solely because their display names are identical.
- Maintain a record of which matching identifier established each correlation.
- Report the matching confidence or correlation method.

Do not use a lower-priority matching attribute to override a confirmed higher-priority identity match without flagging a conflict.

## 5. Directory Synchronization Validation

For every applicable Exchange Online recipient, retrieve and report:

- IsDirSynced.
- ExternalDirectoryObjectId.
- UserPrincipalName.
- Primary SMTP address.
- Exchange GUID.
- Recipient type and recipient type details.

Use IsDirSynced to help determine the appropriate remediation location.

The framework must distinguish:

- Synchronized objects.
- Cloud-only objects.
- Objects with incomplete or unexpected synchronization metadata.
- Objects that cannot be reliably correlated.

Do not assume that every Exchange Online attribute is directly writable when IsDirSynced is true.

For synchronized objects, prefer correcting the authoritative on-premises source and allowing directory synchronization to propagate the change.

For cloud-only objects, determine the appropriate remediation path separately.

## 6. Attribute Reconciliation

Compare the following attributes where applicable:

### Identity attributes
- ExternalDirectoryObjectId.
- UserPrincipalName.
- Primary SMTP address.
- Alias.
- Distinguished Name.
- Recipient type.
- Recipient type details.

### Exchange attributes
- ExchangeGuid.
- RemoteRoutingAddress.
- TargetAddress.
- ExternalEmailAddress.
- Relevant proxy addresses.

Clearly distinguish attributes that are expected to match from attributes that are related but not necessarily identical.

### Exchange GUID validation

Identify:

- Matching Exchange GUIDs.
- Mismatched Exchange GUIDs.
- Missing Exchange GUIDs on either side.
- Invalid or unexpected GUID values.

Do not assume the correct value solely because an attribute is populated.

### Remote routing address validation

Compare the applicable on-premises RemoteRoutingAddress/targetAddress against the corresponding Exchange Online routing or external address attributes.

Identify:

- Correct routing addresses.
- Missing routing addresses.
- Incorrect routing addresses.
- Unexpected routing domains.
- Incorrect aliases in routing addresses.

## 7. Remote Routing Domain Management

Support both automatic derivation and explicit configuration of the remote routing domain.

Provide parameters such as:

- RemoteRoutingDomain.
- AutoDiscoverRemoteRoutingDomain.
- CloudEnvironment.

The expected remote routing address format is:

`alias@remoteroutingdomain`

Requirements:

- Construct the address using the recipient's alias and configured routing domain.
- Support tenant-specific remote routing domains.
- Support Commercial, GCC, GCC High, and DoD environments.
- Do not hardcode `tenant.mail.onmicrosoft.com`.
- Validate routing domain format.
- Permit different routing domains where an organization has multiple accepted or routing domains.
- Allow an explicitly supplied routing domain to override automatic discovery.

If automatic discovery cannot confidently identify the correct domain, stop remediation for that object and report the issue rather than guessing.

## 8. Reconciliation Scenarios

Each scenario must have its own identifiable classification and report section.

At minimum, implement:

1. Matching objects with no discrepancies.
2. Exchange GUID mismatch.
3. Exchange GUID missing on-premises.
4. Exchange GUID missing online.
5. Remote routing address mismatch.
6. Remote routing address missing on-premises.
7. Remote routing address missing online.
8. Objects existing only on-premises.
9. Objects existing only in Exchange Online.
10. Duplicate or ambiguous matches.
11. ExternalDirectoryObjectId mismatch.
12. UPN mismatch.
13. Unexpected IsDirSynced status.
14. Recipient type mismatch.
15. Excluded recipient types.
16. Unsupported recipient types.
17. Objects requiring manual investigation.
18. Objects with insufficient permissions or retrieval errors.

Allow an object to have multiple discrepancy classifications.

Do not force an object with multiple problems into a single scenario.

## 9. Remediation Engine

Build independent remediation functions for each operation.

The default remediation authority should be on-premises (Option A).

Provide a configurable authority parameter supporting:

- OnPremises.
- ExchangeOnline.
- Automatic.

Automatic mode should determine authority using recipient type, synchronization status, and attribute-specific rules. If authority cannot be determined confidently, skip remediation and report the reason.

### A. Create missing on-premises objects

For objects existing only in Exchange Online:

- Determine the appropriate on-premises recipient type.
- Create the corresponding remote or mail-enabled object.
- Populate the required Exchange and Active Directory attributes.
- Assign the correct primary SMTP address.
- Assign the correct alias.
- Set the remote routing address.
- Set the Exchange GUID where appropriate.
- Preserve applicable proxy addresses and recipient properties.
- Validate that no existing on-premises object would conflict with the new object.
- Verify successful creation.

Use appropriate recipient-specific Exchange cmdlets rather than a single generic creation command.

Support different creation handlers for different recipient types.

### B. Exchange GUID remediation

Provide independent controls to:

- Correct missing Exchange GUIDs.
- Correct mismatched Exchange GUIDs.
- Select the authoritative source.
- Validate the proposed GUID before changing anything.
- Record the original and proposed values.
- Verify the result.

### C. Remote routing address remediation

Provide independent controls to:

- Correct missing remote routing addresses.
- Correct incorrect remote routing addresses.
- Derive the expected value using the configured routing domain.
- Validate the alias and routing domain.
- Record original and proposed values.
- Verify the result.

### D. Other identity corrections

Do not automatically modify ExternalDirectoryObjectId, UPN, ImmutableId, or primary SMTP address by default.

Identify these discrepancies and report them.

Any future support for modifying these attributes must have dedicated remediation controls and explicit safety validation.

## 10. Remediation Parameters

Provide granular remediation switches, including:

- CreateMissingOnPremObjects.
- FixExchangeGuid.
- FixRemoteRoutingAddress.
- FixAll.

FixAll should enable all supported and explicitly authorized remediation operations.

It must not override recipient exclusions, synchronization safeguards, authority rules, or WhatIf behavior.

Individual switches must remain available when FixAll is not specified.

Implement parameter validation to prevent contradictory execution options.

For example:

- Report mode cannot perform remediation.
- WhatIf cannot make actual changes.
- Remediate mode requires explicit authorization.
- FixAll cannot silently bypass safety controls.

## 11. Reporting

Support:

- HTML.
- CSV.
- Both.

Provide configurable report paths, filenames, and timestamps.

The HTML report must contain:

- Executive summary.
- Total objects discovered in each environment.
- Total successfully correlated objects.
- Total matching objects.
- Total objects with discrepancies.
- Counts by reconciliation scenario.
- Counts by recipient type.
- Counts by synchronization status.
- Remediation eligibility.
- Remediation outcomes.

Provide separate scenario sections with filtering-friendly tables.

The CSV output should support both:

- Consolidated master CSV.
- Separate CSV files by scenario.

Include fields such as:

- DisplayName.
- Alias.
- PrimarySmtpAddress.
- UserPrincipalName.
- RecipientType.
- ExternalDirectoryObjectId.
- IsDirSynced.
- OnPremExchangeGuid.
- OnlineExchangeGuid.
- OnPremRemoteRoutingAddress.
- OnlineExternalEmailAddress.
- MatchMethod.
- ReconciliationStatus.
- DiscrepancyType.
- RemediationEligible.
- RemediationAction.
- RemediationStatus.
- ErrorMessage.

Include timestamps and execution metadata.

## 12. Logging and Auditing

Implement structured logging.

Record:

- Script execution ID.
- Execution date and time.
- Execution mode.
- Connected environments.
- Authentication method, without exposing secrets.
- Objects discovered.
- Objects compared.
- Discrepancies identified.
- Remediation attempts.
- Original and resulting attribute values.
- Errors and warnings.
- Final execution summary.

Support configurable log levels and log locations.

Never record passwords, access tokens, private keys, or other secrets.

## 13. PowerShell Engineering Standards

Use:

- Windows PowerShell 5.1 compatibility as the baseline unless a feature requires a newer version.
- Exchange Management Shell cmdlets where appropriate.
- Exchange Online PowerShell V3 module.
- Supported Active Directory cmdlets where required.
- Modular functions.
- Parameter validation.
- Comment-based help.
- Advanced functions.
- Consistent naming conventions.
- Structured error handling.
- Efficient bulk retrieval.
- Minimal unnecessary Exchange and AD queries.

Account for differences between Exchange versions and available cmdlet parameters.

Use capability detection instead of assuming every Exchange version exposes identical functionality.

## 14. Scheduled Execution

Design the script for unattended execution through Windows Task Scheduler or another supported automation platform.

Support:

- Certificate-based authentication.
- Managed Identity where supported.
- Noninteractive connection establishment.
- Configurable execution accounts.
- Configurable report and log directories.
- Meaningful process exit codes.
- Failure notifications through an extensible notification mechanism.

The script should be able to execute independently without requiring an administrator to establish Exchange sessions manually.

## 15. Deliverables

Produce:

1. Complete production-ready PowerShell script.
2. Modular function documentation.
3. Detailed explanation of identity correlation.
4. Detailed explanation of reconciliation scenarios.
5. Authentication and connection setup instructions.
6. Required permissions and prerequisites.
7. Example scheduled execution configuration.
8. Example reporting commands.
9. Example WhatIf commands.
10. Example individual remediation commands.
11. Example FixAll execution.
12. Sample HTML and CSV reports.
13. Testing and validation procedures.
14. Rollback and recovery recommendations.
15. Known limitations and Exchange version compatibility matrix.

## 16. Development Approach

Develop the framework in logical stages.

First establish the architecture, connection handling, recipient discovery, and identity correlation.

Next implement comparison and reporting.

Then implement remediation functions individually.

Finally integrate FixAll, logging, unattended execution, and comprehensive error handling.

Do not sacrifice data integrity for automation.

The final solution must be safe, auditable, repeatable, configurable, and suitable for enterprise Exchange hybrid environments.

## 17. Version 4 Architecture Decisions

These decisions refine and take precedence over conflicting Version 3 behavior. Requirements from Sections 1–16 that do not conflict remain in effect.

### Active Directory and on-premises object creation

- Active Directory PowerShell module support is optional. Exchange Management Shell cmdlets remain the primary mechanism for recipient discovery, attribute retrieval, and recipient management.
- The framework must never automatically create an AD user, group, contact, or other AD security principal.
- For an Exchange Online-only recipient, search for a corresponding existing AD object. If a suitable object exists, enable/configure that same object as the corresponding Exchange recipient using a supported Exchange cmdlet. If no suitable object exists, report manual AD provisioning; do not create an account.
- `-CreateMissingOnPremObjects` may operate only on a suitable, uniquely identified, existing AD object. It must never invoke an AD principal creation path.
- Report separate classifications for: existing AD account without an Exchange recipient; existing AD account eligible for Exchange recipient provisioning; existing AD account with conflicting/incompatible attributes; no corresponding AD account found; manual AD provisioning required; Exchange recipient creation successful; and Exchange recipient creation failed.

### Initial topology and modularity

- Initial deployment targets one on-premises Exchange organization, one AD forest, and one Exchange Online tenant. Exchange Server Subscription Edition is the primary development platform; other supported Exchange versions are supported where their cmdlets/capabilities permit.
- Configure the on-premises Exchange endpoint, AD domain controller, optional AD search base, Exchange Online tenant, and Microsoft cloud environment.
- Do not add multi-forest or multi-organization connection complexity in the first release. Keep module boundaries sufficiently modular for future expansion without redesigning reconciliation.
- Support Commercial, GCC, GCC High, and DoD, subject to the installed Exchange Online PowerShell module's supported environment/authentication capabilities.

### Remediation eligibility

Before creating an on-premises Exchange recipient, verify: correct EXO-to-existing-AD correlation; suitable existing AD object; supported and non-excluded recipient type; required attributes; no duplicate/conflicting objects; valid Exchange GUID and routing address where applicable; and explicit authorization. A missing AD object is always skipped and reported for manual provisioning.

The plan must identify each failed eligibility check and explain why automatic remediation is unavailable. `FixAll` cannot override those checks, exclusions, source-of-authority safeguards, or WhatIf behavior.

### External Directory Object ID correlation

When available, compare the normalized Exchange Online `ExternalDirectoryObjectId` with the on-premises AD `msDS-ExternalDirectoryObjectId` value. A verified equality is a high-confidence identity correlation. Missing values do not stop the remaining matching strategies; conflicting values require review and block all automatic remediation. Retrieving the AD attribute must remain optional and must not require the Active Directory PowerShell module.

### Implementation consequences

- Exchange `Enable-*` cmdlets may enable a recipient on a matched existing AD object. `New-*` cmdlets that create AD-backed users/groups/contacts are prohibited for this purpose.
- Exchange/AD capability detection and object-class/type validation are required. Ambiguous identities, conflicting attributes, unavailable AD lookup, unsupported types, and unknown routing domains fail closed.
- The initial release is single-organization/single-forest/single-tenant while keeping the reconciliation engine independent of connection implementation.

