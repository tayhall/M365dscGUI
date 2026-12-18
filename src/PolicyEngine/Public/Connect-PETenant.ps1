function Connect-PETenant
{
    <#
    .SYNOPSIS
    Registers a tenant: its Reader app (and Writer app) as created with Microsoft365DSC's own commands (see
    Get-PETenantSetupScript), so checks and reverts can run against it.

    .DESCRIPTION
    Writes the application ids, tenant id and certificate thumbprints to ~\.m365dsc-policy\<slug>\M365DSC-Policy-<Role>.json
    (the private keys stay in the certificate store), adds the tenant to the registry as a Replica and, unless
    -SkipVerify, signs in with the Reader app to prove the registration works. A Writer app is optional: without it the
    tenant can be checked but not brought into line. The slug 'master' is the tenant the blueprint is taken from.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [ValidatePattern('(?-i)\A[a-z0-9][a-z0-9-]{0,39}\z')]
        [string]$Slug,

        [Parameter(Mandatory)]
        [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z')]
        [string]$TenantId,

        [string]$DisplayName,

        [Parameter(Mandatory)]
        [ValidatePattern('\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')]
        [string]$ReaderApplicationId,

        [Parameter(Mandatory)]
        [ValidatePattern('\A[0-9A-Fa-f]{40}\z')]
        [string]$ReaderThumbprint,

        [ValidatePattern('\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')]
        [string]$WriterApplicationId,

        [ValidatePattern('\A[0-9A-Fa-f]{40}\z')]
        [string]$WriterThumbprint,

        [switch]$SkipVerify,

        [string]$DataRoot
    )

    if ([bool]$WriterApplicationId -ne [bool]$WriterThumbprint)
    {
        throw 'Give both -WriterApplicationId and -WriterThumbprint, or neither.'
    }
    $apps = [ordered]@{ Reader = @($ReaderApplicationId, $ReaderThumbprint) }
    if ($WriterApplicationId) { $apps['Writer'] = @($WriterApplicationId, $WriterThumbprint) }

    $missing = @($apps.Values | ForEach-Object { $_[1] } | Where-Object { -not (Test-Path -LiteralPath "Cert:\CurrentUser\My\$_") })
    if ($missing.Count -gt 0)
    {
        throw "No certificate with thumbprint $($missing -join ', ') in Cert:\CurrentUser\My. The certificate DSC created must be on this machine (export it from the other one with its private key and import it)."
    }
    if (-not $SkipVerify)
    {
        Test-PETenantAppConnection -ApplicationId $ReaderApplicationId -TenantId $TenantId -Thumbprint $ReaderThumbprint
    }

    foreach ($role in $apps.Keys)
    {
        $path = Get-PEAppInfoPath -Role $role -Tenant $Slug
        New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
        Write-PEJson -Path $path -InputObject ([ordered]@{
                Role          = $role
                Name          = "M365DSC-Policy-$Slug-$role"
                TenantId      = $TenantId
                ApplicationId = $apps[$role][0]
                Thumbprint    = $apps[$role][1].ToUpperInvariant()
            })
    }
    Set-PETenant -Slug $Slug -DisplayName $(if ($DisplayName) { $DisplayName } else { $TenantId }) -TenantId $TenantId -DataRoot $DataRoot
}
