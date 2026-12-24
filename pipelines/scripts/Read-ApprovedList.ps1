<#
.SYNOPSIS
    Checks an approved list early and tells the pipeline which two export runs to download, and from which tenants.
.DESCRIPTION
    Runs before the export artifacts are downloaded: G9 (default branch, inside approvals\), then the strict format rules of
    Read-PEApprovedList, then that the list is for -TargetTenant (the tenant this pipeline run is set up to change). It sets the pipeline
    variables SOURCE_TENANT and TARGET_TENANT (Dev, PreProd or Prod), SOURCE_RUN and TARGET_RUN (digits only, already validated) and
    SOURCE_ARTIFACT and TARGET_ARTIFACT (<Tenant>Export) that the DownloadPipelineArtifact steps use, and prints what the list holds.
    A list made before tenants could be chosen has no SourceTenant: it is PreProd's.
#>
param
(
    [Parameter(Mandatory)]
    [string]$ListPath,

    # The tenant the pipeline run applies to; the list must be for it.
    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$TargetTenant,

    [string]$ApprovalsRoot = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'approvals'),

    [string]$DefaultBranch = 'main'
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$full = & (Join-Path $PSScriptRoot 'Test-ApprovalLocation.ps1') -ListPath $ListPath -ApprovalsRoot $ApprovalsRoot -DefaultBranch $DefaultBranch
Import-Module (Join-Path $repoRoot 'src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue
$list = Read-PEApprovedList -Path $full

# The slug of a list (lowercase) to the name the pipelines use for the tenant.
$names = @{ dev = 'Dev'; preprod = 'PreProd'; prod = 'Prod' }
# A list made against the Blueprint has no source export (its run is 0): the source is blueprint\Blueprint.json.
$sourceSlug = if ($null -ne $list.PSObject.Properties['SourceTenant']) { [string]$list.SourceTenant } else { 'preprod' }
foreach ($slug in $sourceSlug, [string]$list.Tenant)
{
    if ($slug -ceq 'blueprint' -and $slug -ceq $sourceSlug) { continue }
    if (-not $names.ContainsKey($slug)) { throw "The approved list names the tenant '$slug', which is not one of dev, preprod, prod. Nothing was done." }
}
$source = if ($sourceSlug -ceq 'blueprint') { 'Blueprint' } else { $names[$sourceSlug] }
$target = $names[[string]$list.Tenant]
if ($target -cne $TargetTenant)
{
    throw "The approved list is for tenant '$($list.Tenant)', but this pipeline run applies to $TargetTenant. Run the apply pipeline with the target $target, or pick another list. Nothing was done."
}

"Approved list $(Split-Path $full -Leaf): approved by $($list.ApprovedBy) at $($list.CreatedUtc); $source to $target; $(@($list.Items).Count) item(s)"
@($list.Counts) | ForEach-Object { "  $($_.Action) $($_.Count) $($_.ResourceType)" }
$from = if ($source -eq 'Blueprint') { "Blueprint (saved $($list.Source.ExportedAt))" } else { "$source export run $($list.Source.Run) (exported $($list.Source.ExportedAt))" }
"$from; $target export run $($list.Target.Run) (exported $($list.Target.ExportedAt))"
Write-Host "##vso[task.setvariable variable=SOURCE_TENANT]$source"
Write-Host "##vso[task.setvariable variable=TARGET_TENANT]$target"
Write-Host "##vso[task.setvariable variable=SOURCE_RUN]$($list.Source.Run)"
Write-Host "##vso[task.setvariable variable=TARGET_RUN]$($list.Target.Run)"
Write-Host "##vso[task.setvariable variable=SOURCE_ARTIFACT]${source}Export"
Write-Host "##vso[task.setvariable variable=TARGET_ARTIFACT]${target}Export"
