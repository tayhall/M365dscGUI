# The Blueprint as the source side of a comparison, and how compliant a tenant is with it.

function Get-PEBlueprintState
{
    <#
    .SYNOPSIS
    Blueprint.json as the source State for one tenant: tokens filled in. Items with a token the tenant has no value for are left out
    of the State and listed in Unresolved @{ ResourceType; Key; Token }.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Map
    )

    $file = Read-PEBlueprintFile -Path $Path
    $records = [System.Collections.Generic.List[object]]::new()
    $unresolved = [System.Collections.Generic.List[object]]::new()
    foreach ($record in @($file.Records))
    {
        $expanded = Expand-PEToken -Record $record -Map $Map
        if (@($expanded.Unresolved).Count) { $unresolved.Add([pscustomobject]@{ ResourceType = [string]$record.ResourceType; Key = [string]$expanded.Record.Key; Token = (@($expanded.Unresolved) -join ', ') }) }
        else { $records.Add($expanded.Record) }
    }
    [pscustomobject]@{ State = (New-PEState -Records $records.ToArray() -NotChecked @() -Meta $file.Meta); Unresolved = $unresolved.ToArray() }
}

function Test-PEBlueprintExclusive
{
    <# .SYNOPSIS Whether a resource type is in an exclusive area (Data\BlueprintAreas.psd1). #>
    [CmdletBinding()]
    [OutputType([bool])]
    param ([Parameter(Mandatory)] [string]$ResourceType)

    if ($null -eq $script:PEBlueprintExclusive)
    {
        $script:PEBlueprintExclusive = @((Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\Data\BlueprintAreas.psd1')).Exclusive)
    }
    foreach ($pattern in $script:PEBlueprintExclusive) { if ($ResourceType -like $pattern) { return $true } }
    $false
}
