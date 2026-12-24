function Get-PEDriftReportData
{
    <#
    .SYNOPSIS
    Turns the findings of Invoke-PEExportComparison into the plain data the HTML drift report shows.

    .DESCRIPTION
    Returns [pscustomobject]@{ Meta; Totals; Types; Items; Identical }. An item is one open finding:
      Id            '<Action>|<ResourceType>|<Key>' for an actionable finding, '<Kind>|<ResourceType>|<Key>' for any other
      Action        Create (Missing in Dev), Update (Changed), Remove (only in Dev), or $null for every other kind
      Approvable    true only when New-PERectifyPlan accepts the finding (the engine's own rules), and, for a Remove, the
                    blueprint (PreProd) manages the type and the finding has no hint
      NotCompared   true for a finding that says something was not compared at all (Excluded, NotChecked, NotAvailable): information, not drift
      Reason        why it cannot be approved (the engine's message, one line), empty when it can
      Differences   @{ Property; Dev; PreProd } with display strings, cut at -MaxValueLength
      Props         every property of the record(s) behind the finding, for the single-resource view: @{ Property; Source; Target; State }
                    with display strings ($null where that side has no such property) and State different | excluded | same | ignored |
                    only-source | only-target ('ignored': both sides have it, the values look different, the engine does not compare it)
    Types is the record count of each resource type on both sides and how many of its resources are identical (@{ ResourceType; Workload; Source; Target; Identical; IdenticalBuiltIn }: Identical are yours, IdenticalBuiltIn the ones every tenant has, see Data\DriftReportGroups.psd1) for the totals, and
    Meta.WorkloadOrder the engine's workload order.
    Identical lists the resources that match (@{ Id; ResourceType; Key; Workload; Props }, the same Props as an item): the compared PreProd records with no
    open finding. Totals counts resources: Matching = Identical, Missing / Different / OnlyTarget / Other (an Ambiguous or PossibleRename item) are the drift
    items by kind and Total is their sum with Matching, so the numbers add up. Totals.Create/Update/Remove count the approvable items; Totals.CannotApprove
    counts the drift items (of any kind) that cannot be approved; Totals.NotCompared counts the NotCompared items, which are not in Total.
    No comparison happens here: the findings are the engine's.

    Cost: every New-PERectifyPlan call indexes all records of the source and the blueprint, so asking once per finding would take
    minutes on a large export. The findings of one action are asked together, and a refused group is split in halves until the
    refused item is alone (as New-PEOfflineConfig does), so with few refusals it is a handful of calls.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory)]
        [object]$Comparison,

        [Parameter(Mandatory)]
        [string]$Tenant,

        # The tenant slug of the source export (the reference), written into the approved list beside Tenant (the target).
        [ValidatePattern('\A[a-z0-9][a-z0-9-]{0,39}\z')]
        [string]$SourceTenant = 'preprod',

        # @{ Run; ExportedAt; Fingerprint } of the PreProd (source) and Dev (target) exports, as New-PEApprovedList takes them.
        [Parameter(Mandatory)]
        [hashtable]$Source,

        [Parameter(Mandatory)]
        [hashtable]$Target,

        # Plain-text names of the two sides, shown in the page (the tenants behind PreProd and Dev in a pipeline).
        [ValidatePattern('\A[\w .()-]{1,40}\z')]
        [string]$SourceLabel = 'PreProd',

        [ValidatePattern('\A[\w .()-]{1,40}\z')]
        [string]$TargetLabel = 'Dev',

        # A reason that makes every drift item not approvable (a comparison that can never be applied, for example one whose target is not
        # Dev). The engine is then not asked about the findings. Items that were not compared keep their own reason.
        [string]$ReadOnlyReason = '',

        [datetime]$GeneratedUtc = [datetime]::UtcNow,

        [ValidateRange(10, 100000)]
        [int]$MaxValueLength = 4000,

        # The source is a Blueprint (Get-PEBlueprintState): extras outside the exclusive areas are information, not drift, and the
        # result carries Compliance. -MustBeEmpty and -Unresolved are the Blueprint's Meta.MustBeEmpty and the items left out of it.
        [switch]$BlueprintMode,
        [string[]]$MustBeEmpty = @(),
        [AllowNull()] [AllowEmptyCollection()] [object[]]$Unresolved = @(),
        # Why the target export cannot be taken as the whole tenant (no export.log, Graph returned too little): never 100 then.
        [AllowNull()] [AllowEmptyCollection()] [string[]]$Warning = @()
    )

    $actionFor = @{ Missing = 'Create'; Changed = 'Update'; TargetOnly = 'Remove' }
    $display = {
        param ($value)
        if ($null -eq $value) { return '(none)' }
        $text = if ($value -is [string]) { $value } else { ConvertTo-Json -InputObject $value -Compress -Depth 6 }
        if ($text.Length -gt $MaxValueLength) { $text = $text.Substring(0, $MaxValueLength) + [string][char]0x2026 }
        $text
    }

    $blueprint = $Comparison.Blueprint
    $state = $Comparison.Check.State
    $managedTypes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @($blueprint.Records)) { [void]$managedTypes.Add([string]$record.ResourceType) }

    $Unresolved = @($Unresolved | Where-Object { $null -ne $_ })
    $inBlueprint = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unresolvedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($BlueprintMode)
    {
        foreach ($record in @((Select-PEComparedRecord -Records $blueprint.Records -Excluded (Get-PEExcludedTypeMap)).Kept)) { [void]$inBlueprint.Add("$($record.ResourceType)|$($record.Key)") }
        foreach ($item in $Unresolved) { [void]$unresolvedIds.Add("$($item.ResourceType)|$($item.Key)"); [void]$managedTypes.Add([string]$item.ResourceType) }
        foreach ($type in $MustBeEmpty) { [void]$managedTypes.Add($type) }
    }

    # Against a Blueprint, what a type does not show proves nothing unless the target read it: such a type gets one 'not compared'
    # entry and nothing of it is Missing. What the export does hold of it is still compared. Not read = failed or incomplete in
    # export.log, or a 'must be empty' type with no record and no Ok line in the log.
    $unread = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($BlueprintMode)
    {
        foreach ($entry in @($Comparison.TargetNotChecked | Where-Object { $null -ne $_ })) { $unread[[string]$entry.ResourceType] = "the export did not read it: $($entry.Reason)" }
        $readTypes = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Comparison.TargetReadTypes | Where-Object { $_ }), [System.StringComparer]::OrdinalIgnoreCase)
        foreach ($record in @($Comparison.Check.State.Records)) { [void]$readTypes.Add([string]$record.ResourceType) }
        foreach ($type in $MustBeEmpty)
        {
            if (-not $unread.ContainsKey($type) -and -not $readTypes.Contains($type)) { $unread[$type] = 'marked must be empty, but nothing shows this export read it' }
        }
        foreach ($record in @($blueprint.Records))
        {
            $type = [string]$record.ResourceType
            if (-not $unread.ContainsKey($type) -and -not $readTypes.Contains($type)) { $unread[$type] = 'nothing shows this export read it' }
        }
    }

    $unnamed = Get-PEBlueprintUnnamedType -Unresolved $Unresolved

    # Pass 1: one entry per open finding; the cheap rules decide some of them, the rest wait for the engine.
    $entries = [System.Collections.Generic.List[object]]::new()
    $recordCountOfType = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @(@($Comparison.SourceState.Records) + @($Comparison.Check.State.Records)))
    {
        $recordType = [string]$record.ResourceType
        $recordCountOfType[$recordType] = 1 + $(if ($recordCountOfType.ContainsKey($recordType)) { $recordCountOfType[$recordType] } else { 0 })
    }
    foreach ($finding in @($Comparison.Findings | Where-Object { $_.State -in 'Open', 'Suppressed' }))
    {
        $kind = [string]$finding.Kind
        $suppressed = [string]$finding.State -eq 'Suppressed'
        $action = if ($actionFor.ContainsKey($kind)) { $actionFor[$kind] } else { $null }
        $key = [string]$finding.Key
        $reason = ''
        $ask = $false

        $cause = $null
        $information = $false
        if ($BlueprintMode)
        {
            if ($kind -eq 'Missing' -and $unread.ContainsKey([string]$finding.ResourceType)) { continue }
            # Noise rules keep other people's objects out of the extras. An item the Blueprint lists was picked on purpose: its drift shows.
            # State is set too: the engine only plans an open finding.
            if ($suppressed -and $inBlueprint.Contains("$($finding.ResourceType)|$key")) { $suppressed = $false; $finding.State = 'Open' }
            # An item the tenant has no token value for is listed once, below, as not compared.
            if ($unresolvedIds.Contains("$($finding.ResourceType)|$key")) { continue }
            if (-not $suppressed -and $kind -in 'TargetOnly', 'Ambiguous' -and -not $inBlueprint.Contains("$($finding.ResourceType)|$key"))
            {
                $type = [string]$finding.ResourceType
                # Built in only when the record says so: a role without the flag counts as custom.
                $builtIn = $type -eq 'AADRoleDefinition' -and $null -ne $finding.TargetRecord -and [string](Get-PEReportPropertyMap -Record $finding.TargetRecord)['IsBuiltIn'] -eq 'True'
                $information = $builtIn -or -not ($type -in $MustBeEmpty -or ((Test-PEBlueprintExclusive -ResourceType $type) -and $managedTypes.Contains($type)))
            }
        }
        if ($information) { $reason = 'not in the Blueprint' }
        elseif ($suppressed)
        {
            # Shown, never counted as drift, never approvable: the rule that matched says why (Data\NoiseRules.psd1).
            $reason = "$($finding.RuleId): $($finding.Reason)"
        }
        elseif ($null -eq $action)
        {
            $reason = if (-not [string]::IsNullOrWhiteSpace([string]$finding.Hint)) { [string]$finding.Hint } else { $kind }
            if ($kind -in 'Excluded', 'NotChecked', 'NotAvailable')
            {
                $count = 0
                [void]$recordCountOfType.TryGetValue([string]$finding.ResourceType, [ref]$count)
                $cause = Get-PEGapCause -Kind $kind -Hint $reason -RecordCount $count
            }
        }
        elseif ([string]::IsNullOrEmpty($key))
        {
            $reason = "$kind finding without a key"
        }
        elseif ($kind -eq 'TargetOnly' -and $unnamed.ContainsKey([string]$finding.ResourceType))
        {
            $reason = $unnamed[[string]$finding.ResourceType]
        }
        elseif ($kind -eq 'TargetOnly' -and -not $managedTypes.Contains([string]$finding.ResourceType))
        {
            $reason = "type '$($finding.ResourceType)' has no records in PreProd's export, so nothing says Dev should not have these"
        }
        elseif (-not [string]::IsNullOrEmpty([string]$finding.Hint))
        {
            $reason = [string]$finding.Hint
        }
        else
        {
            $ask = $true
        }

        $entries.Add([pscustomobject]@{ Finding = $finding; Kind = $kind; Action = $action; Key = $key; Ask = $ask; Approvable = $false; Reason = $reason
                NotCompared = (-not $suppressed -and $kind -in 'Excluded', 'NotChecked', 'NotAvailable'); Suppressed = $suppressed; Cause = $cause; Information = $information; ItemOnly = $false })
    }
    foreach ($type in $unread.get_Keys())
    {
        $recordCount = 0
        [void]$recordCountOfType.TryGetValue($type, [ref]$recordCount)
        $finding = [pscustomobject]@{ ResourceType = $type; Workload = (Get-PEWorkload -ResourceType $type); Differences = @(); BlueprintRecord = $null; TargetRecord = $null }
        $entries.Add([pscustomobject]@{ Finding = $finding; Kind = 'NotChecked'; Action = $null; Key = $null; Ask = $false; Approvable = $false
                Reason = $unread[$type]; NotCompared = $true; Suppressed = $false; Cause = (Get-PEGapCause -Kind 'NotChecked' -Hint $unread[$type] -RecordCount $recordCount); Information = $false; ItemOnly = $false })
    }
    foreach ($item in $Unresolved)
    {
        $finding = [pscustomobject]@{ ResourceType = [string]$item.ResourceType; Workload = (Get-PEWorkload -ResourceType ([string]$item.ResourceType)); Differences = @(); BlueprintRecord = $null; TargetRecord = $null }
        $entries.Add([pscustomobject]@{ Finding = $finding; Kind = 'NotChecked'; Action = $null; Key = [string]$item.Key; Ask = $false; Approvable = $false
                Reason = "this tenant has no value for {{$($item.Token)}} (the Values table of its config)"; NotCompared = $true; Suppressed = $false; Cause = $null; Information = $false; ItemOnly = $true })
    }

    if ($ReadOnlyReason)
    {
        foreach ($entry in $entries) { $entry.Ask = $false; if (-not $entry.NotCompared -and -not $entry.Suppressed) { $entry.Reason = ($ReadOnlyReason -split "`r?`n")[0] } }
    }

    # Pass 2: ask the engine per action, in groups (New-PERectifyPlanSafe splits a refused group until the refused finding is alone).
    $entryOf = [System.Collections.Generic.Dictionary[object, object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
    foreach ($entry in $entries) { $entryOf[$entry.Finding] = $entry }
    foreach ($action in 'Create', 'Update', 'Remove')
    {
        $group = @($entries | Where-Object { $_.Ask -and $_.Action -eq $action })
        if ($group.Count -eq 0) { continue }
        $decisions = @()
        if ($action -eq 'Remove')
        {
            $decisions = @($group | ForEach-Object {
                    [pscustomobject]@{ Kind = 'Remove'; ResourceType = [string]$_.Finding.ResourceType; Key = $_.Key; Property = $null; Value = $null; Reason = 'drift report (not stored)'; At = '2026-01-01T00:00:00.000Z' }
                })
        }
        $result = New-PERectifyPlanSafe -Finding @($group | ForEach-Object { $_.Finding }) -Action $action -Source $state -Blueprint $blueprint -Decision $decisions
        foreach ($planned in $result.Planned) { $entryOf[$planned.Finding].Approvable = $true }
        foreach ($refusal in $result.Refused) { $entryOf[$refusal.Finding].Reason = $refusal.Reason }
    }

    $items = foreach ($entry in $entries)
    {
        $props = @()
        if ($null -ne $entry.Finding.BlueprintRecord -or $null -ne $entry.Finding.TargetRecord)
        {
            $different = Get-PEReportPropertyName -Difference @($entry.Finding.Differences)
            $excluded = Get-PEReportPropertyName -Difference @(@($entry.Finding.ExcludedDifferences) + @($entry.Finding.AcceptedDifferences))
            $props = @(Get-PEReportPropertyRow -SourceRecord $entry.Finding.BlueprintRecord -TargetRecord $entry.Finding.TargetRecord -Different $different -Excluded $excluded -Display $display)
        }
        $differences = @(foreach ($difference in @($entry.Finding.Differences | Where-Object { $null -ne $_ }))
            {
                [pscustomobject][ordered]@{ Property = [string]$difference.Property; Dev = (& $display $difference.Target); PreProd = (& $display $difference.Blueprint) }
            })
        $idLead = if ($entry.Action) { $entry.Action } else { $entry.Kind }
        [pscustomobject][ordered]@{
            Id           = "$idLead|$($entry.Finding.ResourceType)|$($entry.Key)"
            Action       = $entry.Action
            Kind         = $entry.Kind
            ResourceType = [string]$entry.Finding.ResourceType
            Key          = $entry.Key
            Workload     = [string]$entry.Finding.Workload
            Approvable   = $entry.Approvable
            NotCompared  = $entry.NotCompared
            Suppressed   = $entry.Suppressed
            Information  = $entry.Information
            RuleId       = $(if ($entry.Suppressed) { [string]$entry.Finding.RuleId } else { '' })
            Cause        = $(if ($entry.Cause) { $entry.Cause.Id } else { '' })
            CauseLabel   = $(if ($entry.Cause) { $entry.Cause.Label } else { '' })
            Reason       = $(if ($entry.Approvable) { '' } else { $entry.Reason })
            Differences  = $differences
            Props        = $props
        }
    }
    $items = @($items)

    # Resources that match: the records the engine compared that have no open finding. They are listed apart from the findings (-> Identical),
    # so the report can show what was compared and what both sides hold for a resource that did not drift.
    $excludedMap = Get-PEExcludedTypeMap
    $notComparedTypes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $openKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $entries)
    {
        $type = [string]$entry.Finding.ResourceType
        if ($entry.ItemOnly) { continue }
        if ($entry.NotCompared)
        {
            # An Excluded finding of a type with a record rule says only some records were left out: the others were compared.
            $partly = $entry.Kind -eq 'Excluded' -and $excludedMap.ContainsKey($type) -and $excludedMap[$type].RecordRule
            if (-not $partly) { [void]$notComparedTypes.Add($type) }
        }
        elseif (-not [string]::IsNullOrEmpty($entry.Key)) { [void]$openKeys.Add($type.ToLowerInvariant() + '|' + $entry.Key.ToLowerInvariant()) }
    }
    $targetByKey = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::Ordinal)
    foreach ($record in @($Comparison.Check.State.Records))
    {
        if ([string]::IsNullOrWhiteSpace([string]$record.Key)) { continue }
        $matchKey = ([string]$record.ResourceType).ToLowerInvariant() + '|' + ([string]$record.Key).ToLowerInvariant()
        if (-not $targetByKey.ContainsKey($matchKey)) { $targetByKey[$matchKey] = [System.Collections.Generic.List[object]]::new() }
        $targetByKey[$matchKey].Add($record)
    }
    $noNames = [System.Collections.Generic.HashSet[string]]::new()
    $seenKeys = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $identical = [System.Collections.Generic.List[object]]::new()
    $builtInTypes = @((Import-PowerShellDataFile -Path (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'Data') 'DriftReportGroups.psd1')).BuiltInTypes)
    foreach ($record in @((Select-PEComparedRecord -Records $blueprint.Records -Excluded $excludedMap).Kept))
    {
        $type = [string]$record.ResourceType
        $key = [string]$record.Key
        if ([string]::IsNullOrWhiteSpace($key) -or $notComparedTypes.Contains($type)) { continue }
        $matchKey = $type.ToLowerInvariant() + '|' + $key.ToLowerInvariant()
        if ($openKeys.Contains($matchKey)) { continue }
        # Several records can share a key when every one has an identical partner on the other side: they pair up in order.
        $position = 0
        [void]$seenKeys.TryGetValue($matchKey, [ref]$position)
        $seenKeys[$matchKey] = $position + 1
        $partner = $null
        if ($targetByKey.ContainsKey($matchKey) -and $position -lt $targetByKey[$matchKey].Count) { $partner = $targetByKey[$matchKey][$position] }
        $identical.Add([pscustomobject][ordered]@{
                Id           = "Identical|$type|$key" + $(if ($position -gt 0) { "#$($position + 1)" } else { '' })
                ResourceType = $type
                Key          = $key
                Workload     = (Get-PERecordWorkload -Record $record)
                BuiltIn      = (Test-PEReportBuiltIn -ResourceType $type -Record $record -BuiltInType $builtInTypes)
                Props        = @(Get-PEReportPropertyRow -SourceRecord $record -TargetRecord $partner -Different $noNames -Excluded $noNames -Display $display)
            })
    }

    $drift = @($items | Where-Object { -not $_.NotCompared -and -not $_.Suppressed -and -not $_.Information })

    $compliance = $null
    if ($BlueprintMode)
    {
        $entryById = @{}
        foreach ($entry in $entries) { if ($entry.Key -and -not $entry.ItemOnly) { $entryById["$($entry.Finding.ResourceType)|$($entry.Key)"] = $entry } }
        $drifted = 0
        $unassessed = 0
        foreach ($id in $inBlueprint)
        {
            $type = ($id -split '\|', 2)[0]
            $entry = $entryById[$id]
            if ($notComparedTypes.Contains($type)) { $unassessed++ }
            elseif ($null -eq $entry -or $entry.Suppressed) { continue }
            elseif ($entry.Kind -in 'Missing', 'Changed') { $drifted++ }
            else { $unassessed++ }
        }
        $total = $inBlueprint.Count + $Unresolved.Count
        $matching = $total - $drifted - $unassessed - $Unresolved.Count
        # Not assessed also covers what could hide an extra: a doubled or missing name, and an unread 'must be empty' type.
        $notAssessed = $unassessed + $Unresolved.Count + @($drift | Where-Object { $_.Kind -notin 'Missing', 'Changed', 'TargetOnly' -and -not $inBlueprint.Contains("$($_.ResourceType)|$($_.Key)") }).Count +
            @($MustBeEmpty | Where-Object { $notComparedTypes.Contains($_) }).Count
        $extras = @($drift | Where-Object Kind -EQ 'TargetOnly').Count
        $percent = $null
        if ($total -gt 0)
        {
            $percent = [int][math]::Floor(100 * $matching / $total)
            if ($percent -ge 100 -and ($drift.Count -gt 0 -or $notAssessed -gt 0 -or @($Warning | Where-Object { $_ }).Count)) { $percent = 99 }
        }
        $compliance = [pscustomobject][ordered]@{ Matching = $matching; BlueprintItems = $total; Extras = $extras; NotAssessed = $notAssessed; Percent = $percent; Warnings = @($Warning | Where-Object { $_ }) }
    }
    $approvableItems = @($items | Where-Object Approvable)
    # Total counts resources: the identical ones plus one per drift item (an Ambiguous finding is one item for all the records behind it).
    $totals = [pscustomobject][ordered]@{
        Total         = ($identical.Count + $drift.Count)
        Matching      = $identical.Count
        MatchingBuiltIn = @($identical | Where-Object BuiltIn).Count
        Missing       = @($drift | Where-Object Kind -EQ 'Missing').Count
        Different     = @($drift | Where-Object Kind -EQ 'Changed').Count
        OnlyTarget    = @($drift | Where-Object Kind -EQ 'TargetOnly').Count
        Other         = @($drift | Where-Object { -not $_.Action }).Count
        Create        = @($approvableItems | Where-Object Action -EQ 'Create').Count
        Update        = @($approvableItems | Where-Object Action -EQ 'Update').Count
        Remove        = @($approvableItems | Where-Object Action -EQ 'Remove').Count
        CannotApprove = @($drift | Where-Object { -not $_.Approvable }).Count
        NotCompared   = @($items | Where-Object NotCompared).Count
        Suppressed    = @($items | Where-Object Suppressed).Count
        Information   = @($items | Where-Object Information).Count
    }

    # Record counts per type on both sides, for the totals (types that only have drift items are listed too).
    $typeCounts = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $countType = {
        param ([string]$type, [string]$side)
        if (-not $typeCounts.ContainsKey($type)) { $typeCounts[$type] = @{ Source = 0; Target = 0; Identical = 0; IdenticalBuiltIn = 0 } }
        if ($side) { $typeCounts[$type][$side]++ }
    }
    foreach ($record in @($Comparison.SourceState.Records)) { & $countType ([string]$record.ResourceType) 'Source' }
    foreach ($record in @($Comparison.Check.State.Records)) { & $countType ([string]$record.ResourceType) 'Target' }
    foreach ($item in $items) { & $countType $item.ResourceType '' }
    foreach ($item in $identical) { & $countType $item.ResourceType $(if ($item.BuiltIn) { 'IdenticalBuiltIn' } else { 'Identical' }) }
    $workloadOrder = @(@(Get-PEWorkloadDefinition | ForEach-Object { [string]$_.Name }) + 'Other' | Select-Object -Unique)
    $types = @(foreach ($type in $typeCounts.Keys)
        {
            $workload = Get-PEWorkload -ResourceType $type
            [pscustomobject][ordered]@{ ResourceType = $type; Workload = $workload; Source = [int]$typeCounts[$type].Source; Target = [int]$typeCounts[$type].Target; Identical = [int]$typeCounts[$type].Identical; IdenticalBuiltIn = [int]$typeCounts[$type].IdenticalBuiltIn }
        }) | Sort-Object { $i = [array]::IndexOf($workloadOrder, $_.Workload); if ($i -lt 0) { 999 } else { $i } }, ResourceType

    # Coverage: of the resource types seen in either export or named by a finding, how many were compared, and why the others were not.
    $causeOfType = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries)
    {
        $type = [string]$entry.Finding.ResourceType
        if ($entry.NotCompared -and $notComparedTypes.Contains($type) -and $entry.Cause -and -not $causeOfType.ContainsKey($type)) { $causeOfType[$type] = $entry.Cause.Label }
    }
    $byCause = [ordered]@{}
    foreach ($label in 'Empty (unconfirmed)', 'Not licensed', 'Access denied', 'DSC or module error', 'Not read', 'By design')
    {
        $byCause[$label] = @($causeOfType.Values | Where-Object { $_ -eq $label }).Count
    }
    $coverage = [pscustomobject][ordered]@{
        TypesSeen        = $typeCounts.Count
        TypesNotCompared = $causeOfType.Count
        TypesCompared    = ($typeCounts.Count - $causeOfType.Count)
        ByCause          = [pscustomobject]$byCause
    }

    $side = { param ($h) [pscustomobject][ordered]@{ Run = [string]$h.Run; ExportedAt = [string]$h.ExportedAt; Fingerprint = [string]$h.Fingerprint } }
    $reportId = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
            [System.Text.Encoding]::UTF8.GetBytes([string]$Source.Fingerprint + [string]$Target.Fingerprint))).ToLowerInvariant()
    [pscustomobject][ordered]@{
        Meta   = [pscustomobject][ordered]@{
            Tenant        = $Tenant
            SourceTenant  = $SourceTenant
            SourceLabel   = $SourceLabel
            TargetLabel   = $TargetLabel
            Source        = & $side $Source
            Target        = & $side $Target
            ModuleVersion = (Get-PEPinnedVersion -Name Microsoft365DSC)
            GeneratedUtc  = $GeneratedUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            ReportId      = $reportId
            WorkloadOrder = $workloadOrder
        }
        Totals = $totals
        Compliance = $compliance
        Coverage = $coverage
        Types  = @($types)
        Items  = @($items | Sort-Object ResourceType, Key, Kind)
        Identical = @($identical | Sort-Object ResourceType, Key, Id)
    }
}
