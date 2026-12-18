<#
.SYNOPSIS
    Builds drift-report.html: the PreProd export against the Dev export, as one self-contained page in which a reviewer ticks the items to apply.
.DESCRIPTION
    Built for pipelines (no GUI, no worker, nothing is sent anywhere). Thin wrapper over the PolicyEngine module: Invoke-PEExportComparison
    (the engine's comparison, the same one tools\Invoke-PEPipelineCompare.ps1 uses), Get-PEExportFingerprint, Get-PEDriftReportData and
    New-PEDriftReportHtml. The page lets a reviewer tick individual items and download approved.json, the approved list that the approved-apply
    pipeline reads. Writes only -OutputPath\drift-report.html; the comparison's scratch folder is removed.
.EXAMPLE
    pwsh -NoProfile -File tools\New-PEDriftReport.ps1 -SourceExportPath preprod -TargetExportPath dev -TargetTenantDomain contoso-dev.onmicrosoft.com -OutputPath out -SourceRun 1201 -TargetRun 1202
#>
param
(
    # Folders holding export.ps1 (and export.log): PreProd (what Dev should look like) and Dev.
    [Parameter(Mandatory)]
    [string]$SourceExportPath,

    [Parameter(Mandatory)]
    [string]$TargetExportPath,

    # Dev's domain, for example contoso-dev.onmicrosoft.com (differences that are only the tenant's own name are ignored).
    [Parameter(Mandatory)]
    [string]$TargetTenantDomain,

    # The domain of the source export's tenant when it is another tenant than the target: properties that belong to one tenant (ObjectID, AppId, ...)
    # are then not differences. Leave it out for two exports of the same tenant (Tenant changes).
    [string]$SourceTenantDomain = '',
    [Parameter(Mandatory)]
    [string]$OutputPath,

    # The Azure DevOps run ids of the two export runs, recorded in the approved list so Apply can fetch the very same exports.
    [Parameter(Mandatory)]
    [ValidatePattern('\A\d{1,12}\z')]
    [string]$SourceRun,

    [Parameter(Mandatory)]
    [ValidatePattern('\A\d{1,12}\z')]
    [string]$TargetRun,

    # The tenant slug written into the approved list (lowercase letters, digits, hyphen), and plain-text names for the two sides in the page.
    [ValidatePattern('\A[a-z0-9][a-z0-9-]{0,39}\z')]
    [string]$Tenant = 'dev',

    # The tenant slug of the source export, written into the approved list so Apply fetches the right export.
    [ValidatePattern('\A[a-z0-9][a-z0-9-]{0,39}\z')]
    [string]$SourceTenant = 'preprod',

    [ValidatePattern('\A[\w .()-]{1,40}\z')]
    [string]$SourceLabel = 'PreProd',

    [ValidatePattern('\A[\w .()-]{1,40}\z')]
    [string]$TargetLabel = 'Dev',

    # Makes every drift item not approvable, with this reason (a comparison that can never be applied: the report is then read-only).
    [string]$ReadOnlyReason = '',

    # Workload prefixes (Data\Workloads.psd1) whose Dev export is complete, so an empty type there is really empty.
    [string[]]$CompleteWorkload = @('AAD', 'Intune', 'EXO', 'Teams')
)

$ErrorActionPreference = 'Stop'
# The module writes timestamped progress lines (Write-PEProgress) for the long steps: a pipeline log is otherwise silent until they end.
$env:PE_PROGRESS = '1'
function Write-Step { param ([string]$Message) Write-Host ('[{0:HH:mm:ss}] {1}' -f [datetime]::Now, $Message) }
Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue

foreach ($path in $SourceExportPath, $TargetExportPath)
{
    if (-not (Test-Path -LiteralPath (Join-Path $path 'export.ps1'))) { throw "No export.ps1 in $path" }
}
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
$OutputPath = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
$report = Join-Path $OutputPath 'drift-report.html'
if (Test-Path -LiteralPath $report) { throw "$report already exists; it is not overwritten." }

$work = Join-Path $OutputPath ('.report-work-' + [guid]::NewGuid().ToString('N'))
try
{
    Write-Step 'Drift report: comparing the exports.'
    $comparison = Invoke-PEExportComparison -SourceExportPath $SourceExportPath -TargetExportPath $TargetExportPath `
        -TargetTenantDomain $TargetTenantDomain -SourceTenantDomain $SourceTenantDomain -DataRoot $work -CompleteWorkload $CompleteWorkload -WarningAction SilentlyContinue

    $targetState = New-PEStateFromExport -Path (Resolve-Path -LiteralPath $TargetExportPath).ProviderPath -AllowMissingLog -WarningAction SilentlyContinue
    $source = @{ Run = $SourceRun; ExportedAt = [string]$comparison.SourceState.Meta.ExportedAt; Fingerprint = (Get-PEExportFingerprint -Path $SourceExportPath) }
    $target = @{ Run = $TargetRun; ExportedAt = [string]$targetState.Meta.ExportedAt; Fingerprint = (Get-PEExportFingerprint -Path $TargetExportPath) }

    Write-Step 'Drift report: asking the engine which items can be approved.'
    $data = Get-PEDriftReportData -Comparison $comparison -Tenant $Tenant -SourceTenant $SourceTenant -Source $source -Target $target -SourceLabel $SourceLabel -TargetLabel $TargetLabel -ReadOnlyReason $ReadOnlyReason
    Write-Step 'Drift report: writing the HTML.'
    New-PEDriftReportHtml -Data $data -Path $report -Title "Drift report: $SourceLabel to $TargetLabel" | Out-Null
    Write-Step 'Drift report: done.'
    $approvable = @($data.Items | Where-Object Approvable).Count
    $coverage = $data.Coverage
    "Drift report: $(@($data.Items | Where-Object { -not $_.Suppressed -and -not $_.NotCompared }).Count) drift items, $approvable approvable; $($data.Totals.Suppressed) suppressed as expected differences; $($coverage.TypesNotCompared) of $($coverage.TypesSeen) types not compared ($report)"
}
finally
{
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
