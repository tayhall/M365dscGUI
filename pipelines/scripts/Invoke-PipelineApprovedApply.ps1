<#
.SYNOPSIS
    Applies (or only tests) an approved list (approvals\*.json) on its target tenant (Dev, PreProd or Prod): builds the MOF files for exactly the approved items and runs them through the LCM.
.DESCRIPTION
    The whole approved-apply step. Run it from an AzurePowerShell task on the target tenant's service connection. In this order:
      G9   the run must be on the default branch and the list must be inside the approvals folder, checked before any tenant access
      1    the target's identifiers come from pipelines\config\<TargetTenant>.psd1; the Writer certificate's thumbprint is read from Key Vault (nothing is imported yet)
      2    tools\Invoke-PEApprovedBuild.ps1 compiles one MOF per resource type and phase for the approved items only, behind its own guards
           (G1 complete exports, G7 the exports are the ones the list names, G8 the target's export is not too old). The counts per type and action
           (for example "Create 10 AADGroup") are printed here, and the outcomes the build already knows (NoActionRequired, Skipped, NotGenerated)
      3    the Writer certificate is imported (it must be the one the MOFs were compiled with) and always removed again
      4    the LCM test runs for every configuration first: it is the preview of what will change, not a gate (items about to be created are
           expected not to be in the desired state)
      5    in Apply mode every configuration is applied in order (all Changes, then Removals only with -IncludeRemovals True). The run carries on
           after a failed resource or configuration: it applies what it can and reports what is left
      6    result.json gives every approved item exactly one outcome: Applied, NoActionRequired, NotGenerated, Failed or Skipped. Apply mode ends
           with issues (never green) while any item is not Applied or NoActionRequired; running the same list again finishes the job, because
           what is already in the desired state when the LCM tests it is NoActionRequired. There is no rollback (DSC has none).
    The test and the apply run in PowerShell 7 with Invoke-DscResource (tools\Invoke-PEDscResource.ps1): no Local Configuration Manager, no Windows
    PowerShell 5.1 and no WinRM endpoint. The parameters and variables still called Lcm* are the executor (the same JSON result either way).
#>
param
(
    # The approved list, inside the approvals folder of the project.
    [Parameter(Mandatory)]
    [string]$ListPath,

    # The tenant the list brings in line (the pipeline's target; the list must be for it) and the tenant of the source export (the list's SourceTenant).
    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$TargetTenant,

    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod', 'Blueprint')]
    [string]$SourceTenant,

    # The <Tenant>Export artifact folders of the export runs the list names (source = the reference, target = the tenant being changed).
    # Not used when the source is the Blueprint.
    [string]$SourceExportPath = '',

    [Parameter(Mandatory)]
    [string]$TargetExportPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    # Test (default): only the LCM test, nothing is written to the target. Apply: changes the target.
    [ValidateSet('Test', 'Apply')]
    [string]$Mode = 'Test',

    # Approved Remove items are only applied when this is True (G6).
    [ValidateSet('True', 'False')]
    [string]$IncludeRemovals = 'False',

    # G8: the target's export named in the list must not be older than this.
    [ValidateRange(1, 365)]
    [int]$MaxAgeDays = 7,

    # G9: the branch the run must come from.
    [ValidatePattern('\A[A-Za-z0-9._/-]{1,100}\z')]
    [string]$DefaultBranch = 'main',

    # Apply after a Test in the same run: the folder that holds the Test stage's result.json. The Apply refuses to write anything unless the
    # items it would apply are exactly the ones the Test showed (so what was approved is what runs).
    [string]$ReviewedPath = '',

    # Apply mode: a configuration that is not fully done is applied again (only what is left is changed), up to this many passes in all, with this
    # many seconds between passes (a just-created object is often not findable for a short while). It stops early when a pass changes nothing.
    [ValidateRange(1, 10)]
    [int]$MaxPasses = 3,
    [ValidateRange(0, 600)]
    [int]$RetryWaitSeconds = 45,

    # ---- Test hooks: the defaults are the real scripts. The pipeline never sets these. ----
    [string]$BlueprintPath = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'blueprint\Blueprint.json'),
    [string]$ApprovalsRoot = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'approvals'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..\config'),
    [string]$BuildScript = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\Invoke-PEApprovedBuild.ps1'),
    [string]$LcmScript = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\Invoke-PEDscResource.ps1'),
    [string]$LcmHost = (Get-Process -Id $PID).Path,
    [string]$ConnectScript = (Join-Path $PSScriptRoot 'Connect-PipelineTenant.ps1'),
    [string]$DisconnectScript = (Join-Path $PSScriptRoot 'Disconnect-PipelineTenant.ps1')
)

$ErrorActionPreference = 'Stop'
# The test hook parameters exist so the whole run can be tested offline. They swap the scripts that run against the target and the folder the
# location guard checks, so they are refused unless the environment variable PE_TEST_HOOKS is 1 (the pipeline never sets it).
$usedHooks = @('BlueprintPath', 'ApprovalsRoot', 'ConfigPath', 'BuildScript', 'LcmScript', 'LcmHost', 'ConnectScript', 'DisconnectScript' | Where-Object { $PSBoundParameters.ContainsKey($_) })
if ($usedHooks.Count -gt 0 -and $env:PE_TEST_HOOKS -ne '1')
{
    throw "The parameter(s) $($usedHooks -join ', ') are test hooks and are only accepted when PE_TEST_HOOKS is 1. Nothing was done."
}
$withRemovals = ($IncludeRemovals -eq 'True')
if ($SourceTenant -eq $TargetTenant) { throw "The source and the target are both ${TargetTenant}: a tenant cannot be brought in line with itself. Nothing was done." }
$targetSlug = $TargetTenant.ToLowerInvariant()
$fromBlueprint = $SourceTenant -eq 'Blueprint'
if (-not $fromBlueprint -and -not $SourceExportPath) { throw "Give -SourceExportPath, the $SourceTenant export. Nothing was done." }

# G9: only from the default branch, only a list that was committed to the approvals folder. Before any tenant access.
$listFull = & (Join-Path $PSScriptRoot 'Test-ApprovalLocation.ps1') -ListPath $ListPath -ApprovalsRoot $ApprovalsRoot -DefaultBranch $DefaultBranch

# The download task may put the artifact's files straight into the target folder or into a folder named after the artifact: accept both.
$resolveExport = {
    param ([string]$path, [string]$artifact, [string]$label)
    if (Test-Path -LiteralPath (Join-Path $path 'export.ps1')) { return $path }
    $inner = Join-Path $path $artifact
    if (Test-Path -LiteralPath (Join-Path $inner 'export.ps1')) { return $inner }
    throw "No export.ps1 in the $label export download folder $path (or in $inner). Check the download step for the $artifact artifact. Nothing was done."
}
if (-not $fromBlueprint) { $SourceExportPath = & $resolveExport $SourceExportPath "${SourceTenant}Export" $SourceTenant }
$TargetExportPath = & $resolveExport $TargetExportPath "${TargetTenant}Export" $TargetTenant

$target = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $TargetTenant -Require TenantDomain, WriterAppId -ConfigPath $ConfigPath
# The source export's tenant, so the build sees the same drift as the drift report (ids that belong to one tenant are not differences).
if ($fromBlueprint)
{
    # The Blueprint on this branch (the default branch, checked above), filled in with the target's own values.
    Import-Module (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue
    $sourceArguments = @{ BlueprintPath = $BlueprintPath; TokenMap = (Get-PETokenMap -Config $target) }
}
else
{
    $source = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $SourceTenant -Require TenantDomain -ConfigPath $ConfigPath
    $sourceArguments = @{ SourceExportPath = $SourceExportPath; SourceTenantDomain = $source.TenantDomain }
}

# The Exchange organization name is the tenant's onmicrosoft.com domain unless the config file says otherwise.
$organizationName = if ($target.OrganizationName -and $target.OrganizationName -notmatch 'CHANGE-ME') { $target.OrganizationName } else { $target.TenantDomain }
$thumbprint = & $ConnectScript -Environment $TargetTenant -Role Writer -ThumbprintOnly -ConfigPath $ConfigPath

# The output folder is created by the build, after its guards have held: a run that is stopped leaves nothing behind.
$buildPath = Join-Path $OutputPath 'build'
& $BuildScript -ListPath $listFull @sourceArguments -TargetExportPath $TargetExportPath -TargetTenantDomain $target.TenantDomain `
    -OutputPath $buildPath -MaxAgeDays $MaxAgeDays -ApplicationId $target.WriterAppId -CertificateThumbprint $thumbprint -OrganizationName $organizationName `
    -ExpectedTenant $targetSlug -ExpectedSourceTenant $SourceTenant.ToLowerInvariant()

New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
$OutputPath = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
$summary = Get-Content -LiteralPath (Join-Path $buildPath 'summary.json') -Raw | ConvertFrom-Json
$outcomes = @(Get-Content -LiteralPath (Join-Path $buildPath 'outcomes.json') -Raw | ConvertFrom-Json)
"Approved list: $(Split-Path $listFull -Leaf); mode $Mode; removals $IncludeRemovals"
'Approved items (the same counts the report showed):'
@($summary.Lines) | ForEach-Object { "  $_" }

# What this run would change, one line per item ("Create AADGroup 'Finance'"). Used for the plan and for the check against the reviewed Test.
$planLine = { param ($row) "$($row.Action) $($row.ResourceType) '$($row.Key)'" }
$planOf = { param ($rows, [bool]$removals) @($rows | Where-Object { $_.Outcome -eq 'ToApply' -and ($removals -or $_.Action -ne 'Remove') } | ForEach-Object { & $planLine $_ } | Sort-Object) }
if ($Mode -eq 'Apply' -and -not $ReviewedPath -and $env:PE_TEST_HOOKS -ne '1')
{
    throw 'Apply needs -ReviewedPath, the folder with the plan.json of the Test stage that was approved. Nothing was applied.'
}
if ($Mode -eq 'Apply' -and $ReviewedPath)
{
    $reviewedFile = Join-Path $ReviewedPath 'plan.json'
    if (-not (Test-Path -LiteralPath $reviewedFile)) { throw "No plan.json from the Test stage in $ReviewedPath. Nothing was applied." }
    $reviewed = Get-Content -LiteralPath $reviewedFile -Raw | ConvertFrom-Json
    if ($reviewed.Mode -ne 'Test') { throw "The reviewed plan is from a $($reviewed.Mode) run, not a Test. Nothing was applied." }
    if ([bool]$reviewed.IncludeRemovals -ne $withRemovals) { throw 'The Test stage and this Apply do not agree on whether removals are included. Nothing was applied.' }
    $was = @($reviewed.Lines | Sort-Object)
    $now = @(& $planOf $outcomes $withRemovals)
    if (($was -join "`n") -cne ($now -join "`n"))
    {
        $added = @($now | Where-Object { $_ -cnotin $was }); $gone = @($was | Where-Object { $_ -cnotin $now })
        throw "The plan changed since the Test stage that was approved. New: $($added.Count) ($($added -join '; ')). No longer planned: $($gone.Count) ($($gone -join '; ')). Nothing was applied: run the pipeline again to review the new plan."
    }
    "The items to apply are exactly the $($now.Count) the Test stage showed."
}

# The configurations to run, in order: all Changes, then Removals only when asked for (G6).
$configs = @($summary.Configs | Where-Object { $_.Name -notlike '*-Removals' -or $withRemovals })
# Text from a tenant or from the LCM's output goes to the log only through this: a ##vso[ in it would be run as a logging command.
$protect = Join-Path $PSScriptRoot 'Protect-LogText.ps1'
$runLcm = {
    param ([string]$mofPath, [string]$lcmMode)
    $output = @(& $LcmHost -NoProfile -File $LcmScript -MofPath $mofPath -Mode $lcmMode 2>&1)
    $exit = $LASTEXITCODE
    $json = $output | Where-Object { "$_" -match '^\s*\{' } | Select-Object -Last 1
    if ($exit -ne 0 -or -not $json) { throw "The LCM step ($lcmMode) did not return a result (exit code $exit). Output:`n$(& $protect -Text ($output -join "`n"))" }
    $json | ConvertFrom-Json
}
$configResults = [System.Collections.Generic.List[object]]::new()
$aborted = $null
$testFailures = [System.Collections.Generic.List[string]]::new()
$testInDesired = @{}
$passLog = [System.Collections.Generic.List[string]]::new()

try
{
    if ($configs.Count -gt 0)
    {
        & $ConnectScript -Environment $TargetTenant -Role Writer -ExpectedThumbprint $thumbprint -ConfigPath $ConfigPath

        # The preview: every configuration is tested first. Not a gate.
        foreach ($config in $configs)
        {
            $mof = Get-ChildItem -LiteralPath (Join-Path (Join-Path $buildPath 'MOF') $config.Name) -Filter *.mof -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $mof) { throw "No MOF for $($config.Name) in the build output; the build said it generated it." }
            "== Test $($config.Name)"
            try
            {
                $test = & $runLcm $mof.FullName 'Test'
                if ($test.PSObject.Properties['Detailed'] -and $test.Detailed -eq $false)
                {
                    "The LCM test returned only an overall result (in the desired state: $($test.Overall)), not a list per resource, so what is already done is judged after the apply."
                }
                else
                {
                    "In desired state: $(@($test.InDesiredState).Count); not in desired state: $(@($test.NotInDesiredState).Count) (a create is expected to be not in the desired state yet)"
                }
                $testInDesired[[string]$config.ConfigurationName] = @($test.InDesiredState)
                if ($test.Error) { $testFailures.Add("$($config.Name): $($test.Error)") }
            }
            catch { $testFailures.Add("$($config.Name): $($_.Exception.Message)") }
        }

        if ($Mode -eq 'Apply')
        {
            foreach ($config in $configs)
            {
                $mof = Get-ChildItem -LiteralPath (Join-Path (Join-Path $buildPath 'MOF') $config.Name) -Filter *.mof | Select-Object -First 1
                "== Apply $($config.Name)"
                $entry = [pscustomobject]@{ ConfigurationName = [string]$config.ConfigurationName; Ran = $false; Error = $null; InDesiredState = @(); NotInDesiredState = @() }
                $previous = $null
                for ($pass = 1; $pass -le $MaxPasses; $pass++)
                {
                    if ($pass -gt 1)
                    {
                        "== Apply $($config.Name), pass $pass of $MaxPasses (only what is left; waiting $RetryWaitSeconds s first)"
                        if ($RetryWaitSeconds -gt 0) { Start-Sleep -Seconds $RetryWaitSeconds }
                    }
                    $entry.Error = $null
                    try
                    {
                        $applied = & $runLcm $mof.FullName 'Apply'
                        $entry.Ran = $true
                        $entry.InDesiredState = @($applied.InDesiredState)
                        $entry.NotInDesiredState = @($applied.NotInDesiredState)
                        if ($applied.Error) { $entry.Error = [string]$applied.Error }
                        "In desired state: $(@($applied.InDesiredState).Count); not in desired state: $(@($applied.NotInDesiredState).Count)"
                        @($applied.NotInDesiredState) | ForEach-Object { "  $(& $protect -Text ([string]$_.ResourceId) -SingleLine) $(& $protect -Text ([string]$_.Error) -SingleLine)" }
                    }
                    catch
                    {
                        $entry.Error = $_.Exception.Message
                        "  $($config.Name) failed: $(& $protect -Text $entry.Error -SingleLine)"
                    }
                    $left = @($entry.NotInDesiredState).Count
                    $passLog.Add("$($config.Name): pass $pass, $(@($entry.InDesiredState).Count) in the desired state, $left left$(if ($entry.Error) { ', error' })")
                    if ($left -eq 0 -and -not $entry.Error) { break }
                    # The same resources failing for the same reasons as the pass before: another pass will not help.
                    $signature = (@($entry.NotInDesiredState | ForEach-Object { '{0}|{1}' -f $_.ResourceId, $_.Error } | Sort-Object) + [string]$entry.Error) -join "`n"
                    if ($signature -eq $previous) { "No change since the last pass: not trying $($config.Name) again."; break }
                    $previous = $signature
                }
                # Carry on with the next configuration: apply what can be applied, then report what is left.
                $configResults.Add($entry)
            }
        }
    }
}
catch
{
    # Do not lose what was done: result.json is still written below (items not reached are Failed), then the run stops with this reason.
    $aborted = $_.Exception.Message
}
finally
{
    & $DisconnectScript -Slug $targetSlug -Role Writer
}

# What the LCM test found already in the desired state travels with each configuration (a stub when nothing was applied).
$byName = @{}
foreach ($entry in $configResults) { $byName[[string]$entry.ConfigurationName] = $entry }
foreach ($config in $configs)
{
    $name = [string]$config.ConfigurationName
    if (-not $byName.ContainsKey($name))
    {
        $stub = [pscustomobject]@{ ConfigurationName = $name; Ran = $false; Error = $null; InDesiredState = @(); NotInDesiredState = @() }
        $configResults.Add($stub)
        $byName[$name] = $stub
    }
    $byName[$name] | Add-Member -NotePropertyName TestInDesiredState -NotePropertyValue @($testInDesired[$name]) -Force
}
$result = & (Join-Path $PSScriptRoot 'Get-ApplyResult.ps1') -Item $outcomes -ConfigResult $configResults.ToArray() -Mode $Mode -IncludeRemovals:$withRemovals
[ordered]@{
    Mode            = $Mode
    Aborted         = $aborted
    IncludeRemovals = $withRemovals
    List            = (Split-Path $listFull -Leaf)
    GeneratedAtUtc  = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    Totals          = $result.Totals
    Complete        = $result.Complete
    Items           = $result.Items
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $OutputPath 'result.json') -Encoding utf8

# The plan: what an Apply of this list would do, shown on the run's Summary tab for whoever approves, and kept for the Apply stage to check against.
$plan = @(& $planOf $outcomes $withRemovals)
[ordered]@{ Mode = $Mode; IncludeRemovals = $withRemovals; Lines = $plan } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $OutputPath 'plan.json') -Encoding utf8
$md = [System.Collections.Generic.List[string]]::new()
$md.Add($(if ($Mode -eq 'Apply') { "# Result of applying the approved list on $TargetTenant" } else { "# Test of the approved list on $TargetTenant" }))
$md.Add('')
$md.Add("List: $(Split-Path $listFull -Leaf). Removals: $IncludeRemovals. $($plan.Count) item(s) to change.")
$md.Add('')
if ($Mode -eq 'Apply')
{
    $tt = $result.Totals
    $md.Add("**$(if ($result.Complete) { 'Done' } else { 'Not finished' }):** Applied $($tt.Applied), already in place $($tt.NoActionRequired), failed $($tt.Failed), not generated $($tt.NotGenerated), skipped $($tt.Skipped) (of $($tt.Items) approved items).")
    $md.Add('')
    if ($passLog.Count -gt 0) { foreach ($line in $passLog) { $md.Add("- $line") }; $md.Add('') }
    if (-not $result.Complete) { $md.Add('Running the same approved list again only has the items below to do.'); $md.Add('') }
}
foreach ($group in @($result.Items | Where-Object { $_.Outcome -in 'ToApply', 'Applied', 'Failed' } | Group-Object Action, ResourceType | Sort-Object Name))
{
    $md.Add("**$($group.Group[0].Action) $($group.Group[0].ResourceType)** ($($group.Count))")
    foreach ($row in $group.Group) { $md.Add("- $(& $protect -Text ([string]$row.Key) -SingleLine) ($($row.Outcome)$(if ($row.Reason) { ': ' + (& $protect -Text ([string]$row.Reason) -SingleLine) }))") }
    $md.Add('')
}
$other = @($result.Items | Where-Object { $_.Outcome -in 'NoActionRequired', 'NotGenerated', 'Skipped' })
if ($other.Count -gt 0)
{
    $md.Add("**Not changed ($($other.Count))**")
    foreach ($row in $other) { $md.Add("- $($row.Outcome): $($row.Action) $($row.ResourceType) '$(& $protect -Text ([string]$row.Key) -SingleLine)'$(if ($row.Reason) { ': ' + (& $protect -Text ([string]$row.Reason) -SingleLine) })") }
}
$md -join "`n" | Set-Content -LiteralPath (Join-Path $OutputPath 'plan.md') -Encoding utf8
Write-Host "##vso[task.uploadsummary]$(Join-Path $OutputPath 'plan.md')"

$t = $result.Totals
'Outcomes: Applied {0}, NoActionRequired {1}, NotGenerated {2}, Failed {3}, Skipped {4}{5} (of {6} approved items)' -f $t.Applied, $t.NoActionRequired, $t.NotGenerated, $t.Failed, $t.Skipped, $(if ($Mode -eq 'Test') { ", would apply $($t.ToApply)" } else { '' }), $t.Items
foreach ($row in @($result.Left)) { "  $($row.Outcome): $($row.Action) $($row.ResourceType) '$($row.Key)'$(if ($row.Reason) { ': ' + $row.Reason })" }

if ($aborted) { throw "The run stopped: $aborted. result.json lists what was done (items not reached are Failed)." }
if ($testFailures.Count -gt 0)
{
    $testFailures | ForEach-Object { Write-Host "##vso[task.logissue type=warning]LCM test did not run cleanly: $(& $protect -Text ([string]$_) -SingleLine)" }
}
if ($Mode -eq 'Test')
{
    "Test only: nothing was written to $TargetTenant. The Apply stage (behind the environment approval) would apply $($t.ToApply) item(s)."
    if ($testFailures.Count -gt 0) { throw "The LCM test failed for: $(& $protect -Text ($testFailures -join ' | ') -SingleLine)" }
}
elseif (-not $result.Complete)
{
    Write-Host '##vso[task.complete result=SucceededWithIssues;]Not every approved item is done: see result.json. Running the same list again only has the rest to do.'
}
else
{
    'Every approved item is Applied or NoActionRequired.'
}
