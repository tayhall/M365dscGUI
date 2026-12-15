function ConvertTo-PEDscConfigSafe
{
    # Generates one DSC configuration from plan entries, leaving out the entries the engine refuses instead of failing as a whole.
    # Each entry is [pscustomobject]@{ Plan; Finding; Action } (as New-PEOfflineConfig and New-PEApprovedConfig build them). The whole
    # list is tried first; when ConvertTo-PEDscConfig throws, the list is halved again and again until the refused entry is alone, so
    # the rest is still generated, in its order. Returns [pscustomobject]@{ Text; Refused = @([pscustomobject]@{ Entry; Reason }) };
    # Text is $null when nothing is left. Plan items are registered in this process only, so this must run in the process that made them.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Entry = @(),

        [Parameter(Mandatory)]
        [string]$ConfigurationName,

        [Parameter(Mandatory)]
        [ValidateSet('Replica', 'Master')]
        [string]$Target
    )

    $entries = @($Entry | Where-Object { $null -ne $_ })
    $refused = [System.Collections.Generic.List[object]]::new()
    if ($entries.Count -eq 0)
    {
        return [pscustomobject]@{ Text = $null; Refused = @() }
    }

    # Entries DSC cannot tell apart pass on their own but not together, which halving cannot single out: the first is kept, the others refused.
    $unique = Select-PEDistinctDscEntry -Entry $entries
    foreach ($duplicate in $unique.Refused) { $refused.Add($duplicate) }
    $entries = @($unique.Distinct)
    if ($entries.Count -eq 0)
    {
        return [pscustomobject]@{ Text = $null; Refused = @($refused) }
    }

    # The entries ConvertTo-PEDscConfig accepts: the whole group when it can, otherwise each half again, down to one entry.
    $accepted = {
        param ([object[]]$group)
        try
        {
            ConvertTo-PEDscConfig -Plan @($group | ForEach-Object { $_.Plan }) -ConfigurationName $ConfigurationName -Target $Target | Out-Null
            return $group
        }
        catch
        {
            if ($group.Count -eq 1)
            {
                $refused.Add([pscustomobject]@{ Entry = $group[0]; Reason = $_.Exception.Message })
                return
            }
        }
        $half = [int][Math]::Floor($group.Count / 2)
        & $accepted @($group[0..($half - 1)])
        & $accepted @($group[$half..($group.Count - 1)])
    }

    $text = $null
    try
    {
        $text = ConvertTo-PEDscConfig -Plan @($entries | ForEach-Object { $_.Plan }) -ConfigurationName $ConfigurationName -Target $Target
    }
    catch
    {
        if ($entries.Count -eq 1)
        {
            $refused.Add([pscustomobject]@{ Entry = $entries[0]; Reason = $_.Exception.Message })
        }
        else
        {
            $good = @(& $accepted $entries)
            if ($good.Count -gt 0)
            {
                # The entries that pass on their own, together and in their order.
                $text = ConvertTo-PEDscConfig -Plan @($good | ForEach-Object { $_.Plan }) -ConfigurationName $ConfigurationName -Target $Target
            }
        }
    }

    [pscustomobject]@{ Text = $text; Refused = @($refused) }
}

function Get-PEDscInstanceIdentity
{
    # What DSC tells resource instances apart by: the type and the values of its [Key] properties in the pinned module's schema (a [Key]
    # the record does not carry is read back from the record's own Key). Returns @{ Text (compare case-insensitively); Description }, or
    # $null when the type is unknown or has no [Key].
    param
    (
        [string]$ResourceType,
        [string]$Key,
        $Record
    )

    if ([string]::IsNullOrEmpty($ResourceType) -or $null -eq $Record)
    {
        return $null
    }
    $schema = Get-PEDscResourceSchema -ResourceType $ResourceType
    if ($null -eq $schema)
    {
        return $null
    }
    $bag = Get-PEPropertyBag -Record $Record
    $keyNames = @($schema.GetEnumerator() | Where-Object { $_.Value -eq 'Key' } | ForEach-Object { [string]$_.Key } | Sort-Object)
    if ($keyNames.Count -eq 0)
    {
        return $null
    }
    $parts = foreach ($name in $keyNames)
    {
        $value = $null
        foreach ($property in @($bag.get_Keys()))
        {
            if ([string]$property -ieq $name) { $value = $bag[$property]; break }
        }
        if ($null -eq $value -and $Key)
        {
            $value = Get-PEKeyPartFromRecordKey -ResourceType $ResourceType -Key $Key -Property $name
        }
        "$name = '$value'"
    }
    [pscustomobject]@{ Text = $ResourceType + '|' + ($parts -join '|'); Description = $parts -join ', ' }
}

function Select-PEDistinctDscEntry
{
    # DSC allows one resource instance per [Key] value set in a configuration, and its key can be narrower than the engine's (an
    # access package policy is keyed '<package> | <name>' here, by DisplayName alone in DSC, and every package has an 'Initial Policy').
    # Of entries DSC cannot tell apart the first is kept and the others are refused. -Seen is the set of identities already taken: a caller
    # that cuts one configuration into several files passes the same set for all of them, so a duplicate is found even when it falls into
    # another file (each file passes on its own, but the instances clash when both are applied). Returns
    # [pscustomobject]@{ Distinct = @(entries kept, in order); Refused = @([pscustomobject]@{ Entry; Reason }) }.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Entry = @(),

        [System.Collections.Generic.Dictionary[string, string]]$Seen = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase),

        # Where the clash is, as the reason words it.
        [string]$Where = 'this configuration'
    )

    $distinct = [System.Collections.Generic.List[object]]::new()
    $refused = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in @($Entry | Where-Object { $null -ne $_ }))
    {
        $plan = $candidate.Plan
        $identity = $null
        if ($null -ne $plan)
        {
            # Without the schema nothing is filtered here; ConvertTo-PEDscConfig refuses what it cannot check.
            try { $identity = Get-PEDscInstanceIdentity -ResourceType ([string]$plan.ResourceType) -Key ([string]$plan.Key) -Record $plan.Record } catch { $identity = $null }
        }
        if ($identity -and $Seen.ContainsKey($identity.Text))
        {
            $refused.Add([pscustomobject]@{
                    Entry  = $candidate
                    Reason = "DSC knows $($plan.ResourceType) only by $($identity.Description), the same as '$($Seen[$identity.Text])' in $Where, and one configuration cannot hold both (it would not compile). Apply the first, then compare again to generate this one, or do it by hand."
                })
            continue
        }
        if ($identity) { $Seen[$identity.Text] = [string]$plan.Key }
        $distinct.Add($candidate)
    }
    [pscustomobject]@{ Distinct = @($distinct); Refused = @($refused) }
}
