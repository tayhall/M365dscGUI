# Helpers for Get-PEDriftReportData (presentation of the engine's findings; no comparison happens here).

function Get-PEReportPropertyMap
{
    # The properties of a record as an ordered name -> value map (the record holds a dictionary or an object); empty for no record.
    param ([object]$Record)

    $map = [ordered]@{}
    if ($null -eq $Record -or $null -eq $Record.Properties) { return $map }
    $properties = $Record.Properties
    if ($properties -is [System.Collections.IDictionary])
    {
        foreach ($key in $properties.Keys) { $map[[string]$key] = $properties[$key] }
    }
    else
    {
        foreach ($member in $properties.PSObject.Properties) { $map[$member.Name] = $member.Value }
    }
    $map
}

function Get-PEReportPropertyRow
{
    # Every property of the record(s) behind one resource, as @{ Property; Source; Target; State } with display strings ($null where that side has
    # no such property). State: different | excluded | same | ignored (both sides have it, the values look different, the engine does not compare
    # it) | only-source | only-target. -Different / -Excluded are the property-name sets of Get-PEReportPropertyName; -Display formats a value.
    param ([object]$SourceRecord, [object]$TargetRecord, [object]$Different, [object]$Excluded, [scriptblock]$Display)

    $sourceMap = Get-PEReportPropertyMap -Record $SourceRecord
    $targetMap = Get-PEReportPropertyMap -Record $TargetRecord
    if ($sourceMap.Count -eq 0 -and $targetMap.Count -eq 0) { return @() }
    $names = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($name in @($sourceMap.Keys) + @($targetMap.Keys)) { if ($seen.Add($name)) { $names.Add($name) } }
    @(foreach ($name in $names)
        {
            $hasSource = $sourceMap.Contains($name)
            $hasTarget = $targetMap.Contains($name)
            $sourceText = if ($hasSource) { & $Display $sourceMap[$name] } else { $null }
            $targetText = if ($hasTarget) { & $Display $targetMap[$name] } else { $null }
            $state = if (-not $hasTarget) { 'only-source' }
            elseif (-not $hasSource) { 'only-target' }
            elseif ($Different.Contains($name)) { 'different' }
            elseif ($Excluded.Contains($name)) { 'excluded' }
            elseif ($sourceText -ceq $targetText) { 'same' }
            else { 'ignored' }
            [pscustomobject][ordered]@{ Property = $name; Source = $sourceText; Target = $targetText; State = $state }
        })
}

function Get-PEReportPropertyName
{
    # The property names of a list of differences (case-insensitive set).
    param ([object[]]$Difference)

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in @($Difference | Where-Object { $null -ne $_ })) { [void]$set.Add([string]$d.Property) }
    , $set
}

function Test-PEReportBuiltIn
{
    # Whether an identical resource is one every tenant has (Data\DriftReportGroups.psd1, BuiltInTypes), so the report counts it apart from the
    # ones that are yours. A custom role (AADRoleDefinition with IsBuiltIn = False) is yours.
    param ([string]$ResourceType, [object]$Record, [string[]]$BuiltInType)

    if ($BuiltInType -notcontains $ResourceType) { return $false }
    if ($ResourceType -eq 'AADRoleDefinition')
    {
        $map = Get-PEReportPropertyMap -Record $Record
        if ($map.Contains('IsBuiltIn') -and [string]$map['IsBuiltIn'] -eq 'False') { return $false }
    }
    $true
}