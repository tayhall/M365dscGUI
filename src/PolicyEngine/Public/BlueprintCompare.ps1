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

function Get-PEBlueprintUnnamedType
{
    <#
    .SYNOPSIS
    Types with a Blueprint item whose NAME the tenant cannot fill in (@{ <type> = <reason> }). Which of the tenant's objects stands for
    it cannot be known, so nothing of such a type may be removed.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param ([AllowNull()] [AllowEmptyCollection()] [object[]]$Unresolved = @())

    $types = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Unresolved | Where-Object { $null -ne $_ -and [string]$_.Key -match '\{\{' }))
    {
        $types[[string]$item.ResourceType] = "the Blueprint item '$($item.Key)' cannot be named here (no value for {{$($item.Token)}}), so this may be it"
    }
    $types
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

function Get-PEBlueprintEmptyType
{
    <#
    .SYNOPSIS
    The types with nothing to tick that can still be marked 'must be empty': security types the export read, and types the file marks.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory)] [object]$Blueprint,
        [AllowNull()] [AllowEmptyCollection()] [string[]]$ReadType = @(),
        [AllowNull()] [AllowEmptyCollection()] [object[]]$Candidate = @()
    )

    $listed = @($Candidate | ForEach-Object { [string]$_.ResourceType })
    $types = @($ReadType | Where-Object { $_ -and (Test-PEBlueprintExclusive -ResourceType $_) }) + @($Blueprint.Meta.MustBeEmpty)
    foreach ($type in @($types | Where-Object { $_ -and $_ -notin $listed } | Sort-Object -Unique))
    {
        [pscustomobject]@{ ResourceType = [string]$type; Workload = (Get-PEWorkload -ResourceType ([string]$type)) }
    }
}

function Get-PEBlueprintCandidate
{
    <#
    .SYNOPSIS
    What can be picked for the Blueprint: the items the file holds and those of the tenant's export, tenant values written as tokens.
    .DESCRIPTION
    Left out: excluded types, Microsoft's built-in roles and what the noise rules suppress (unless the file holds them). Each result is
    @{ Id; ResourceType; Key; Workload; InBlueprint; Changed; Blocked; Needs; BlueprintNeeds; Missing; Record; TargetRecord }:
    Record is the file's, TargetRecord the tenant's (either may be $null), Blocked a name the tenant uses twice, Needs and
    BlueprintNeeds the ids the tenant's or the file's version refers to, Missing what it refers to that is in neither.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        # Read-PEBlueprintFile (tokens not filled in).
        [Parameter(Mandatory)] [object]$Blueprint,
        # New-PEStateFromExport of the tenant.
        [Parameter(Mandatory)] [object]$Target,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Map
    )

    $tokenised = @(foreach ($record in @($Target.Records))
        {
            $copy = ConvertTo-PEToken -Record $record -Map $Map
            $copy.Properties = ConvertTo-PEBlueprintProperty -Record $copy
            $copy
        })
    $findings = @(Compare-PEState -Blueprint $Blueprint -Target (New-PEState -Records $tokenised -NotChecked @($Target.NotChecked) -Meta $Target.Meta) -WarningAction SilentlyContinue)
    $changed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $suppressed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($finding in $findings)
    {
        $id = "$($finding.ResourceType)|$($finding.Key)"
        if ($finding.Kind -eq 'Changed') { [void]$changed.Add($id) }
        if ($finding.State -eq 'Suppressed') { [void]$suppressed.Add($id) }
    }

    $held = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @($Blueprint.Records)) { $held[(Get-PEBlueprintItemId -Record $record)] = $record }
    $mine = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @((Select-PEComparedRecord -Records $tokenised -Excluded (Get-PEExcludedTypeMap)).Kept))
    {
        if ([string]::IsNullOrWhiteSpace([string]$record.Key)) { continue }
        $id = Get-PEBlueprintItemId -Record $record
        if (-not $held.ContainsKey($id))
        {
            if ($suppressed.Contains($id)) { continue }
            if ($record.ResourceType -eq 'AADRoleDefinition' -and [string]$record.Properties['IsBuiltIn'] -eq 'True') { continue }
        }
        if (-not $mine.ContainsKey($id)) { $mine[$id] = [System.Collections.Generic.List[object]]::new() }
        $mine[$id].Add($record)
    }

    $ids = [System.Collections.Generic.HashSet[string]]::new([string[]]@($held.get_Keys()), [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $mine.get_Keys()) { [void]$ids.Add($id) }
    $byName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $ids)
    {
        $record = if ($mine.ContainsKey($id)) { $mine[$id][0] } else { $held[$id] }
        $name = [string]$record.Properties.DisplayName
        if ($name) { $byName["$($record.ResourceType)|$name"] = $id }
    }
    $resolve = {
        param ($record)
        $needs = @(); $missing = @()
        if ($null -ne $record)
        {
            foreach ($need in @(Get-PEBlueprintNeed -Record $record))
            {
                if ($ids.Contains($need)) { $needs += $need }
                elseif ($byName.ContainsKey($need)) { $needs += $byName[$need] }
                elseif ($need -match '^(AADGroup|AADNamedLocationPolicy)\|' -and [string]$record.ResourceType -match '^(AADConditionalAccessPolicy$|Intune)') { $missing += $need }
            }
        }
        @{ Needs = [string[]]$needs; Missing = [string[]]$missing }
    }

    foreach ($id in @($ids | Sort-Object))
    {
        $record = if ($held.ContainsKey($id)) { $held[$id] } else { $null }
        $tenant = if ($mine.ContainsKey($id)) { $mine[$id][0] } else { $null }
        $either = if ($tenant) { $tenant } else { $record }
        $needs = & $resolve $either
        [pscustomobject]@{
            Id             = $id
            ResourceType   = [string]$either.ResourceType
            Key            = [string]$either.Key
            Workload       = (Get-PEWorkload -ResourceType ([string]$either.ResourceType))
            InBlueprint    = $null -ne $record
            Changed        = $changed.Contains($id)
            Blocked        = $mine.ContainsKey($id) -and $mine[$id].Count -gt 1
            Needs          = $needs.Needs
            BlueprintNeeds = (& $resolve $record).Needs
            Missing        = $needs.Missing
            Record         = $record
            TargetRecord   = $tenant
        }
    }
}
