# Blueprint.json: the approved standard. It has the shape of a parsed export (records as New-PEStateFromExport builds them), with
# tenant values written as {{Name}} tokens (BlueprintToken.ps1), so the comparison takes it as the source side. It is changed by
# pull request only. Design: docs\superpowers\specs\2026-12-24-blueprint-design.md.

function Get-PEBlueprintItemId
{
    <# .SYNOPSIS '<ResourceType>|<Key>', the name of a Blueprint item. #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [object]$Record)

    '{0}|{1}' -f $Record.ResourceType, $Record.Key
}

# The values at a dotted path of a property bag; arrays along the way are walked.
function Get-PEBlueprintPathValue
{
    param ($Value, [string[]]$Segment)

    foreach ($item in @($Value))
    {
        if ($null -eq $item) { continue }
        if ($Segment.Count -eq 0) { $item; continue }
        $next = if ($item -is [System.Collections.IDictionary]) { $item[$Segment[0]] } else { $item.PSObject.Properties[$Segment[0]].Value }
        if ($null -ne $next) { Get-PEBlueprintPathValue -Value $next -Segment @($Segment | Select-Object -Skip 1) }
    }
}

function Get-PEBlueprintNeed
{
    <#
    .SYNOPSIS
    The items a record refers to directly ('<type>|<name>'), from Data\References.psd1. Keywords (All, AllTrusted, ...) are not items.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [object]$Record)

    $keywords = 'All', 'AllTrusted', 'None', 'GuestsOrExternalUsers'
    $needs = [System.Collections.Generic.List[string]]::new()
    foreach ($reference in @(Get-PEReferenceEntry -ResourceType ([string]$Record.ResourceType)))
    {
        foreach ($value in @(Get-PEBlueprintPathValue -Value $Record.Properties -Segment ([string]$reference.Property -split '\.')))
        {
            $name = [string]$value
            if ([string]::IsNullOrWhiteSpace($name) -or $name -in $keywords) { continue }
            $need = '{0}|{1}' -f $reference.ParentType, $name
            if (-not $needs.Contains($need)) { $needs.Add($need) }
        }
    }
    $needs.ToArray()
}

function Select-PEBlueprintRecord
{
    <#
    .SYNOPSIS
    The records of an export that match -Include ('<type>|<key>' wildcards), with everything they need. Throws when a pattern matches
    nothing, a picked name is used twice, or a group or named location that a policy assigns is not in the export.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Record,
        [Parameter(Mandatory)] [string[]]$Include
    )

    $excluded = Get-PEExcludedTypeMap
    $byId = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $byName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Record)
    {
        $type = [string]$item.ResourceType
        if ($excluded.ContainsKey($type) -and -not $excluded[$type].RecordRule) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$item.Key)) { continue }
        $id = Get-PEBlueprintItemId -Record $item
        if (-not $byId.ContainsKey($id)) { $byId[$id] = [System.Collections.Generic.List[object]]::new() }
        $byId[$id].Add($item)
        $name = [string]$item.Properties['DisplayName']
        if ($name) { $byName["$type|$name"] = $id }
    }

    $queue = [System.Collections.Generic.Queue[string]]::new()
    foreach ($pattern in $Include)
    {
        $found = @($byId.get_Keys() | Where-Object { $_ -like $pattern } | Sort-Object)
        if ($found.Count -eq 0) { throw "Nothing in the export matches '$pattern'." }
        foreach ($id in $found) { $queue.Enqueue($id) }
    }

    $chosen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $result = [System.Collections.Generic.List[object]]::new()
    while ($queue.Count)
    {
        $id = $queue.Dequeue()
        if (-not $chosen.Add($id)) { continue }
        if ($byId[$id].Count -gt 1) { throw "'$id' is in the export more than once, so it cannot be told which is meant. Rename one in the tenant and export again." }
        $item = $byId[$id][0]
        $result.Add($item)
        foreach ($need in @(Get-PEBlueprintNeed -Record $item))
        {
            if ($byId.ContainsKey($need)) { $queue.Enqueue($need) }
            elseif ($byName.ContainsKey($need)) { $queue.Enqueue($byName[$need]) }
            elseif ($need -match '^(AADGroup|AADNamedLocationPolicy)\|' -and [string]$item.ResourceType -match '^(AADConditionalAccessPolicy$|Intune)')
            {
                throw "'$($item.Key)' ($($item.ResourceType)) needs '$need', which is not in the export (not exported, or the export could not read it)."
            }
        }
    }
    $result.ToArray()
}

# A record's properties as the file holds them: tenant-bound ones left out.
function ConvertTo-PEBlueprintProperty
{
    param ([object]$Record)

    $properties = $Record.Properties
    if ($properties -isnot [System.Collections.IDictionary])
    {
        $table = [ordered]@{}
        foreach ($property in $properties.PSObject.Properties) { $table[$property.Name] = $property.Value }
        $properties = $table
    }
    Remove-PEIgnoredPath -ResourceType ([string]$Record.ResourceType) -Properties $properties -TenantBound
}

function Save-PEBlueprintFile
{
    <#
    .SYNOPSIS
    Writes Blueprint.json: records sorted by type and key, LF, UTF-8 without BOM. Tenant-bound properties are left out. Overwrites.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Record,
        [string[]]$MustBeEmpty = @(),
        [Parameter(Mandatory)] [string]$SourceTenant,
        [Parameter(Mandatory)] [string]$SavedBy
    )

    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Record)
    {
        $id = Get-PEBlueprintItemId -Record $item
        if ($byId.ContainsKey($id)) { throw "'$id' is in the Blueprint twice." }
        $byId[$id] = $item
    }
    $held = @($MustBeEmpty | Where-Object { $type = $_; @($Record | Where-Object { $_.ResourceType -eq $type }).Count })
    if ($held.Count) { throw "Marked 'must be empty' but holding items: $($held -join ', ')." }

    $ids = [string[]]@($byId.get_Keys())
    # Ordinal by type, then key ('|' sorts after letters, so it is replaced by the lowest character for the order).
    $order = [string[]]@($ids | ForEach-Object { $_.Replace('|', [string][char]1) })
    [Array]::Sort($order, $ids, [System.StringComparer]::Ordinal)
    $records = @(foreach ($id in $ids)
        {
            $item = $byId[$id]
            [ordered]@{
                ResourceType = [string]$item.ResourceType
                Key          = [string]$item.Key
                Workload     = [string]$item.Workload
                TenantId     = 'blueprint.invalid'
                Properties   = (ConvertTo-PEBlueprintProperty -Record $item)
            }
        })
    $document = [ordered]@{
        Meta    = [ordered]@{
            Format        = 1
            TenantId      = 'blueprint.invalid'
            ModuleVersion = (Get-PEPinnedVersion -Name Microsoft365DSC)
            SourceTenant  = $SourceTenant
            SavedBy       = $SavedBy
            ExportedAt    = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            MustBeEmpty   = @($MustBeEmpty | Sort-Object -Unique)
        }
        Records = $records
    }
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    $json = (ConvertTo-Json -InputObject $document -Depth 20) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($Path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Read-PEBlueprintFile
{
    <#
    .SYNOPSIS
    Reads Blueprint.json as a State. A missing file is an empty Blueprint (Meta.Empty). A file that is not valid is refused.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ([Parameter(Mandatory)] [string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf))
    {
        return (New-PEState -Records @() -NotChecked @() -Meta @{ TenantId = 'blueprint.invalid'; Empty = $true; MustBeEmpty = @() })
    }
    try { $data = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -Depth 100 -DateKind String -ErrorAction Stop }
    catch { throw "$Path is not valid JSON: $(($_.Exception.Message -split "`r?`n")[0])" }
    if ($null -eq $data.Meta -or $data.Meta.Format -ne 1) { throw "$Path is not a Blueprint file (Meta.Format must be 1)." }
    $pin = Get-PEPinnedVersion -Name Microsoft365DSC
    if ([string]$data.Meta.ModuleVersion -ne $pin) { throw "$Path was saved with Microsoft365DSC $($data.Meta.ModuleVersion), but the pinned version is $pin. Save it again from a current export." }

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @($data.Records))
    {
        if (-not $record.ResourceType -or -not $record.Key -or $null -eq $record.Properties) { throw "$Path holds a record without ResourceType, Key and Properties." }
        if (-not $seen.Add((Get-PEBlueprintItemId -Record $record))) { throw "$Path holds '$(Get-PEBlueprintItemId -Record $record)' twice." }
    }
    $meta = @{}
    foreach ($property in $data.Meta.PSObject.Properties) { $meta[$property.Name] = $property.Value }
    $meta['MustBeEmpty'] = @($data.Meta.MustBeEmpty | Where-Object { $_ })
    New-PEState -Records @($data.Records) -NotChecked @() -Meta $meta
}

function Get-PEBlueprintFingerprint
{
    <#
    .SYNOPSIS
    SHA-256 (64 lowercase hex) of the file's text with LF line endings, so a checkout's line endings do not matter. With -TokenMap
    (Get-PETokenMap) the tenant's values are part of it: what is approved is the file as filled in for that tenant.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [string]$Path, [System.Collections.IDictionary]$TokenMap = @{})

    $text = [IO.File]::ReadAllText($Path) -replace "`r`n", "`n"
    $names = [string[]]@($TokenMap.get_Keys())
    [Array]::Sort($names, [System.StringComparer]::Ordinal)
    foreach ($name in $names) { $text += "`n$name=$($TokenMap[$name])" }
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
}
