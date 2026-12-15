function Import-PEGraphAuthentication
{
    <#
    .SYNOPSIS
    Imports Microsoft.Graph.Authentication at the version the pinned Microsoft365DSC requires.

    .DESCRIPTION
    DSC's own dependency manifest names the version (Get-PEDscDependencyVersion), so the Graph module used for sign-in is the one DSC
    works with, and a DSC bump moves it. It is imported globally, so the calling script can use Connect-MgGraph. Other copies on the machine (an image with a newer one) are left alone, not loaded.
    #>
    [CmdletBinding()]
    param ()

    $version = Get-PEPinnedVersion -Name MicrosoftGraphAuthentication
    Import-Module Microsoft.Graph.Authentication -RequiredVersion $version -Global -WarningAction SilentlyContinue -ErrorAction Stop
}
