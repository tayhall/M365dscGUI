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
    [string]$SourceExportPath = '',

    # Instead of a source export: blueprint\Blueprint.json, with the target tenant's token values (Get-PETokenMap). The report is then
    # the target against the Blueprint.
    [string]$BlueprintPath = '',
    [System.Collections.IDictionary]$ConfigValues = @{},
    # With -BlueprintPath: the report also has the Edit Blueprint screen (give it only for the tenant the Blueprint is taken from).
    [switch]$BlueprintEdit,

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
    [string[]]$CompleteWorkload = @((Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\src\PolicyEngine\Data\Workloads.psd1')).Workloads | Where-Object { $_.Default } | ForEach-Object { $_.Prefix })
)

$ErrorActionPreference = 'Stop'
# The module writes timestamped progress lines (Write-PEProgress) for the long steps: a pipeline log is otherwise silent until they end.
$env:PE_PROGRESS = '1'
function Write-Step { param ([string]$Message) Write-Host ('[{0:HH:mm:ss}] {1}' -f [datetime]::Now, $Message) }
Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue

$useBlueprint = [bool]$BlueprintPath
if (-not $useBlueprint -and -not ($SourceExportPath -and $SourceRun)) { throw 'Give -SourceExportPath and -SourceRun, or -BlueprintPath.' }
foreach ($path in @($SourceExportPath, $TargetExportPath) | Where-Object { $_ })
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
    $blueprintArguments = @{}
    $sourceArguments = @{ SourceExportPath = $SourceExportPath; SourceTenantDomain = $SourceTenantDomain }
    if ($useBlueprint)
    {
        $loaded = Get-PEBlueprintState -Path $BlueprintPath -Map $ConfigValues
        $sourceArguments = @{ SourceState = $loaded.State; SourceTenantDomain = 'blueprint.invalid' }
        $integrity = Test-PEExportComplete -Path $TargetExportPath
        $warnings = @()
        if (-not $integrity.LogPresent) { $warnings += 'the export has no export.log, so what it failed to read cannot be told' }
        if (@($integrity.Shortfalls).Count) { $warnings += "Graph returned fewer items than it reported ($(@($integrity.Shortfalls).Count) time(s)), so the export may not hold everything" }
        $blueprintArguments = @{ Warning = $warnings; BlueprintMode = $true; MustBeEmpty = @($loaded.State.Meta.MustBeEmpty); Unresolved = $loaded.Unresolved }
        $SourceTenant = 'blueprint'
        $SourceLabel = 'Blueprint'
    }
    $comparison = Invoke-PEExportComparison @sourceArguments -TargetExportPath $TargetExportPath `
        -TargetTenantDomain $TargetTenantDomain -DataRoot $work -CompleteWorkload $CompleteWorkload -WarningAction SilentlyContinue

    $targetState = New-PEStateFromExport -Path (Resolve-Path -LiteralPath $TargetExportPath).ProviderPath -AllowMissingLog -WarningAction SilentlyContinue
    $source = if ($useBlueprint)
    {
        @{ Run = '0'; ExportedAt = [string]$comparison.SourceState.Meta.ExportedAt
            Fingerprint = $(if (Test-Path -LiteralPath $BlueprintPath) { Get-PEBlueprintFingerprint -Path $BlueprintPath -TokenMap $ConfigValues } else { '0' * 64 }) }
    }
    else { @{ Run = $SourceRun; ExportedAt = [string]$comparison.SourceState.Meta.ExportedAt; Fingerprint = (Get-PEExportFingerprint -Path $SourceExportPath) } }
    $target = @{ Run = $TargetRun; ExportedAt = [string]$targetState.Meta.ExportedAt; Fingerprint = (Get-PEExportFingerprint -Path $TargetExportPath) }

    Write-Step 'Drift report: asking the engine which items can be approved.'
    $data = Get-PEDriftReportData -Comparison $comparison -Tenant $Tenant -SourceTenant $SourceTenant -Source $source -Target $target -SourceLabel $SourceLabel -TargetLabel $TargetLabel -ReadOnlyReason $ReadOnlyReason @blueprintArguments
    if ($useBlueprint -and $BlueprintEdit)
    {
        Write-Step 'Drift report: listing what can be picked for the Blueprint.'
        $file = Read-PEBlueprintFile -Path $BlueprintPath
        $candidates = @(Get-PEBlueprintCandidate -Blueprint $file -Target $targetState -Map $ConfigValues | ForEach-Object {
                [ordered]@{
                    Id = $_.Id; ResourceType = $_.ResourceType; Key = $_.Key; Workload = $_.Workload; InBlueprint = $_.InBlueprint; Changed = $_.Changed; Blocked = $_.Blocked
                    Needs = @($_.Needs); BlueprintNeeds = @($_.BlueprintNeeds); Missing = @($_.Missing)
                    Blueprint = $(if ($_.Record) { $_.Record.Properties }); Tenant = $(if ($_.TargetRecord) { $_.TargetRecord.Properties })
                }
            })
        $data | Add-Member -NotePropertyName BlueprintEdit -NotePropertyValue ([ordered]@{
                Meta = [ordered]@{ ModuleVersion = $data.Meta.ModuleVersion; SourceTenant = $TargetLabel; MustBeEmpty = @($file.Meta.MustBeEmpty)
                    EmptyTypes = @(Get-PEBlueprintEmptyType -Blueprint $file -ReadType @($targetState.Meta.ReadTypes) -Candidate $candidates) }
                Candidates = $candidates
            })
    }
    Write-Step 'Drift report: writing the HTML.'
    New-PEDriftReportHtml -Data $data -Path $report -Title "Drift report: $SourceLabel to $TargetLabel" | Out-Null
    Write-Step 'Drift report: done.'
    $approvable = @($data.Items | Where-Object Approvable).Count
    $coverage = $data.Coverage
    if ($data.Compliance)
    {
        # The pipeline adds this to summary.json.
        $drift = $data.Totals.Missing + $data.Totals.Different + $data.Totals.OnlyTarget + $data.Totals.Other
        @{ Compliance = $data.Compliance; Drift = $drift } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutputPath 'compliance.json') -Encoding utf8
    }
    if ($data.Compliance) { "Blueprint: $($data.Compliance.Matching) of $($data.Compliance.BlueprintItems) item(s) match$(if ($null -ne $data.Compliance.Percent) { " ($($data.Compliance.Percent)%)" }), $($data.Compliance.Extras) extra(s) in security areas, $($data.Compliance.NotAssessed) not assessed" }
    if ($data.Compliance) { foreach ($warning in $data.Compliance.Warnings) { "Blueprint: not the whole picture: $warning" } }
    "Drift report: $(@($data.Items | Where-Object { -not $_.Suppressed -and -not $_.NotCompared -and -not $_.Information }).Count) drift items, $approvable approvable; $($data.Totals.Suppressed) suppressed as expected differences; $($coverage.TypesNotCompared) of $($coverage.TypesSeen) types not compared ($report)"
}
finally
{
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
