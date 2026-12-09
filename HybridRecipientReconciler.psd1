@{
    RootModule        = 'HybridRecipientReconciler.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '18c43f30-7ad3-4f4f-98dc-8b7bda93e55e'
    Author            = 'Hybrid Recipient Reconciler contributors'
    CompanyName       = 'Community'
    Copyright         = '(c) Hybrid Recipient Reconciler contributors'
    Description       = 'Audits and safely reconciles recipients across one on-premises Exchange organization and one Exchange Online tenant.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @(
        'Connect-HybridRecipientEnvironment',
        'Disconnect-HybridRecipientEnvironment',
        'Invoke-HybridRecipientReconciliation'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{
        PSData = @{
            Tags         = @('Exchange', 'Hybrid', 'ActiveDirectory', 'Recipient', 'Reconciliation')
            LicenseUri   = ''
            ProjectUri   = ''
            ReleaseNotes = 'Initial single-organization, single-forest implementation with existing-AD-object-only Exchange recipient enablement.'
        }
    }
}
