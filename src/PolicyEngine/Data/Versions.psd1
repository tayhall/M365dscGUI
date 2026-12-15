@{
    # Single source for the pinned Microsoft365DSC version. Read by the module (Get-PEPinnedVersion) and directly, as a plain
    # data file, by tools\Export-M365DscTenant.ps1. Always import it by explicit version: an older Microsoft365DSC 1.x is
    # installed system-wide.
    # Nothing else is pinned here: the other modules (Microsoft.Graph.Authentication, the Az modules) are the versions this DSC
    # requires, read from its Dependencies\Manifest.psd1 (Get-PEDscDependencyVersion), so a bump of this line moves them too.
    Microsoft365DSC = '2.26.1104.1'
}