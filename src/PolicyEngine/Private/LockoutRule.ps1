# Lockout: a Conditional Access policy whose exclusions name nobody who is there goes in as report-only (design, "Lockout").

function Test-PEPolicyExclusionPresent
{
    <#
    .SYNOPSIS
    Whether somebody the policy excludes is in the tenant. True when it excludes nothing, an excluded user exists (taken on trust when
    AADUser was not exported) or an excluded group has a member. An excluded role or guest type alone proves nothing: false.
    .PARAMETER RawRecord
    The target export's New-PERawExport records: the normalised state holds no group members.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param
    (
        [Parameter(Mandatory)] [object]$Policy,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$RawRecord,
        # The export failed to read users: none of them can be taken on trust.
        [switch]$UsersUnread
    )

    $bag = Get-PEPropertyBag -Record $Policy
    # Only exclusions of people: locations, platforms, applications and workload identities leave every person covered.
    $excludes = @('ExcludeUsers', 'ExcludeGroups', 'ExcludeRoles', 'ExcludeGuestOrExternalUserTypes', 'ExcludeExternalTenantsMembers' | Where-Object { @($bag[$_] | Where-Object { $_ }).Count })
    if ($excludes.Count -eq 0) { return $true }

    $users = @($bag['ExcludeUsers'] | Where-Object { $_ -and $_ -ne 'GuestsOrExternalUsers' })
    if ($users.Count)
    {
        $exported = @($RawRecord | Where-Object { $_.ResourceType -eq 'AADUser' } | ForEach-Object { [string]$_.Properties['UserPrincipalName'] })
        if (($exported.Count -eq 0 -and -not $UsersUnread) -or @($users | Where-Object { $_ -in $exported }).Count) { return $true }
    }
    $groups = @($bag['ExcludeGroups'] | Where-Object { $_ })
    foreach ($record in $RawRecord)
    {
        if ($record.ResourceType -eq 'AADGroup' -and $record.Properties['DisplayName'] -in $groups -and @($record.Properties['Members'] | Where-Object { $_ }).Count) { return $true }
    }
    $false
}
