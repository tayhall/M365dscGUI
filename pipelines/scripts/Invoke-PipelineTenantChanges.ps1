<#
.SYNOPSIS
    Compares a tenant's previous export with its latest export and builds the report and the revert and promote configurations. The whole
    tenant-changes step.
.DESCRIPTION
    Read-only: it reads two export folders and writes files; it reads no certificate and compiles nothing. The tenant's domain comes from
    pipelines\config\<Tenant>.psd1. The comparison itself is tools\Invoke-PETenantChanges.ps1. The run is renamed to what it compared.
#>
param
(
    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$Tenant,

    [Parameter(Mandatory)]
    [string]$PreviousExportPath,

    [Parameter(Mandatory)]
    [string]$LatestExportPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    [Parameter(Mandatory)]
    [ValidatePattern('\A\d{1,12}\z')]
    [string]$PreviousRun,

    [Parameter(Mandatory)]
    [ValidatePattern('\A\d{1,12}\z')]
    [string]$LatestRun,

    [Parameter(Mandatory)]
    [ValidatePattern('\A[\w .()-]{1,40}\z')]
    [string]$PreviousName,

    [Parameter(Mandatory)]
    [ValidatePattern('\A[\w .()-]{1,40}\z')]
    [string]$LatestName,

    # Which export series was compared: Full or one workload. Only that workload is compared, so a component that was not exported is not
    # reported as unchecked.
    [string]$Workload = 'Full',

    # For tests: another config folder and the tool.
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..\config'),
    [string]$ToolPath = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\Invoke-PETenantChanges.ps1')
)

$ErrorActionPreference = 'Stop'
$config = & (Join-Path $PSScriptRoot 'Get-PipelineConfig.ps1') -Environment $Tenant -Require TenantDomain -ConfigPath $ConfigPath
$completeWorkloads = & (Join-Path $PSScriptRoot 'Resolve-WorkloadChoice.ps1') -Choice $Workload

$arguments = @{
    Tenant = $Tenant; PreviousExportPath = $PreviousExportPath; LatestExportPath = $LatestExportPath; TargetTenantDomain = $config.TenantDomain
    OutputPath = $OutputPath; PreviousRun = $PreviousRun; LatestRun = $LatestRun; PreviousName = $PreviousName; LatestName = $LatestName
    CompleteWorkload = $completeWorkloads
}
# The repo's noise rules apply here too: what they hide in a comparison of two tenants is not a change in one tenant either.
$noiseFile = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'noise\noise-rules.json'
if (Test-Path -LiteralPath $noiseFile) { $arguments += @{ NoiseRulePath = $noiseFile } }
& $ToolPath @arguments

# The run states what it compared ('>' is not allowed in a run name).
Write-Host "##vso[build.updatebuildnumber]$Tenant $Workload changes $PreviousName to $LatestName"
$summary = Get-Content -LiteralPath (Join-Path $OutputPath "$Tenant\summary.json") -Raw | ConvertFrom-Json
# A warning marks the run as needing a look: only when something changed.
if ([int]$summary.Revert.OpenFindings -gt 0 -or [int]$summary.Promote.OpenFindings -gt 0)
{
    Write-Host "##vso[task.logissue type=warning]Changes: $($summary.Revert.OpenFindings) open ($($summary.Revert.ByKind)); $($summary.Revert.Manual) item(s) need manual action."
}
