<#
.SYNOPSIS
    Compares two tenants' exports and builds the drift report and the configuration text. The whole compare step.
.DESCRIPTION
    Read-only: it reads two export folders and writes files. It reads no certificate, signs in to nothing and compiles nothing (the approved
    apply builds the MOF files itself, with the target's Writer certificate). The target's TenantDomain comes from pipelines\config\<Tenant>.psd1.
    The comparison itself is tools\Invoke-PEPipelineCompare.ps1.
#>
param
(
    # The tenant the Blueprint is taken from: only its report has the Edit Blueprint screen.
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$BlueprintSourceTenant = 'Prod',

    # Not used when -SourceTenant is Blueprint.
    [string]$SourceExportPath = '',

    [Parameter(Mandatory)]
    [string]$TargetExportPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    # Workloads whose exports are complete, comma separated, for example AAD,Intune,EXO,Teams.
    # Not given: what -Workload means (Full: every default workload of Data\Workloads.psd1; one workload: just that one).
    [ValidatePattern('\A[A-Za-z0-9,]*\z')]
    [string]$CompleteWorkloads = 'AAD,Intune,EXO,Teams',

    # Names of the two export runs this comparison used, recorded in summary.json so Apply can show them.
    [Alias('SourceRun')]
    [ValidatePattern('\A[\w .#()-]{0,100}\z')]
    [string]$PreProdRun = '',

    [Alias('TargetRun')]
    [ValidatePattern('\A[\w .#()-]{0,100}\z')]
    [string]$DevRun = '',

    # The two tenants compared: the target is brought in line with the source. Any pair gives an approvable report.
    [ValidateSet('Dev', 'PreProd', 'Prod', 'Blueprint')]
    [string]$SourceTenant = 'PreProd',

    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$TargetTenant = 'Dev',

    # Which export series was compared: Full, or one workload prefix (AAD, Intune, EXO, Teams, SC). A single workload is the only complete one
    # (the ticked boxes are ignored), because an export of one workload says nothing about the others.
    [ValidatePattern('\A[A-Za-z0-9]{1,20}\z')]
    [string]$Workload = 'Full',

    # Test hooks (refused unless PE_TEST_HOOKS is 1, which the pipeline never sets): the config folder and the tools.
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..\config'),
    [string]$CompareTool = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\Invoke-PEPipelineCompare.ps1'),
    [string]$ReportTool = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\New-PEDriftReport.ps1'),
    [string]$BlueprintPath = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'blueprint\Blueprint.json')
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$usedHooks = @('ConfigPath', 'CompareTool', 'ReportTool', 'BlueprintPath' | Where-Object { $PSBoundParameters.ContainsKey($_) })
if ($usedHooks.Count -gt 0 -and $env:PE_TEST_HOOKS -ne '1')
{
    throw "The parameter(s) $($usedHooks -join ', ') are test hooks and are only accepted when PE_TEST_HOOKS is 1. Nothing was done."
}
if ($SourceTenant -eq $TargetTenant)
{
    throw "Compare needs two different tenants (both are $SourceTenant). To see what changed in one tenant between two of its own exports, use the Tenant changes pipeline."
}

# The workload picker alone decides which workloads are complete, as it decides what an export takes: Full is every default workload,
# one workload is just that one (an export of one workload says nothing about the others). A typed -CompleteWorkloads wins.
if (-not $PSBoundParameters.ContainsKey('CompleteWorkloads'))
{
    $CompleteWorkloads = & (Join-Path $PSScriptRoot 'Resolve-WorkloadChoice.ps1') -Choice $Workload
}

# Any pair of tenants: the target is whichever tenant is chosen as To, brought in line with From. Only its domain is needed: the comparison
# reads the two exports and signs in to nothing.
$target = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $TargetTenant -Require TenantDomain -ConfigPath $ConfigPath
$useBlueprint = $SourceTenant -eq 'Blueprint'
if ($useBlueprint)
{
    # The Blueprint's tokens are filled from the target's own config; there is no source export or source tenant.
    Import-Module (Join-Path $repoRoot 'src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue
    $sourceArguments = @{ BlueprintPath = $BlueprintPath; ConfigValues = (Get-PETokenMap -Config $target) }
    if (-not (Test-Path -LiteralPath $BlueprintPath)) { Write-Host "There is no $BlueprintPath yet: everything in the tenant is shown as information." }
}
else
{
    if (-not $SourceExportPath) { throw '-SourceExportPath is needed when the source is a tenant.' }
    # The source is another tenant: the engine needs its domain to know that, so ids that belong to one tenant are not shown as differences.
    $source = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $SourceTenant -Require TenantDomain -ConfigPath $ConfigPath
    $sourceArguments = @{ SourceExportPath = $SourceExportPath; SourceTenantDomain = $source.TenantDomain }
}
# A failure is put in the artifact (compare-error.txt) as well as the log, so the published DriftReport says why it is incomplete.
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
try
{
    & $CompareTool `
        @sourceArguments -TargetExportPath $TargetExportPath -OutputPath $OutputPath `
        -TargetTenantDomain $target.TenantDomain -CompleteWorkload $CompleteWorkloads -SplitByType -ConfigurationFolder Configurations
}
        catch
{
    $detail = ($_ | Out-String).Trim()
    Set-Content -LiteralPath (Join-Path $OutputPath 'compare-error.txt') -Value $detail -Encoding utf8
    Write-Host "##vso[task.logissue type=error]The comparison failed: $((([string]$_.Exception.Message) -split "`r?`n")[0])"
    Write-Host $detail
    exit 1
}
$issues = $false
$summaryPath = Join-Path $OutputPath 'summary.json'
$summary = Get-Content $summaryPath -Raw | ConvertFrom-Json
$summary | Add-Member -NotePropertyName GeneratedAtUtc -NotePropertyValue ([datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm')) -Force
$summary | Add-Member -NotePropertyName Workload -NotePropertyValue $Workload -Force
$summary | Add-Member -NotePropertyName SourceTenant -NotePropertyValue $SourceTenant -Force
$summary | Add-Member -NotePropertyName TargetTenant -NotePropertyValue $TargetTenant -Force
$summary | Add-Member -NotePropertyName SourceExportRun -NotePropertyValue $(if ($PreProdRun) { $PreProdRun } else { '(unknown)' }) -Force
$summary | Add-Member -NotePropertyName TargetExportRun -NotePropertyValue $(if ($DevRun) { $DevRun } else { '(unknown)' }) -Force
# The names the Apply pipelines read until they move to SourceExportRun / TargetExportRun.
$summary | Add-Member -NotePropertyName PreProdExportRun -NotePropertyValue $summary.SourceExportRun -Force
$summary | Add-Member -NotePropertyName DevExportRun -NotePropertyValue $summary.TargetExportRun -Force
$summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $summaryPath -Encoding utf8

# The HTML drift report: tick the items to apply, download approved.json. It records the two export run ids so Apply can fetch the very same
# exports, so without numeric run ids (a manual run outside the pipeline) it is not built.
if (($useBlueprint -or $PreProdRun -match '\A\d{1,12}\z') -and $DevRun -match '\A\d{1,12}\z')
{
    # The report is an extra: if it cannot be built, the comparison, the configurations and the MOF files above are still good.
    Write-Host ('[{0:HH:mm:ss}] Building drift-report.html.' -f [datetime]::Now)
    try
    {
        if ($useBlueprint)
        {
            if ($TargetTenant -eq $BlueprintSourceTenant) { $sourceArguments['BlueprintEdit'] = $true }
            & $ReportTool `
                @sourceArguments -TargetExportPath $TargetExportPath -OutputPath $OutputPath `
                -TargetTenantDomain $target.TenantDomain -CompleteWorkload $CompleteWorkloads -TargetRun $DevRun `
                -Tenant $TargetTenant.ToLowerInvariant() -TargetLabel $TargetTenant
        }
        else
        {
            & $ReportTool `
                -SourceExportPath $SourceExportPath -TargetExportPath $TargetExportPath -OutputPath $OutputPath `
                -TargetTenantDomain $target.TenantDomain -SourceTenantDomain $source.TenantDomain -CompleteWorkload $CompleteWorkloads -SourceRun $PreProdRun -TargetRun $DevRun `
                -Tenant $TargetTenant.ToLowerInvariant() -SourceTenant $SourceTenant.ToLowerInvariant() -SourceLabel $SourceTenant -TargetLabel $TargetTenant
        }
        # Against the Blueprint, what counts as drift is the report's rule (extras outside the security areas are information).
        $compliancePath = Join-Path $OutputPath 'compliance.json'
        if ($useBlueprint -and (Test-Path -LiteralPath $compliancePath))
        {
            $result = Get-Content -LiteralPath $compliancePath -Raw | ConvertFrom-Json
            $summary | Add-Member -NotePropertyName Compliance -NotePropertyValue $result.Compliance -Force
            $summary.DriftOpen = $result.Drift
            $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $summaryPath -Encoding utf8
        }
    }
    catch
    {
        $reason = (([string]$_.Exception.Message) -split "`r?`n")[0]
        Write-Host "##vso[task.logissue type=warning]drift-report.html was not built: $reason"
        $issues = $true
    }
}
else
{
    Write-Host 'The export run ids are not numeric, so drift-report.html was not built (it needs them to pin the exports).'
}
Write-Host "##vso[task.logissue type=warning]Drift: $($summary.DriftOpen) open, $($summary.Suppressed) suppressed as expected differences, $($summary.NotCompared) type(s) not compared (gaps); $($summary.Manual) item(s) need manual action."
if (@($summary.Problems | Where-Object { $_ }).Count -gt 0) { $issues = $true }
if ($issues)
{
    # The outputs that were written are good and are published; the run is marked so the gaps (summary.json Problems, the warnings above) are seen.
    Write-Host '##vso[task.complete result=SucceededWithIssues;]Part of the comparison output could not be built; see the warnings and summary.json Problems.'
}
