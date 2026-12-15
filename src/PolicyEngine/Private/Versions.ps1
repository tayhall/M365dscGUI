$script:PEPinnedVersions = $null

function Get-PEPinnedVersion
{
    # Pinned module version: Microsoft365DSC from Data\Versions.psd1; MicrosoftGraphAuthentication is not pinned here but is the version
    # the pinned Microsoft365DSC itself requires (its Dependencies\Manifest.psd1, see Get-PEDscDependencyVersion), so a DSC bump moves it too.
    [CmdletBinding()]
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)]
        [ValidateSet('Microsoft365DSC', 'MicrosoftGraphAuthentication')]
        [string]$Name
    )

    if ($Name -eq 'MicrosoftGraphAuthentication')
    {
        return Get-PEDscDependencyVersion -Name 'Microsoft.Graph.Authentication'
    }
    if ($null -eq $script:PEPinnedVersions)
    {
        $script:PEPinnedVersions = Import-PowerShellDataFile -Path (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'Data') 'Versions.psd1')
    }
    $version = [string]$script:PEPinnedVersions[$Name]
    if ([string]::IsNullOrWhiteSpace($version))
    {
        throw "No pinned version for $Name in Data\Versions.psd1."
    }
    return $version
}

function Get-PEDscDependencyVersion
{
    # The version of a module the pinned Microsoft365DSC requires, read from the Dependencies\Manifest.psd1 of its installed copy
    # (RequiredVersion). DSC's own list is the source of truth: nothing here repeats it, so a new DSC pin brings its own versions.
    # -ManifestPath reads another manifest (tests, or an install that has just saved the module).
    [CmdletBinding()]
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$ManifestPath
    )

    if (-not $ManifestPath)
    {
        $pin = Get-PEPinnedVersion -Name Microsoft365DSC
        $module = @(Get-Module -Name Microsoft365DSC -ListAvailable | Where-Object { [string]$_.Version -eq $pin }) | Select-Object -First 1
        if ($null -eq $module)
        {
            throw "Microsoft365DSC $pin (the pinned version) is not installed, so the version of $Name it requires cannot be read. Run pipelines\scripts\Install-PipelineDependencies.ps1 (or tools\Install-M365DscDependencies.ps1)."
        }
        $ManifestPath = Join-Path $module.ModuleBase 'Dependencies\Manifest.psd1'
    }
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf))
    {
        throw "Microsoft365DSC's dependency manifest was not found at $ManifestPath."
    }
    $entry = @((Import-PowerShellDataFile -LiteralPath $ManifestPath).Dependencies | Where-Object { $_.ModuleName -eq $Name }) | Select-Object -First 1
    if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string]$entry.RequiredVersion))
    {
        throw "Microsoft365DSC's dependency manifest ($ManifestPath) does not name a required version of $Name."
    }
    return [string]$entry.RequiredVersion
}
