# Identity correlation

The reconciliation engine normalizes SMTP addresses, UPNs, aliases, immutable IDs, and GUIDs to lowercase strings. Null and empty values are ignored; an all-zero Exchange GUID is treated as missing, and malformed GUIDs are reported rather than silently coerced.

For each Exchange Online recipient, candidates must have a compatible recipient family. The engine considers identifiers in this order:

1. `ExternalDirectoryObjectId`
2. `ImmutableId` / source anchor when exposed on both sides
3. Primary SMTP address
4. UPN
5. Exchange GUID
6. Alias

The first identifier with a unique compatible candidate establishes the correlation, and the method/confidence are retained on the report row. A duplicate value at the selected priority is ambiguous. A difference in populated `ExternalDirectoryObjectId` or immutable/source-anchor values blocks a lower-priority match and is reported as an identity conflict. Display names are never matching keys. Reusing an on-premises candidate for multiple cloud recipients marks the later match as many-to-one ambiguity.

Families currently recognized are mailbox, group, mail contact, and mail user. Exchange mailbox variants (user/shared/room/equipment and remote mailbox variants) are compatible within the mailbox family. Unknown recipient types are reported and not confidently correlated.

Correlation is not an assertion that all attributes should be identical. In particular, remote routing addresses, external email addresses, and source-anchor values have their own comparison rules. A correlation method is evidence for review, not authorization to modify identity attributes.

# Directory sync

`IsDirSynced` is reported as provided by Exchange Online. A matched on-premises object with `IsDirSynced = false` is marked unexpected for investigation. Missing synchronization metadata is preserved as unknown, not treated as false. Synchronized properties are not written directly in Exchange Online by this implementation.
