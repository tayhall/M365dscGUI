<#
.SYNOPSIS
    Compares the PreProd export with the Dev export and builds the drift report, configurations and MOF files. The whole compare step.
.DESCRIPTION
    Dev's identifiers come from pipelines\config\Dev.psd1; the Writer certificate's thumbprint is read from Key Vault (nothing is imported)
    and compiled into the MOFs. The comparison itself is tools\Invoke-PEPipelineCompare.ps1. Run it from an AzurePowerShell task.
#>
param
(
    [Parameter(Mandatory)]
    [string]$SourceExportPath,

    [Parameter(Mandatory)]
    [string]$TargetExportPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    [ValidateSet('Combined', 'PerWorkload')]
    [string]$MofLayout = 'Combined',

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

    # The two tenants compared: the target is brought in line with the source. Any pair builds MOF files and an approvable report, using the
    # target's Writer app.
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$SourceTenant = 'PreProd',

    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$TargetTenant = 'Dev',

    # Which export series was compared: Full, or one workload prefix (AAD, Intune, EXO, Teams, SC). A single workload is the only complete one
    # (the ticked boxes are ignored), because an export of one workload says nothing about the others.
    [ValidatePattern('\A[A-Za-z0-9]{1,20}\z')]
    [string]$Workload = 'Full',

    # Test hooks (refused unless PE_TEST_HOOKS is 1, which the pipeline never sets): the config folder and the scripts that touch tenants.
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..\config'),
    [string]$ConnectScript = (Join-Path $PSScriptRoot 'Connect-PipelineTenant.ps1'),
    [string]$CompareTool = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\Invoke-PEPipelineCompare.ps1'),
    [string]$ReportTool = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\New-PEDriftReport.ps1')
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$usedHooks = @('ConfigPath', 'ConnectScript', 'CompareTool', 'ReportTool' | Where-Object { $PSBoundParameters.ContainsKey($_) })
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

# Any pair of tenants: the target is whichever tenant is chosen as To, brought in line with From. The target's Writer app (its config file and
# Key Vault certificate) is what the generated configuration is compiled with; the approval gate of the tenant is an Azure DevOps environment.
$target = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $TargetTenant -Require TenantDomain, WriterAppId -ConfigPath $ConfigPath
# The Exchange organization name is the tenant's onmicrosoft.com domain unless the config file says otherwise.
$organizationName = if ($target.OrganizationName -and $target.OrganizationName -notmatch 'CHANGE-ME') { $target.OrganizationName } else { $target.TenantDomain }
$thumbprint = & $ConnectScript -Environment $TargetTenant -Role Writer -ThumbprintOnly

& $CompareTool `
    -SourceExportPath $SourceExportPath -TargetExportPath $TargetExportPath -OutputPath $OutputPath `
    -TargetTenantDomain $target.TenantDomain -CompleteWorkload $CompleteWorkloads -MofLayout $MofLayout `
    -Compile -ApplicationId $target.WriterAppId -CertificateThumbprint $thumbprint -OrganizationName $organizationName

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
if ($PreProdRun -match '\A\d{1,12}\z' -and $DevRun -match '\A\d{1,12}\z')
{
    # The report is an extra: if it cannot be built, the comparison, the configurations and the MOF files above are still good.
    try
    {
        & $ReportTool `
            -SourceExportPath $SourceExportPath -TargetExportPath $TargetExportPath -OutputPath $OutputPath `
            -TargetTenantDomain $target.TenantDomain -CompleteWorkload $CompleteWorkloads -SourceRun $PreProdRun -TargetRun $DevRun `
            -Tenant $TargetTenant.ToLowerInvariant() -SourceTenant $SourceTenant.ToLowerInvariant() -SourceLabel $SourceTenant -TargetLabel $TargetTenant
    }
    catch
    {
        $reason = (([string]$_.Exception.Message) -split "`r?`n")[0]
        Write-Host "##vso[task.logissue type=warning]drift-report.html was not built: $reason"
    }
}
else
{
    Write-Host 'The export run ids are not numeric, so drift-report.html was not built (it needs them to pin the exports).'
}
Write-Host "##vso[task.logissue type=warning]Drift: $($summary.OpenFindings) open ($($summary.ByKind)); $($summary.Manual) item(s) need manual action."
