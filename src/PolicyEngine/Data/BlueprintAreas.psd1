@{
    # Blueprint comparison. Exclusive (security) areas: a type matching one of these patterns, of which the Blueprint holds at least one
    # item, is drift when a tenant has an item the Blueprint does not. Every other type is only checked for the items the Blueprint lists;
    # extras are shown for information. A type named in the file's Meta.MustBeEmpty is drift for any item.
    # AADRoleSetting and AADRoleManagementPolicyRule are not here: every role already has them, so there is no extra, and a changed one is drift.
    Exclusive = @(
        'AADConditionalAccessPolicy'
        'AADNamedLocationPolicy'
        'AADAuthenticationMethodPolicy*'
        'AADAuthenticationStrengthPolicy'
        'AADAuthorizationPolicy'
        'AADCrossTenantAccessPolicy*'
        'AADRoleDefinition'
        'EXOTransportRule'
        'EXOHosted*'
        'EXOAntiPhishPolicy'
        'EXOMalwareFilterPolicy'
        'EXOSafeLinksPolicy'
        'EXOSafeAttachmentPolicy'
        'EXOAntiPhishRule'
        'EXOMalwareFilterRule'
        'EXOSafeLinksRule'
        'EXOSafeAttachmentRule'
        'AADPermissionGrantPolicy'
        'IntuneWifi*'
        'IntuneVPN*'
        'IntuneTrusted*'
        'IntuneDeviceFeatures*'
        'IntuneEndpointDetection*'
        'IntuneExploitProtection*'
        'IntuneDeviceCompliance*'
        'IntuneDeviceConfiguration*'
        'IntuneSettingCatalog*'
        'IntuneAppProtection*'
        'IntuneDeviceEnrollment*'
        'IntuneWindowsAutopilot*'
        'IntuneAntivirus*'
        'IntuneFirewall*'
        'IntuneDiskEncryption*'
        'IntuneAttackSurfaceReduction*'
        'IntuneAccountProtection*'
        'IntuneSecurityBaseline*'
    )
}
