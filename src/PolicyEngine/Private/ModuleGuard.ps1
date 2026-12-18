function Get-PEBlueprintModulePath
{
    # blueprints\<name>\module.json: the Microsoft365DSC version the blueprint was built with. Kept next to the immutable
    # version files, not inside them, so it can be re-stamped after a deliberate re-baseline.
    [CmdletBinding()]
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$DataRoot
    )

    return Join-Path (Get-PEBlueprintDirectory -Name $Name -DataRoot $DataRoot) 'module.json'
}

