# Identity correlation

The reconciliation engine normalizes SMTP addresses, UPNs, aliases, immutable IDs, and GUIDs to lowercase strings. Null and empty values are ignored; an all-zero Exchange GUID is treated as missing, and malformed GUIDs are reported rather than silently coerced.

For each Exchange Online recipient, candidates must have a compatible recipient family. The engine considers identifiers in this order:

1. `ExternalDirectoryObjectId`
2. On-premises AD `msDS-ExternalDirectoryObjectId`
3. `ImmutableId` / source anchor when exposed on both sides
4. Primary SMTP address
5. UPN
6. Exchange GUID
7. Alias

When the optional AD lookup is available, the normalized Exchange Online `ExternalDirectoryObjectId` is compared with the AD `msDS-ExternalDirectoryObjectId`. A unique equality is a high-confidence correlation, including when the Exchange recipient's own property is unavailable. For a valid, nonzero GUID, the lookup also recognizes `User_<GUID>` for mailbox/mail-user recipients and `Group_<GUID>` for groups, as described for [Microsoft Entra provisioning to AD](https://learn.microsoft.com/en-us/entra/identity/hybrid/cloud-sync/how-provisioning-to-active-directory-works#how-matching-works). Prefixes of the wrong type, unrecognized prefixes, and prefixes on malformed IDs are not stripped for matching; different GUIDs remain conflicts. Reports display the GUID without a recognized prefix, while internal records retain the AD value for conflict checks. Malformed or unrecognized values remain visible unchanged. If either value is absent, the remaining matching strategies continue. A populated mismatch blocks lower-priority correlation and automatic remediation, and is reported for review. Correlation-time AD lookup uses the Active Directory PowerShell module when available, or read-only Windows Directory Services LDAP otherwise; the reduced Exchange directory fallback is used only for online-only provisioning assessment.

The report's `OnPremADExternalDirectoryObjectId` is read from the AD attribute; it is not an alias for the cloud ID or source anchor. A high-confidence `ExternalDirectoryObjectId` match uses the Exchange recipient properties and does not by itself prove the AD attribute was retrieved. Correlation-time AD lookup searches by cloud identifiers, addresses, and on-premises recipient distinguished names, constrained by `-SearchBase` and `-DomainController` if supplied. LDAP fallback uses the current Windows identity and, absent an explicit search base, the selected domain controller's default naming context. A blank can mean the attribute is unpopulated, the lookup was unavailable or failed, the object was not returned by the search, or the object could not be uniquely associated. Check warnings and the returned `DirectoryLookupAvailable` and `DirectoryLookupSource` as well as the attribute itself. For a known object, an AD administrator can check it read-only:

```powershell
Get-ADObject -Identity '<distinguished-name>' -Properties msDS-ExternalDirectoryObjectId |
    Select-Object DistinguishedName, msDS-ExternalDirectoryObjectId
```

The module does not populate or repair this AD attribute. Its absence alone is not proof of a sync failure and does not prevent lower-priority correlation; investigate the organization's directory synchronization configuration rather than manually copying IDs into AD.

The first identifier with a unique compatible candidate establishes the correlation, and the method/confidence are retained on the report row. A duplicate value at the selected priority is ambiguous. A difference in populated `ExternalDirectoryObjectId` or immutable/source-anchor values blocks a lower-priority match and is reported as an identity conflict. Display names are never matching keys. For many-to-one detection, on-premises distinguished names are used when available; otherwise a nonempty Exchange identity is required. An object without a stable identity is treated as ambiguous. Reusing an on-premises candidate for multiple cloud recipients marks the matches as many-to-one ambiguity.

Families currently recognized are mailbox, group, mail contact, and mail user. Exchange mailbox variants (user/shared/room/equipment and remote mailbox variants) are compatible within the mailbox family. Unknown recipient types are reported and not confidently correlated.

Correlation is not an assertion that all attributes should be identical. In particular, remote routing addresses, external email addresses, and source-anchor values have their own comparison rules. A correlation method is evidence for review, not authorization to modify identity attributes.

# Directory sync

The inventory retrieves Exchange Online `UserPrincipalName` and `IsDirSynced` from the active Exchange Online connection's `Get-User`, joining users to recipients only by a unique `ExternalDirectoryObjectId` on both sides. These properties are not requested from `Get-EXORecipient`, which can reject them. Objects without a unique matching user retain any returned values; otherwise UPN is unavailable and synchronization state is unknown, not false. A failed user lookup is reported as an Exchange Online retrieval error and blocks remediation. GUID repair requiring a known cloud-only synchronization state is skipped when it is unknown. A matched on-premises object with `IsDirSynced = false` is marked unexpected for investigation. Synchronized properties are not written directly in Exchange Online by this implementation.
