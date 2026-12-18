# Noise rules: differences between two tenants that are not drift (Data\NoiseRules.psd1, docs\design-noise-and-coverage.md).

function Get-PENoiseRule
{
    # The shipped rules, [pscustomobject]@{ Id; Types; KeyRegex; Test; Reason }. Read once per session.
    [CmdletBinding()]
    param ()

    if ($null -eq $script:PENoiseRules)
    {
        $data = Import-PowerShellDataFile -Path (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'Data') 'NoiseRules.psd1')
        $script:PENoiseRules = @(foreach ($rule in @($data.Rules))
            {
                [pscustomobject]@{
                    Id       = [string]$rule.Id
                    Types    = @($rule.Types | ForEach-Object { [string]$_ })
                    KeyRegex = [string]$rule.KeyRegex
                    Test     = [string]$rule.Test
                    Reason   = [string]$rule.Reason
                }
            })
    }
    $script:PENoiseRules
}

function Get-PEOwnedAppSet
{
    # The applications a state's tenant owns: the AppId and the DisplayName of every AADApplication record (DSC writes the
    # AppId of a service principal as the display name of its application, so both spellings are listed). Lower case.
    [CmdletBinding()]
    param ([object[]]$Record)

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($app in @($Record | Where-Object { [string]$_.ResourceType -eq 'AADApplication' }))
    {
        $bag = Get-PEPropertyBag -Record $app
        foreach ($name in 'AppId', 'DisplayName')
        {
            if ($bag.Contains($name) -and -not [string]::IsNullOrWhiteSpace([string]$bag[$name])) { [void]$set.Add([string]$bag[$name]) }
        }
    }
    , $set
}

function Set-PENoiseState
{
    # Marks the Open Missing, Changed and TargetOnly findings that a noise rule matches as State 'Suppressed' (RuleId, Reason added).
    # Findings are changed in place; returns how many were marked. A finding with no key is never suppressed.
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Findings,

        [Parameter(Mandatory)]
        [object]$Blueprint,

        [Parameter(Mandatory)]
        [object]$Target,

        [object[]]$NoiseRules = @(Get-PENoiseRule)
    )

    $blueprintOwned = $null
    $targetOwned = $null
    $count = 0
    foreach ($finding in $Findings)
    {
        if ([string]$finding.State -ne 'Open' -or [string]$finding.Kind -notin 'Missing', 'Changed', 'TargetOnly' -or [string]::IsNullOrEmpty([string]$finding.Key)) { continue }
        foreach ($rule in $NoiseRules)
        {
            if ($rule.Types -notcontains [string]$finding.ResourceType) { continue }
            if ($rule.KeyRegex -and [string]$finding.Key -notmatch $rule.KeyRegex) { continue }
            if ($rule.Test -eq 'NotOwnedApp')
            {
                if ($null -eq $blueprintOwned) { $blueprintOwned = Get-PEOwnedAppSet -Record @($Blueprint.Records); $targetOwned = Get-PEOwnedAppSet -Record @($Target.Records) }
                $owned = $false
                $known = $false
                foreach ($pair in @(@($finding.BlueprintRecord, $blueprintOwned), @($finding.TargetRecord, $targetOwned)))
                {
                    if ($null -eq $pair[0]) { continue }
                    $appId = [string](Get-PEPropertyBag -Record $pair[0])['AppId']
                    if ([string]::IsNullOrWhiteSpace($appId)) { continue }
                    $known = $true
                    if ($pair[1].Contains($appId)) { $owned = $true }
                }
                # Without an AppId nothing says whose application it is: it stays drift.
                if (-not $known -or $owned) { continue }
            }
            $finding.State = 'Suppressed'
            $finding | Add-Member -NotePropertyName RuleId -NotePropertyValue $rule.Id -Force
            $finding | Add-Member -NotePropertyName Reason -NotePropertyValue $rule.Reason -Force
            $count++
            break
        }
    }
    $count
}
