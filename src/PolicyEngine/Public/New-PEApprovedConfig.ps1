function New-PEApprovedConfig
{
    <#
    .SYNOPSIS
    Builds the DSC configuration for an approved list: exactly the approved items, one configuration per resource type and phase.

    .DESCRIPTION
    The PreProd export (source) is compared with the Dev export (target) by Invoke-PEExportComparison, with the list's ExcludedProperties as
    in-memory PropertyExcluded decisions, so an Update keeps Dev's value for them. Each approved item is then looked at as Dev is now and
    ends in exactly one outcome (the list is re-runnable: an item that is already done is not an error):
      ToApply           it is still to be done: a configuration is generated for it (ResourceId is its DSC instance, for example
                        [AADGroup]AADGroup-Finance, as the LCM reports it)
      NoActionRequired  Dev already has the approved outcome (a Create that exists and matches, an Update that now matches, a Remove that is gone)
      Skipped           Dev is in a state the approval did not expect (a Create that exists but differs, an Update whose object has gone,
                        a Remove of something PreProd also has, a finding that is not a plain Missing / Changed / TargetOnly)
      NotGenerated      the engine refused to plan or generate it (its message is the Reason)
    ('Applied' and 'Failed' are decided later, by the LCM.) Nothing outside the list is ever planned. Configurations are ordered for applying:
    all Changes (types in dependency order from Sort-PERevertEntry), then all Removals.
    With -BlueprintPath instead of -SourceExportPath the source is the Blueprint, filled with -TokenMap: what the drift report counts as
    drift against it is what can be applied. An item the tenant has no token value for, and an extra that is only information, are Skipped.
    Returns [pscustomobject]@{ Items; Configs }. Items has one row per approved item in the order of the list:
    Action, ResourceType, Key, Outcome, Reason, ResourceId, ConfigurationName (the configuration that holds it, for ToApply). Configs: @{ ResourceType; Phase = Changes|Removals; ConfigurationName
    (PE_<Type>_<Phase>); Text; ItemCount }.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        # The object Read-PEApprovedList / New-PEApprovedList returns.
        [Parameter(Mandatory)]
        [object]$List,

        [string]$SourceExportPath = '',

        # Instead of a source export: blueprint\Blueprint.json and the target tenant's token values (Get-PETokenMap).
        [string]$BlueprintPath = '',
        [System.Collections.IDictionary]$TokenMap = @{},

        [Parameter(Mandatory)]
        [string]$TargetExportPath,

        [Parameter(Mandatory)]
        [string]$TargetTenantDomain,

        # The domain of the source export's tenant (see Invoke-PEExportComparison): the approved apply must see the same drift as the drift report.
        [string]$SourceTenantDomain = '',

        [Parameter(Mandatory)]
        [string]$DataRoot,

        # Workload prefixes whose Dev export is complete (an empty type there is really empty, so what PreProd has of it is Missing).
        [string[]]$CompleteWorkload = @('AAD', 'Intune', 'EXO', 'Teams')
    )

    $decisions = @(foreach ($item in @($List.Items))
        {
            foreach ($property in @($item.ExcludedProperties | Where-Object { $_ }))
            {
                [pscustomobject]@{ Kind = 'PropertyExcluded'; Tenant = 'target'; ResourceType = [string]$item.ResourceType; Key = [string]$item.Key; Property = [string]$property }
            }
        })
    $useBlueprint = [bool]$BlueprintPath
    if ($useBlueprint -eq [bool]$SourceExportPath) { throw 'Give -SourceExportPath or -BlueprintPath.' }
    $sourceArguments = @{ SourceExportPath = $SourceExportPath; SourceTenantDomain = $SourceTenantDomain }
    $unresolved = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($useBlueprint)
    {
        $loaded = Get-PEBlueprintState -Path $BlueprintPath -Map $TokenMap
        foreach ($entry in $loaded.Unresolved) { $unresolved["$($entry.ResourceType)|$($entry.Key)"] = "this tenant has no value for {{$($entry.Token)}} (the Values table of its config)" }
        $sourceArguments = @{ SourceState = $loaded.State; SourceTenantDomain = 'blueprint.invalid' }
        $unnamed = Get-PEBlueprintUnnamedType -Unresolved $loaded.Unresolved
    }
    $sourceName = if ($useBlueprint) { 'the Blueprint' } else { 'PreProd' }
    $comparison = Invoke-PEExportComparison @sourceArguments -TargetExportPath $TargetExportPath -TargetTenantDomain $TargetTenantDomain `
        -DataRoot $DataRoot -CompleteWorkload $CompleteWorkload -Decision $decisions -WarningAction SilentlyContinue
    $state = $comparison.Check.State
    $blueprint = $comparison.Blueprint

    # What the Blueprint lists: a noise rule never hides drift of such an item (the drift report does the same).
    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($useBlueprint) { foreach ($record in @($blueprint.Records)) { [void]$listed.Add("$($record.ResourceType)|$($record.Key)") } }
    # State is set too: the engine only plans an open finding.
    foreach ($finding in @($comparison.Findings | Where-Object { $_.State -eq 'Suppressed' -and $listed.Contains("$($_.ResourceType)|$($_.Key)") })) { $finding.State = 'Open' }

    # What Dev is like now: open findings by (type, key), the keys Dev has, the types the comparison did not look at.
    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $findingsByKey = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($comparer)
    $notCompared = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
    foreach ($finding in @($comparison.Findings | Where-Object { $_.State -eq 'Open' }))
    {
        if ([string]::IsNullOrEmpty([string]$finding.Key))
        {
            if ($finding.Kind -in 'NotChecked', 'NotAvailable', 'Excluded') { $notCompared[[string]$finding.ResourceType] = "type '$($finding.ResourceType)' was not compared: $($finding.Hint)" }
            continue
        }
        $id = "$($finding.ResourceType)|$($finding.Key)"
        if (-not $findingsByKey.ContainsKey($id)) { $findingsByKey[$id] = [System.Collections.Generic.List[object]]::new() }
        $findingsByKey[$id].Add($finding)
    }
    # A finding a noise rule suppressed is an expected difference between the tenants: an approved item for it is not applied.
    $suppressedByKey = [System.Collections.Generic.Dictionary[string, string]]::new($comparer)
    foreach ($finding in @($comparison.Findings | Where-Object { $_.State -eq 'Suppressed' -and -not [string]::IsNullOrEmpty([string]$_.Key) -and -not $listed.Contains("$($_.ResourceType)|$($_.Key)") }))
    {
        $suppressedByKey["$($finding.ResourceType)|$($finding.Key)"] = "suppressed as an expected difference between the tenants ($($finding.RuleId): $($finding.Reason))"
    }
    $inDev = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($record in @($state.Records)) { [void]$inDev.Add("$($record.ResourceType)|$($record.Key)") }
    $managedTypes = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($record in @($blueprint.Records)) { [void]$managedTypes.Add([string]$record.ResourceType) }
    # Against a Blueprint an extra is removed only in a security area it has items of, or in a type it says must be empty.
    $unread = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($useBlueprint)
    {
        foreach ($type in @($managedTypes)) { if (-not (Test-PEBlueprintExclusive -ResourceType $type)) { [void]$managedTypes.Remove($type) } }
        foreach ($type in @($loaded.State.Meta.MustBeEmpty)) { [void]$managedTypes.Add([string]$type) }
        foreach ($entry in @($comparison.TargetNotChecked | Where-Object { $null -ne $_ })) { $unread[[string]$entry.ResourceType] = "the export did not read it: $($entry.Reason)" }
        $readTypes = @($comparison.TargetReadTypes) + @($state.Records | ForEach-Object { [string]$_.ResourceType })
        foreach ($record in @($blueprint.Records)) { if ($record.ResourceType -notin $readTypes -and -not $unread.ContainsKey([string]$record.ResourceType)) { $unread[[string]$record.ResourceType] = 'nothing shows this export read it' } }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $toApply = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($List.Items))
    {
        $row = [pscustomobject][ordered]@{
            Action = [string]$item.Action; ResourceType = [string]$item.ResourceType; Key = [string]$item.Key
            Outcome = ''; Reason = ''; ResourceId = $null; ConfigurationName = $null
        }
        $rows.Add($row)
        $id = "$($row.ResourceType)|$($row.Key)"
        $present = $inDev.Contains($id)
        $found = if ($findingsByKey.ContainsKey($id)) { @($findingsByKey[$id]) } else { @() }
        $skip = { param ($why) $row.Outcome = 'Skipped'; $row.Reason = $why }
        $wanted = @{ Create = 'Missing'; Update = 'Changed'; Remove = 'TargetOnly' }[$row.Action]

        if ($unresolved.ContainsKey($id))
        {
            & $skip $unresolved[$id]
        }
        elseif ($useBlueprint -and $row.Action -eq 'Remove' -and $unnamed.ContainsKey($row.ResourceType))
        {
            & $skip $unnamed[$row.ResourceType]
        }
        elseif ($row.Action -eq 'Create' -and $unread.ContainsKey($row.ResourceType))
        {
            & $skip "type '$($row.ResourceType)' was not compared: $($unread[$row.ResourceType])"
        }
        elseif ($found.Count -gt 1)
        {
            & $skip "the key matches $($found.Count) findings ($((@($found.Kind) | Sort-Object -Unique) -join ', ')); it cannot be told apart"
        }
        elseif ($found.Count -eq 1)
        {
            $finding = $found[0]
            if ($finding.Kind -eq $wanted)
            {
                if (-not [string]::IsNullOrEmpty([string]$finding.Hint)) { & $skip ([string]$finding.Hint) }
                elseif ($wanted -eq 'TargetOnly' -and $useBlueprint -and (-not $managedTypes.Contains($row.ResourceType) -or ($row.ResourceType -eq 'AADRoleDefinition' -and [string]$finding.TargetRecord.Properties.IsBuiltIn -eq 'True'))) { & $skip 'it is not in the Blueprint, and extras of this kind are information: they are not removed' }
                elseif ($wanted -eq 'TargetOnly' -and -not $managedTypes.Contains($row.ResourceType)) { & $skip "type '$($row.ResourceType)' has no records in PreProd's export, so nothing says Dev should not have these" }
                else { $row.Outcome = 'ToApply'; $toApply.Add([pscustomobject]@{ Row = $row; Finding = $finding; Action = $row.Action }) }
            }
            elseif ($row.Action -eq 'Create' -and $finding.Kind -eq 'Changed') { & $skip "it exists in Dev but differs from $sourceName; approve an Update instead" }
            elseif ($row.Action -eq 'Update' -and $finding.Kind -eq 'Missing') { & $skip 'it no longer exists in Dev, so there is nothing to update; approve a Create instead' }
            elseif ($row.Action -eq 'Remove' -and $finding.Kind -eq 'Changed') { & $skip "$sourceName has it too, so it is not removed" }
            else { & $skip "the comparison now says $($finding.Kind): $($finding.Hint)" }
        }
        elseif ($suppressedByKey.ContainsKey($id))
        {
            & $skip $suppressedByKey[$id]
        }
        elseif ($notCompared.ContainsKey($row.ResourceType))
        {
            & $skip $notCompared[$row.ResourceType]
        }
        elseif ($row.Action -eq 'Remove')
        {
            if ($present -and $useBlueprint -and -not $listed.Contains($id)) { & $skip 'it is not in the Blueprint, and extras of this kind are information: they are not removed' }
            elseif ($present) { & $skip "$sourceName has it too, so it is not removed" }
            else { $row.Outcome = 'NoActionRequired'; $row.Reason = 'already gone from Dev' }
        }
        elseif ($present)
        {
            $row.Outcome = 'NoActionRequired'
            $row.Reason = if ($row.Action -eq 'Create') { "exists in Dev and matches $sourceName" } else { "Dev already matches $sourceName" }
        }
        else
        {
            & $skip "it is in neither export (Dev does not have it and $sourceName does not either)"
        }
    }

    # Lockout (LockoutRule.ps1): an enabled policy that would exclude nobody who is there goes in as report-only. Done before planning,
    # to the source's record, because a plan cannot be changed afterwards.
    $policies = @($toApply | Where-Object { $_.Action -ne 'Remove' -and $_.Row.ResourceType -eq 'AADConditionalAccessPolicy' })
    if ($policies.Count)
    {
        $export = New-PERawExport -Path (Resolve-Path -LiteralPath $TargetExportPath).ProviderPath -TenantId $TargetTenantDomain -AllowMissingLog -WarningAction SilentlyContinue
        $raw = @($export.Records)
        $partly = @($export.NotChecked | ForEach-Object { [string]$_.ResourceType })
        foreach ($entry in $policies)
        {
            $finding = $entry.Finding
            # What would be written: the source's values, with the tenant's for the properties the approval excluded.
            $effective = [ordered]@{}
            $bag = Get-PEPropertyBag -Record $finding.BlueprintRecord
            foreach ($name in $bag.get_Keys()) { $effective[$name] = $bag[$name] }
            $kept = @(if ($entry.Action -eq 'Update') { $finding.ExcludedDifferences | Where-Object { $_ } | ForEach-Object { [string]$_.Property } })
            if ($kept.Count)
            {
                $theirs = Get-PEPropertyBag -Record $finding.TargetRecord
                foreach ($name in $kept) { $effective[$name] = $theirs[$name] }
            }
            if ([string]$effective['State'] -ne 'enabled' -or (Test-PEPolicyExclusionPresent -Policy ([pscustomobject]@{ Properties = $effective }) -RawRecord $raw -UsersUnread:($partly -contains 'AADUser'))) { continue }
            $unreadable = @(@{ Property = 'ExcludeGroups'; Type = 'AADGroup' }, @{ Property = 'ExcludeUsers'; Type = 'AADUser' } | Where-Object { @($effective[$_.Property] | Where-Object { $_ }).Count -and $partly -contains $_.Type } | ForEach-Object { $_.Type })
            $why = ''
            $dynamic = @($raw | Where-Object { $_.ResourceType -eq 'AADGroup' -and $_.Properties['DisplayName'] -in @($effective['ExcludeGroups']) -and $_.Properties['MembershipRuleProcessingState'] -eq 'On' }).Count
            $note = if ($dynamic) { ' (who is in a dynamic group cannot be told from the export)' } else { '' }
            if ($unreadable.Count) { $why = "whether anybody is excluded cannot be told: $($unreadable -join ', ') was not read completely by the export; export the tenant again" }
            # Writing it as report-only would switch off a policy that is in force: left as it is instead.
            elseif ($entry.Action -eq 'Update' -and [string](Get-PEPropertyBag -Record $finding.TargetRecord)['State'] -eq 'enabled') { $why = "it is enforced now, and the update would enforce it with nobody excluded in this tenant; add an excluded user or group member and approve again$note" }
            if ($why)
            {
                $entry.Row.Outcome = 'Skipped'
                $entry.Row.Reason = $why
                [void]$toApply.Remove($entry)
                continue
            }
            $records = @($finding.BlueprintRecord) + @($blueprint.Records | Where-Object { "$($_.ResourceType)|$($_.Key)" -eq "$($entry.Row.ResourceType)|$($entry.Row.Key)" })
            foreach ($record in $records)
            {
                if ($record.Properties -is [System.Collections.IDictionary]) { $record.Properties['State'] = 'enabledForReportingButNotEnforced' }
                else { $record.Properties | Add-Member -NotePropertyName State -NotePropertyValue 'enabledForReportingButNotEnforced' -Force }
            }
            $entry.Row.Reason = "created as report-only: nobody is excluded in this tenant yet$note"
        }
    }

    # Plan what is still to be done, per action, in groups.
    $entryOf = [System.Collections.Generic.Dictionary[object, object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
    foreach ($entry in $toApply) { $entryOf[$entry.Finding] = $entry }
    $planned = [System.Collections.Generic.List[object]]::new()
    foreach ($action in 'Create', 'Update', 'Remove')
    {
        $group = @($toApply | Where-Object { $_.Action -eq $action })
        if ($group.Count -eq 0) { continue }
        $removeDecisions = @()
        if ($action -eq 'Remove')
        {
            $removeDecisions = @($group | ForEach-Object {
                    [pscustomobject]@{ Kind = 'Remove'; ResourceType = $_.Row.ResourceType; Key = $_.Row.Key; Property = $null; Value = $null; Reason = 'approved list (not stored)'; At = '2026-01-01T00:00:00.000Z' }
                })
        }
        $result = New-PERectifyPlanSafe -Finding @($group | ForEach-Object { $_.Finding }) -Action $action -Source $state -Blueprint $blueprint -Decision $removeDecisions
        foreach ($p in $result.Planned) { $entry = $entryOf[$p.Finding]; $entry | Add-Member -NotePropertyName Plan -NotePropertyValue $p.Plan; $planned.Add($entry) }
        foreach ($r in $result.Refused) { $row = $entryOf[$r.Finding].Row; $row.Outcome = 'NotGenerated'; $row.Reason = $r.Reason }
    }

    # One configuration per type and phase: dependency order inside (Sort-PERevertEntry), all Changes first, then all Removals.
    $ordered = @(if ($planned.Count) { Sort-PERevertEntry -Entry $planned.ToArray() })
    $groups = [System.Collections.Specialized.OrderedDictionary]::new()
    foreach ($phase in 'Changes', 'Removals')
    {
        foreach ($entry in @($ordered | Where-Object { ($_.Action -eq 'Remove') -eq ($phase -eq 'Removals') }))
        {
            $key = "$($entry.Row.ResourceType)|$phase"
            if (-not $groups.Contains($key)) { $groups[$key] = [System.Collections.Generic.List[object]]::new() }
            $groups[$key].Add($entry)
        }
    }
    $configs = [System.Collections.Generic.List[object]]::new()
    foreach ($key in @($groups.Keys))
    {
        $type, $phase = $key -split '\|'
        $name = "PE_${type}_${phase}"
        $entries = @($groups[$key])
        $safe = ConvertTo-PEDscConfigSafe -Entry $entries -ConfigurationName $name -Target Replica
        $refusedEntries = [System.Collections.Generic.HashSet[object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
        foreach ($refusal in @($safe.Refused)) { [void]$refusedEntries.Add($refusal.Entry); $refusal.Entry.Row.Outcome = 'NotGenerated'; $refusal.Entry.Row.Reason = $refusal.Reason }
        $accepted = @($entries | Where-Object { -not $refusedEntries.Contains($_) })
        if (-not $safe.Text)
        {
            # The generator returned nothing (and refused nothing): never leave an item ToApply with no configuration behind it.
            foreach ($entry in $accepted) { $entry.Row.Outcome = 'NotGenerated'; $entry.Row.Reason = 'the generator returned no configuration for it' }
            continue
        }

        # The blocks come out in the order of the entries: the first line of a block names the instance the LCM will report.
        $parts = Split-PEDscConfigText -Text $safe.Text
        if ($null -ne $parts -and @($parts.Blocks).Count -eq $accepted.Count)
        {
            for ($i = 0; $i -lt $accepted.Count; $i++)
            {
                $m = [regex]::Match(@($parts.Blocks[$i] -split "`n")[0], '^\s*(\w+)\s+["'']([^"'']+)["'']')
                if ($m.Success) { $accepted[$i].Row.ResourceId = "[$($m.Groups[1].Value)]$($m.Groups[2].Value)" }
            }
        }
        foreach ($entry in $accepted) { $entry.Row.ConfigurationName = $name }
        $configs.Add([pscustomobject][ordered]@{ ResourceType = $type; Phase = $phase; ConfigurationName = $name; Text = $safe.Text; ItemCount = $accepted.Count })
    }

    [pscustomobject]@{ Items = $rows.ToArray(); Configs = $configs.ToArray() }
}
