<#
.SYNOPSIS
    Writes the pipeline YAML with your environment values filled in, ready to copy into Azure DevOps.
.DESCRIPTION
    The pipelines\*.yaml.template files hold tokens such as __POOL__ instead of real values. This reads pipeline.settings.psd1 (git-ignored;
    start from pipeline.settings.example.psd1), replaces every token and writes the real pipelines\*.yaml next to the templates. Azure DevOps
    does not list the .template files when you pick an existing YAML file, only the generated ones. It stops if a required setting is
    missing or a token is left over, and it never deletes anything.
.EXAMPLE
    pwsh -NoProfile -File pipelines\scripts\New-PipelineYaml.ps1
#>
param
(
    [string]$SettingsPath = (Join-Path $PSScriptRoot '..\pipeline.settings.psd1'),
    [string]$OutputPath = (Join-Path $PSScriptRoot '..'),
    # The one list of workloads (Prefix, Name, Default); the export and compare pipelines get one checkbox per entry.
    [string]$WorkloadsPath = (Join-Path $PSScriptRoot '..\..\src\PolicyEngine\Data\Workloads.psd1')
)

$ErrorActionPreference = 'Stop'
$pipelines = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath

# Setting name -> token in the YAML.
$tokens = [ordered]@{
    Pool                    = '__POOL__'
    # Optional: a pool of its own for the PreProd / Prod tenant (left out, Pool is used).
    PreProdPool             = '__PREPROD_POOL__'
    ProdPool                = '__PROD_POOL__'
    DevServiceConnection    = '__DEV_SERVICE_CONNECTION__'
    PreProdServiceConnection = '__PREPROD_SERVICE_CONNECTION__'
    # Prod is optional: setting ProdServiceConnection turns it on (Export-Prod.yaml is written and Prod is offered in the pickers).
    ProdServiceConnection   = '__PROD_SERVICE_CONNECTION__'
    ExportProdPipeline      = '__EXPORT_PROD_PIPELINE__'
    RepoFolder              = '__REPO_FOLDER__'
    DevEnvironment          = '__DEV_ENVIRONMENT__'
    # Optional: the environment (with the approval gate) of the PreProd / Prod target of the approved apply.
    PreProdEnvironment      = '__PREPROD_ENVIRONMENT__'
    ProdEnvironment         = '__PROD_ENVIRONMENT__'
    ExportPreProdPipeline   = '__EXPORT_PREPROD_PIPELINE__'
    ExportDevPipeline       = '__EXPORT_DEV_PIPELINE__'
    ComparePipeline         = '__COMPARE_PIPELINE__'
    TenantChangesPipeline   = '__TENANT_CHANGES_PIPELINE__'
    DefaultBranch           = '__DEFAULT_BRANCH__'
    # Optional: the branch each approved apply runs from and reads its list from (left out, DefaultBranch). Used only by Apply-Approved-<Target>.yaml.
    DevBranch               = '__DEV_BRANCH__'
    PreProdBranch           = '__PREPROD_BRANCH__'
    ProdBranch              = '__PROD_BRANCH__'
    # Optional: the ADO repository that holds dscthreat. Setting it turns on Security-Check.yaml.
    DscThreatRepo           = '__DSCTHREAT_REPO__'
}
$defaults = @{
    RepoFolder            = 'M365dscGUI'
    DevEnvironment        = 'm365-dev'
    PreProdEnvironment    = 'm365-preprod'
    ProdEnvironment       = 'm365-prod'
    ExportPreProdPipeline = 'M365DSC - Export PreProd tenant'
    ExportDevPipeline     = 'M365DSC - Export Dev tenant'
    ExportProdPipeline    = 'M365DSC - Export Prod tenant'
    ComparePipeline       = 'M365DSC - Compare PreProd to Dev and build MOFs'
    TenantChangesPipeline = 'M365DSC - Tenant changes'
    DefaultBranch         = 'main'
}

if (-not (Test-Path -LiteralPath $SettingsPath))
{
    throw "No settings file at $SettingsPath. Copy pipelines\pipeline.settings.example.psd1 to pipelines\pipeline.settings.psd1 and fill it in."
}
$settings = Import-PowerShellDataFile -Path $SettingsPath
# Earlier versions of this file also held the tenant identifiers. They now live in pipelines\config\<Environment>.psd1, read at run time.
$moved = @($settings.Keys | Where-Object { $_ -match '^(Dev|PreProd)(TenantDomain|OrganizationName|KeyVault|ShortName|ReaderAppId|WriterAppId|ReaderCertSecret|WriterCertSecret|WriterThumbprint)$' })
if ($moved) { Write-Warning "Ignored (these now belong in pipelines\config\Dev.psd1 / PreProd.psd1, and you can delete them here): $($moved -join ', ')" }
# The export pipeline ids are no longer settings: the pipelines find the two export pipelines by name at run time.
$ids = @($settings.Keys | Where-Object { $_ -in 'ExportPreProdPipelineId', 'ExportDevPipelineId' })
if ($ids) { Write-Warning "Ignored (the pipelines now find the export pipelines by name, so the ids are not needed; delete them here): $($ids -join ', ')" }
$kept = @{}
foreach ($key in $settings.Keys) { if ($key -notin $moved -and $key -notin $ids) { $kept[$key] = $settings[$key] } }
# Earlier versions had one ServiceConnection for both tenants. It still works as the default for whichever of the two is not set.
if ($kept.ContainsKey('ServiceConnection'))
{
    foreach ($specific in 'DevServiceConnection', 'PreProdServiceConnection') { if (-not $kept.ContainsKey($specific)) { $kept[$specific] = $kept['ServiceConnection'] } }
    Write-Warning 'ServiceConnection (one for both tenants) is used for any tenant without its own DevServiceConnection / PreProdServiceConnection.'
    $kept.Remove('ServiceConnection')
}
$settings = $kept
# Optional, not a token: the Azure PowerShell (Az) version the AzurePowerShell task uses. Left out, the task takes the newest on the agent.
$azVersion = if ($settings.ContainsKey('AzurePowerShellVersion')) { [string]$settings['AzurePowerShellVersion'] } else { '' }
if ($azVersion -and $azVersion -cnotmatch '\A\d{1,3}\.\d{1,3}\.\d{1,3}\z') { throw "AzurePowerShellVersion must be an Az version such as 15.2.0 (the number of the Az module set, not Az.Accounts), or left out for the newest on the agent." }
$settings.Remove('AzurePowerShellVersion')
# Optional, not a token: a Microsoft-hosted image (for example windows-latest). When set, every pipeline uses `pool: vmImage:` and Pool / PreProdPool / ProdPool are not needed.
$vmImage = if ($settings.ContainsKey('VmImage')) { [string]$settings['VmImage'] } else { '' }
if ($vmImage -and $vmImage -cnotmatch '\A[A-Za-z0-9._-]{1,60}\z') { throw "VmImage must be a hosted image name such as windows-latest or windows-2022." }
$settings.Remove('VmImage')
if ($vmImage)
{
    foreach ($poolSetting in 'Pool', 'PreProdPool', 'ProdPool') { if ($settings.ContainsKey($poolSetting)) { throw "$poolSetting and VmImage are both set: use VmImage (Microsoft-hosted) or the pool settings (your own agents), not both." } }
    $settings['Pool'] = $vmImage
}
# Optional, not a token: the tenant the Blueprint is taken from (its Blueprint comparison has the Edit Blueprint screen). Left out, the
# compare script's own default (Prod) applies.
$blueprintSource = if ($settings.ContainsKey('BlueprintSourceTenant')) { [string]$settings['BlueprintSourceTenant'] } else { '' }
if ($blueprintSource -and $blueprintSource -cnotin 'Dev', 'PreProd', 'Prod') { throw 'BlueprintSourceTenant must be Dev, PreProd or Prod.' }
$settings.Remove('BlueprintSourceTenant')
$unknown = @($settings.Keys | Where-Object { -not $tokens.Contains($_) })
if ($unknown) { throw "Unknown setting(s): $($unknown -join ', '). Known: $($tokens.Keys -join ', ')." }

$prodEnabled = $settings.ContainsKey('ProdServiceConnection') -and -not [string]::IsNullOrWhiteSpace([string]$settings['ProdServiceConnection'])
$values = @{}
$problems = @()
foreach ($name in $tokens.Keys)
{
    if ($name -in 'ProdServiceConnection', 'ExportProdPipeline', 'ProdEnvironment' -and -not $prodEnabled) { continue }
    if ($name -eq 'DscThreatRepo' -and -not $settings.ContainsKey($name)) { continue }
    # The tenant pools fall back to Pool.
    if ($name -in 'PreProdPool', 'ProdPool' -and -not ($settings.ContainsKey($name) -and -not [string]::IsNullOrWhiteSpace([string]$settings[$name]))) { $settings[$name] = [string]$settings['Pool'] }
    # The per-target branches fall back to DefaultBranch.
    if ($name -in 'DevBranch', 'PreProdBranch', 'ProdBranch' -and -not ($settings.ContainsKey($name) -and -not [string]::IsNullOrWhiteSpace([string]$settings[$name]))) { $settings[$name] = if ($settings.ContainsKey('DefaultBranch')) { [string]$settings['DefaultBranch'] } else { $defaults['DefaultBranch'] } }
    $value = if ($settings.ContainsKey($name)) { [string]$settings[$name] } else { [string]$defaults[$name] }
    if (-not $value) { $problems += "$name is missing"; continue }
    if ($value -match 'CHANGE-ME') { $problems += "$name still has the example value (CHANGE-ME)"; continue }
    if ($value -match '[\r\n]') { $problems += "$name must be one line"; continue }
    # The folder of this project inside the repo, with forward slashes ('.' when the project is at the repo root): no '..', no drive or leading slash.
    if ($name -eq 'RepoFolder' -and $value -cnotmatch '\A(\.|[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*)\z') { $problems += "$name must be a folder path such as M365dscGUI or tools/M365dscGUI (forward slashes), or . for the repo root"; continue }
    # The branch is a plain branch name (it ends up in a command line).
    if ($name -in 'DefaultBranch', 'DevBranch', 'PreProdBranch', 'ProdBranch' -and $value -cnotmatch '\A[A-Za-z0-9._/-]{1,100}\z') { $problems += "$name must be a branch name such as main"; continue }
    # The name of an ADO repository: letters, digits, dot, dash, underscore and space (it ends up in a YAML string).
    if ($name -eq 'DscThreatRepo' -and $value -cnotmatch '\A[A-Za-z0-9._ -]{1,100}\z') { $problems += "$name must be the name of an Azure DevOps repository (letters, digits, dot, dash, underscore, space)"; continue }
    # The value goes inside a single-quoted YAML string.
    $values[$name] = $value -replace "'", "''"
}
if ($problems) { throw "Fix $SettingsPath first:`n  $($problems -join "`n  ")" }

# Prod-only text, empty when Prod is not set up: the pipeline lookup argument.
$prodTokens = @{
    '__BLUEPRINT_SOURCE_ARGS__' = $(if ($blueprintSource) { "-BlueprintSourceTenant '$blueprintSource'" } else { '' })
    '__PROD_LOOKUP_ARGS__' = $(if ($prodEnabled) { "-ProdName '$($values['ExportProdPipeline'])'" } else { '' })
}

# The workload checkboxes: a token alone on a line in a template is replaced by one entry per workload of Workloads.psd1.
# Names and prefixes end up inside single-quoted YAML strings and names of variables, so they are checked here.
if (-not (Test-Path -LiteralPath $WorkloadsPath)) { throw "No workload list at $WorkloadsPath." }
$workloadList = @((Import-PowerShellDataFile -Path $WorkloadsPath).Workloads)
if ($workloadList.Count -eq 0) { throw "No workloads in $WorkloadsPath." }
foreach ($w in $workloadList)
{
    if ([string]$w.Prefix -cnotmatch '\A[A-Za-z0-9]+\z') { throw "A workload Prefix in $WorkloadsPath must be letters and digits only (got '$($w.Prefix)')." }
    if ([string]$w.Name -match '[
]') { throw "The Name of workload $($w.Prefix) in $WorkloadsPath must be one line." }
}
# Compile-time branches on a tenant parameter: one ${{ if }} / ${{ elseif }} block per tenant, each setting one key. Prod only when it is set up.
function Get-TenantBranch
{
    param ([string]$Parameter, [string]$Key, [string]$Dev, [string]$PreProd, [string]$Prod)
    $lines = @("`${{ if eq(parameters.$Parameter, 'Dev') }}:", "  ${Key}: '$Dev'", "`${{ elseif eq(parameters.$Parameter, 'PreProd') }}:", "  ${Key}: '$PreProd'")
    if ($prodEnabled) { $lines += @("`${{ elseif eq(parameters.$Parameter, 'Prod') }}:", "  ${Key}: '$Prod'") }
    $lines
}
# The approved apply is one file per target (Apply-Approved-<Target>.yaml, from Apply-Approved.yaml.template), with the target's pool, approval
# environment and service connection written in as literals (never run-time parameters, so the environment that carries the approval cannot
# be changed by whoever queues the run). Prod only when it is set up.
function Get-BranchOf ([string]$Setting) { if ($values[$Setting]) { $values[$Setting] } else { $values['DefaultBranch'] } }
$applyTargets = @([pscustomobject]@{ Name = 'Dev'; Branch = Get-BranchOf 'DevBranch'; Pool = $values['Pool']; Environment = $values['DevEnvironment']; Connection = $values['DevServiceConnection'] },
                  [pscustomobject]@{ Name = 'PreProd'; Branch = Get-BranchOf 'PreProdBranch'; Pool = $values['PreProdPool']; Environment = $values['PreProdEnvironment']; Connection = $values['PreProdServiceConnection'] })
if ($prodEnabled) { $applyTargets += [pscustomobject]@{ Name = 'Prod'; Branch = Get-BranchOf 'ProdBranch'; Pool = $values['ProdPool']; Environment = $values['ProdEnvironment']; Connection = $values['ProdServiceConnection'] } }
# The pool block lines: a named pool of your own agents, or a Microsoft-hosted image when VmImage is set.
function Get-PoolSpec ([string]$Pool) { if ($vmImage) { "vmImage: '$vmImage'" } else { "name: '$Pool'" } }
$expansions = [ordered]@{
    '__POOL_SPEC__'                    = @(Get-PoolSpec $values['Pool'])
    '__PREPROD_POOL_SPEC__'            = @(Get-PoolSpec $values['PreProdPool'])
    '__PROD_POOL_SPEC__'               = @(Get-PoolSpec $values['ProdPool'])
    # Compare and Tenant changes: the pool of the chosen tenant (the poolName variable), or the hosted image.
    '__POOL_REF__'                     = @($(if ($vmImage) { "vmImage: '$vmImage'" } else { 'name: ${{ variables.poolName }}' }))
    # The tenants a picker offers; Prod only when it is set up. The service connection of a Prod target (an elseif between Dev and the default).
    '__TENANT_CHOICES__'               = @('- Dev', '- PreProd') + @($(if ($prodEnabled) { '- Prod' }))
    # Compare's From also offers the Blueprint (blueprint\Blueprint.json); it is never a tenant to compare or change.
    '__FROM_CHOICES__'                 = @('- Dev', '- PreProd') + @($(if ($prodEnabled) { '- Prod' })) + @('- Blueprint')
    # The values of the workload picker of the export, Tenant-Changes and Compare pipelines: Full (the default workloads) and each workload by prefix.
    # The pool of the tenant a run is for (To in Compare, tenant in Tenant changes): Dev uses Pool; Prod only when it is set up.
    # The pool of the tenant a run is for, as a pipeline variable named poolName (Compare: the To tenant; Tenant changes: the tenant).
    '__POOL_VARIABLE_TO__'             = @(Get-TenantBranch 'to' 'poolName' $values['Pool'] $values['PreProdPool'] $values['ProdPool'])
    '__POOL_VARIABLE_TENANT__'         = @(Get-TenantBranch 'tenant' 'poolName' $values['Pool'] $values['PreProdPool'] $values['ProdPool'])
    '__WORKLOAD_CHOICES__'             =@('- Full') + @($workloadList | ForEach-Object { "- $($_.Prefix)" })
    # The export pipelines: one box per workload, all ticked (Get-WorkloadSelection.ps1 reads them back).
    '__WORKLOAD_BOXES__'               = @($workloadList | ForEach-Object { "- name: wl_$($_.Prefix)"; "  displayName: '$(([string]$_.Name) -replace "'", "''")'"; '  type: boolean'; '  default: true' })
    '__WORKLOAD_ENV__'                 = @($workloadList | ForEach-Object { "PE_WL_$($_.Prefix): `${{ parameters.wl_$($_.Prefix) }}" })
    '__AZ_POWERSHELL_VERSION__'        = @($(if ($azVersion) { 'azurePowerShellVersion: OtherVersion'; "preferredAzurePowerShellVersion: '$azVersion'" } else { 'azurePowerShellVersion: LatestVersion' }))
}

# The series of an export run (part of its name): the one ticked workload, otherwise Full. A comparison reads from a Full export which workloads
# it holds. A variable, because Azure DevOps allows no condition around a run's name.
$seriesLines = @('variables:')
$keyword = 'if'
foreach ($w in $workloadList)
{
    $boxes = @($workloadList | ForEach-Object { "eq(parameters.wl_$($_.Prefix), $(([string]($_.Prefix -eq $w.Prefix)).ToLowerInvariant()))" })
    $condition = if ($boxes.Count -gt 1) { 'and(' + ($boxes -join ', ') + ')' } else { $boxes[0] }
    $seriesLines += "  `${{ $keyword $condition }}:"
    $seriesLines += "    series: '$($w.Prefix)'"
    $keyword = 'elseif'
}
$seriesLines += '  ${{ else }}:', "    series: 'Full'"
$expansions['__SERIES_VARIABLE__'] = $seriesLines

New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
$OutputPath = (Resolve-Path -LiteralPath $OutputPath).ProviderPath

# Only the files this script generates are written (X.yaml from X.yaml.template); nothing in the output folder is deleted.
$sources = @(Get-ChildItem -LiteralPath $pipelines -Filter '*.yaml.template' -File)
if ($sources.Count -eq 0) { throw "No *.yaml.template files in $pipelines." }
$failed = @()
foreach ($file in $sources)
{
    # Export-Prod is written only when Prod is set up.
    if ($file.Name -eq 'Export-Prod.yaml.template' -and -not $prodEnabled) { continue }
    # Security-Check is written only when the dscthreat repository is named.
    if ($file.Name -eq 'Security-Check.yaml.template' -and -not $values.ContainsKey('DscThreatRepo')) { continue }
    # One output per target for the approved apply (Apply-Approved-Dev.yaml, ...); every other template gives one file.
    $outputs = if ($file.Name -eq 'Apply-Approved.yaml.template')
    {
        @($applyTargets | ForEach-Object {
                [pscustomobject]@{
                    Name   = 'Apply-Approved-' + $_.Name + '.yaml'
                    Tokens = @{ '__APPLY_TARGET_SLUG__' = $_.Name.ToLowerInvariant(); '__APPLY_TARGET__' = $_.Name; '__APPLY_BRANCH__' = $_.Branch; '__APPLY_POOL_SPEC__' = (Get-PoolSpec $_.Pool); '__APPLY_ENVIRONMENT__' = $_.Environment; '__APPLY_CONNECTION__' = $_.Connection }
                }
            })
    }
    else { @([pscustomobject]@{ Name = ($file.Name -replace '\.template$', ''); Tokens = @{} }) }
    foreach ($output in $outputs)
    {
        $text = [IO.File]::ReadAllText($file.FullName)
        $eol = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        foreach ($token in $expansions.Keys)
        {
            # The whole token line becomes the expanded lines, each with the token line's own indentation.
            $lines = $expansions[$token]
            $text = [regex]::Replace($text, "(?m)^([ 	]*)$token[ 	]*(?=\r?$)", { param ($m) ($lines | ForEach-Object { $m.Groups[1].Value + $_ }) -join $eol })
        }
        # The longer token first: __APPLY_TARGET__ is also the start of __APPLY_TARGET_SLUG__.
        foreach ($token in @($output.Tokens.Keys | Sort-Object Length -Descending)) { $text = $text.Replace($token, $(if ($token -like '*_SPEC__') { [string]$output.Tokens[$token] } else { [string]($output.Tokens[$token] -replace "'", "''") })) }
        foreach ($name in $tokens.Keys) { if ($values.ContainsKey($name)) { $text = $text.Replace($tokens[$name], $values[$name]) } }
        foreach ($token in $prodTokens.Keys) { $text = $text.Replace($token, $prodTokens[$token]) }
        $left = [regex]::Matches($text, '__[A-Z][A-Z_]*__') | ForEach-Object { $_.Value } | Sort-Object -Unique
        if ($left)
        {
            # One template that cannot be filled does not stop the others from being written; the problems are reported at the end.
            $failed += "$($output.Name) (from $($file.Name)) still has token(s) $($left -join ', '): add them to the token table in this script."
            continue
        }
        $text = "# Generated from $($file.Name) by scripts/New-PipelineYaml.ps1. Change the template or the settings and generate again, not this file.`n" + $text
        [IO.File]::WriteAllText((Join-Path $OutputPath $output.Name), $text, [Text.UTF8Encoding]::new($false))
        "wrote $($output.Name)"
    }
}
if ($failed) { throw "Not written:`n  $($failed -join "`n  ")" }
"Done: the pipeline YAML is in $OutputPath. Create the pipelines in Azure DevOps from these *.yaml files."
