<#
.SYNOPSIS
    Headless drift comparison of two exports (no GUI, no worker): what must change in the target tenant to match the source.
.DESCRIPTION
    Built for pipelines. Takes a SOURCE export (for example PreProd, what the target should look like) and a TARGET export
    (for example Dev) and writes, into -OutputPath:
      drift.json / drift.csv     every finding (Missing, Changed, TargetOnly, PossibleRename, ...) of the target against the source
      Manual.json                items nothing was generated for, each with the reason
      summary.json               counts, and Problems: each set whose configuration could not be generated or compiled, with the
                                 reason (the run goes on; the drift report and the other sets are still written)
      ConfigurationData.psd1     with -Compile: the app values the generated text references
    and the configurations, by -MofLayout:
      Combined (default)   Changes.ps1 and Removals.ps1 (PE_Changes, PE_Removals); with -Compile MOF\Changes and MOF\Removals
      PerWorkload          the same under <Prefix>\ for each workload the source has records of (AAD, Intune, EXO, Teams, ...),
                           in the order of Data\Workloads.psd1; with -Compile <Prefix>\MOF\Changes and <Prefix>\MOF\Removals
    With -SplitByType the one Changes and one Removals file of a set become one file per resource type and phase, in apply order
    (all Changes, then Removals): NN-<Type>-<Phase>.ps1, cut into NN-<Type>-<Phase>-<part>.ps1 when a type is too big for one
    configuration (the limit is 8 MB of text); with -Compile MOF\NN-<Type>-<Phase>[-<part>]. summary.json Sets[].Parts lists them, so
    a pipeline can apply only the types it wants (for example AADGroup and not AADApplication).
    It is a thin wrapper over the PolicyEngine module's own comparison (Compare-PEState) and generator (New-PEOfflineConfig):
    the SOURCE export becomes a blueprint and the TARGET export an uploaded snapshot, in a throwaway data folder under
    -OutputPath\work, so nothing of the GUI's data folder is touched. A per-workload run is the same flow with the blueprint
    holding only that workload's records (nothing is cut out of generated text). Compiling is Microsoft365DSC's
    Invoke-M365DSCConfigurationBuild. Nothing here connects to a tenant and nothing is applied.
.EXAMPLE
    pwsh -NoProfile -File tools\Invoke-PEPipelineCompare.ps1 -SourceExportPath preprod -TargetExportPath dev -TargetTenantDomain contoso-dev.onmicrosoft.com -OutputPath out -MofLayout PerWorkload
#>
param
(
    # Folders holding export.ps1 (as written by tools\Export-M365DscTenant.ps1).
    [string]$SourceExportPath = '',

    # Instead of a source export: blueprint\Blueprint.json, with the target tenant's token values (Get-PETokenMap). Only drift.json,
    # drift.csv, Manual.json (empty) and summary.json are written: applying from the Blueprint is not built.
    [string]$BlueprintPath = '',
    [System.Collections.IDictionary]$ConfigValues = @{},

    [Parameter(Mandatory)]
    [string]$TargetExportPath,

    # The target tenant's domain, for example contoso-dev.onmicrosoft.com (used to ignore differences that are only the tenant's own name).
    [Parameter(Mandatory)]
    [string]$TargetTenantDomain,

    # The domain of the source export's tenant when it is another tenant than the target (PreProd to Dev): properties that belong to one tenant
    # (ObjectID, AppId, ...) are then not differences. Leave it out for two exports of the same tenant.
    [string]$SourceTenantDomain = '',
    [Parameter(Mandatory)]
    [string]$OutputPath,

    [ValidateSet('Combined', 'PerWorkload')]
    [string]$MofLayout = 'Combined',

    # One configuration per resource type and phase (and per size-limited part) instead of one Changes and one Removals file.
    [switch]$SplitByType,

    # A subfolder of -OutputPath for the generated configuration files (Changes.ps1, Removals.ps1 or the NN-<Type>-<Phase>.ps1 files, and
    # with -Compile their MOF folders), so the drift report, summary and lists stay easy to find. Empty (the default): in -OutputPath itself.
    [ValidatePattern('\A[A-Za-z0-9_-]*\z')]
    [string]$ConfigurationFolder = '',
    # Workloads (DSC name prefix, as in Data\Workloads.psd1) whose export in the TARGET is complete: an object type with no records
    # there is then really empty, so what the source has of it is Missing. Without it such a type is NotChecked and nothing is created.
    [string[]]$CompleteWorkload = @((Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\src\PolicyEngine\Data\Workloads.psd1')).Workloads | Where-Object { $_.Default } | ForEach-Object { $_.Prefix }),

    # Compile the configurations to MOF files with Microsoft365DSC (needs the pinned module installed).
    [switch]$Compile,

    # The TARGET tenant's Writer app, written into the ConfigurationData the generated text references.
    [string]$ApplicationId,
    [string]$CertificateThumbprint,
    [string]$OrganizationName
)

$ErrorActionPreference = 'Stop'
# The module writes timestamped progress lines (Write-PEProgress) for the long steps: a pipeline log is otherwise silent until they end.
$env:PE_PROGRESS = '1'
function Write-Step { param ([string]$Message) Write-Host ('[{0:HH:mm:ss}] {1}' -f [datetime]::Now, $Message) }
$CompleteWorkload = @($CompleteWorkload | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue

New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
$OutputPath = (Resolve-Path -LiteralPath $OutputPath).ProviderPath
$work = Join-Path $OutputPath 'work'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Force -Path $work | Out-Null

$useBlueprint = [bool]$BlueprintPath
if (-not $useBlueprint -and -not $SourceExportPath) { throw 'Give -SourceExportPath or -BlueprintPath.' }
foreach ($path in @($SourceExportPath, $TargetExportPath) | Where-Object { $_ })
{
    if (-not (Test-Path -LiteralPath (Join-Path $path 'export.ps1'))) { throw "No export.ps1 in $path" }
}

$workloadData = @((Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\src\PolicyEngine\Data\Workloads.psd1')).Workloads)
Write-Step 'Reading the source and target exports.'
if ($useBlueprint)
{
    $sourceState = (Get-PEBlueprintState -Path $BlueprintPath -Map $ConfigValues).State
    $SourceTenantDomain = 'blueprint.invalid'
}
else { $sourceState = New-PEStateFromExport -Path (Resolve-Path -LiteralPath $SourceExportPath).ProviderPath -WarningAction SilentlyContinue }
$targetState = New-PEStateFromExport -Path (Resolve-Path -LiteralPath $TargetExportPath).ProviderPath -AllowMissingLog -WarningAction SilentlyContinue
Write-Step "Read the exports: $(@($sourceState.Records).Count) source records, $(@($targetState.Records).Count) target records."

# Which workloads of the target export count as complete (reported here; Invoke-PEExportComparison applies the same rule).
$present = @($targetState.Records | ForEach-Object { [string]$_.Workload } | Sort-Object -Unique)
$completeNames = @($workloadData | Where-Object { $CompleteWorkload -contains $_.Prefix -and $present -contains $_.Name } | ForEach-Object { $_.Name })
"Target workloads with records: $($present -join ', '); treated as complete: $($completeNames -join ', ')"

# What went wrong in one set (generating or compiling its configuration) without stopping the others: summary.json Problems, and a
# warning on the pipeline run. The caller decides what a run with problems means.
$problems = [System.Collections.Generic.List[object]]::new()
function Get-FirstLine
{
    param ($ErrorRecord)
    $text = [string]$ErrorRecord.Exception.Message
    if ([string]::IsNullOrWhiteSpace($text)) { $text = [string]$ErrorRecord }
    (($text -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
}
function Add-Problem
{
    param ([string]$Set, [string]$Stage, [string]$Message)
    $problems.Add([pscustomobject]@{ Set = $Set; Stage = $Stage; Message = $Message })
    Write-Host "##vso[task.logissue type=warning]$Set $Stage failed: $($Message -replace '[\r\n]+', ' ')"
}

function Invoke-ComparisonRun
{
    # One flow in its own data folder: the source (all of it, or one workload) becomes the blueprint of the offline tenant 'target',
    # the target export its uploaded check. Returns the findings and what New-PEOfflineConfig generated.
    param ([string]$Name, [string]$WorkloadPrefix)

    $root = Join-Path $work $Name
    Write-Step "Comparison '$Name': starting."
    $run = Invoke-PEExportComparison -SourceExportPath $SourceExportPath -TargetExportPath $TargetExportPath `
        -TargetTenantDomain $TargetTenantDomain -SourceTenantDomain $SourceTenantDomain -DataRoot $root -CompleteWorkload $CompleteWorkload -WorkloadPrefix $WorkloadPrefix `
        -SourceState $sourceState -TargetState $targetState -WarningAction SilentlyContinue
    # The findings stand on their own: if generating the configuration fails, the drift report is still written and the failure recorded.
    Write-Step "Comparison '$Name': generating the configuration."
    if ($useBlueprint) { return [pscustomobject]@{ Findings = $run.Findings; Config = [pscustomobject]@{ Changes = $null; Removals = $null; Parts = @(); Manual = @() } } }
    try
    {
        $config = if ($SplitByType) { New-PEOfflineConfig -Tenant 'target' -DataRoot $root -SplitByType } else { New-PEOfflineConfig -Tenant 'target' -DataRoot $root }
    }
    catch
    {
        $message = Get-FirstLine $_
        Add-Problem -Set $(if ($WorkloadPrefix) { $WorkloadPrefix } else { 'Combined' }) -Stage 'Generate' -Message $message
        $config = [pscustomobject]@{ Changes = $null; Removals = $null; Parts = @(); Manual = @() }
    }
    Write-Step "Comparison '$Name': done."
    [pscustomobject]@{ Findings = $run.Findings; Config = $config }
}

# The files of a split set, numbered in apply order; a type cut into several files gets a part number. Returns what was written.
function Get-PartFile
{
    param ($Config)
    $parts = @($Config.Parts)
    $number = 0
    $seen = @{}
    $total = @{}
    foreach ($part in $parts) { $total["$($part.ResourceType)|$($part.Phase)"] = 1 + [int]$total["$($part.ResourceType)|$($part.Phase)"] }
    foreach ($part in $parts)
    {
        $number++
        $id = "$($part.ResourceType)|$($part.Phase)"
        $seen[$id] = 1 + [int]$seen[$id]
        $name = '{0:00}-{1}-{2}' -f $number, $part.ResourceType, $part.Phase
        if ($total[$id] -gt 1) { $name += '-{0}' -f $seen[$id] }
        [pscustomobject]@{ Name = $name; ResourceType = $part.ResourceType; Phase = $part.Phase; ConfigurationName = $part.ConfigurationName; ItemCount = $part.ItemCount; Text = $part.Text }
    }
}

function Write-Configuration
{
    param ($Config, [string]$Directory)
    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    if ($Config.Changes) { Set-Content -LiteralPath (Join-Path $Directory 'Changes.ps1') -Value $Config.Changes -Encoding utf8 }
    if ($Config.Removals) { Set-Content -LiteralPath (Join-Path $Directory 'Removals.ps1') -Value $Config.Removals -Encoding utf8 }
    foreach ($file in @(Get-PartFile -Config $Config)) { Set-Content -LiteralPath (Join-Path $Directory "$($file.Name).ps1") -Value $file.Text -Encoding utf8 }
}

# The full comparison always runs: it is the drift report and the Manual list (including target-only types the source has no records of).
$full = Invoke-ComparisonRun -Name 'full'
$findings = $full.Findings
Write-Step "Writing drift.json and drift.csv ($(@($findings).Count) findings)."
$findings | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $OutputPath 'drift.json') -Encoding utf8
$findings | Where-Object { $_.Kind -ne 'Excluded' } | ForEach-Object {
    [pscustomobject]@{
        State        = $_.State
        Kind         = $_.Kind
        ResourceType = $_.ResourceType
        Key          = $_.Key
        Properties   = (@($_.Differences | ForEach-Object { $_.Property }) -join '; ')
        Hint         = $_.Hint
    }
} | Export-Csv -LiteralPath (Join-Path $OutputPath 'drift.csv') -NoTypeInformation -Encoding utf8
ConvertTo-Json -InputObject @($full.Config.Manual) -Depth 6 | Set-Content -LiteralPath (Join-Path $OutputPath 'Manual.json') -Encoding utf8
Write-Step 'Wrote drift.json, drift.csv and Manual.json.'

# Where the configurations go: one folder (Combined) or one per workload the source has records of, in the order of Workloads.psd1.
$sets = [System.Collections.Generic.List[object]]::new()
if ($useBlueprint) { }
elseif ($MofLayout -eq 'Combined')
{
    $combinedDirectory = if ($ConfigurationFolder) { Join-Path $OutputPath $ConfigurationFolder } else { $OutputPath }
    Write-Configuration -Config $full.Config -Directory $combinedDirectory
    $sets.Add([pscustomobject]@{ Name = 'Combined'; Directory = $combinedDirectory; Config = $full.Config })
}
else
{
    $sourceWorkloads = @($sourceState.Records | ForEach-Object { [string]$_.Workload } | Sort-Object -Unique)
    foreach ($workload in $workloadData | Where-Object { $sourceWorkloads -contains $_.Name })
    {
        "Comparing workload $($workload.Prefix) ($($workload.Name))"
        $run = Invoke-ComparisonRun -Name $workload.Prefix -WorkloadPrefix $workload.Prefix
        $directory = Join-Path $(if ($ConfigurationFolder) { Join-Path $OutputPath $ConfigurationFolder } else { $OutputPath }) $workload.Prefix
        Write-Configuration -Config $run.Config -Directory $directory
        $sets.Add([pscustomobject]@{ Name = $workload.Prefix; Directory = $directory; Config = $run.Config })
    }
}

$summary = [ordered]@{
    MofLayout     = $MofLayout
    OpenFindings  = @($findings | Where-Object { $_.State -eq 'Open' }).Count
    Suppressed    = @($findings | Where-Object { $_.State -eq 'Suppressed' }).Count
    DriftOpen     = @($findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -in 'Missing', 'Changed', 'TargetOnly' }).Count
    NotCompared   = @($findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -in 'Excluded', 'NotChecked', 'NotAvailable' }).Count
    ByKind        = @($findings | Where-Object { $_.State -eq 'Open' } | Group-Object Kind | ForEach-Object { '{0}={1}' -f $_.Name, $_.Count }) -join ', '
    Manual        = @($full.Config.Manual).Count
    SourceRecords = @($sourceState.Records).Count
    Sets          = @($sets | ForEach-Object { [ordered]@{ Name = $_.Name; Changes = [bool]$_.Config.Changes; Removals = [bool]$_.Config.Removals; Parts = @(Get-PartFile -Config $_.Config | ForEach-Object { [ordered]@{ Name = $_.Name; ResourceType = $_.ResourceType; Phase = $_.Phase; ConfigurationName = $_.ConfigurationName; ItemCount = $_.ItemCount } }) } })
}
$writeSummary = {
    $summary.Problems = @($problems)
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $OutputPath 'summary.json') -Encoding utf8
}
& $writeSummary
$summary.GetEnumerator() | Where-Object { $_.Key -notin 'Sets', 'Problems' } | ForEach-Object { '{0,-16}{1}' -f $_.Key, $_.Value }
foreach ($set in $sets)
{
    if ($SplitByType) { '  {0,-10} {1} configuration file(s):' -f $set.Name, @(Get-PartFile -Config $set.Config).Count; Get-PartFile -Config $set.Config | ForEach-Object { '    {0} ({1} items)' -f $_.Name, $_.ItemCount } }
    else { '  {0,-10} Changes={1} Removals={2}' -f $set.Name, [bool]$set.Config.Changes, [bool]$set.Config.Removals }
}

if ($Compile)
{
    Write-Step 'Compiling the configurations to MOF.'
    if (-not ($ApplicationId -and $CertificateThumbprint -and $OrganizationName))
    {
        throw '-Compile needs -ApplicationId, -CertificateThumbprint and -OrganizationName (the target tenant''s Writer app).'
    }
    $pin = (Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\src\PolicyEngine\Data\Versions.psd1')).Microsoft365DSC
    Import-Module Microsoft365DSC -RequiredVersion $pin -WarningAction SilentlyContinue
    $dataPath = Join-Path $OutputPath 'ConfigurationData.psd1'
    # The values go into single-quoted strings of a data file that is imported later: one line each, quotes doubled.
    $quote = {
        param ([string]$name, [string]$value)
        if ($value -match '[\r\n]') { throw "$name must be a single line." }
        $value -replace "'", "''"
    }
    $applicationIdText = & $quote 'ApplicationId' $ApplicationId
    $tenantText = & $quote 'TargetTenantDomain' $TargetTenantDomain
    $thumbprintText = & $quote 'CertificateThumbprint' $CertificateThumbprint
    $organizationText = & $quote 'OrganizationName' $OrganizationName
    @"
@{
    AllNodes    = @(@{ NodeName = 'localhost' })
    NonNodeData = @{
        ApplicationId         = '$applicationIdText'
        TenantId              = '$tenantText'
        CertificateThumbprint = '$thumbprintText'
        OrganizationName      = '$organizationText'
    }
}
"@ | Set-Content -LiteralPath $dataPath -Encoding utf8
    foreach ($set in $sets)
    {
        # The files to compile: Changes and Removals, or the numbered parts of a split set (each with the name of its configuration).
        $units = @(foreach ($kind in 'Changes', 'Removals') { [pscustomobject]@{ Name = $kind; ConfigurationName = "PE_$kind" } })
        if ($SplitByType) { $units = @(Get-PartFile -Config $set.Config) }
        foreach ($unit in $units)
        {
            $script = Join-Path $set.Directory "$($unit.Name).ps1"
            if (-not (Test-Path -LiteralPath $script)) { continue }
            $mofPath = Join-Path $set.Directory "MOF\$($unit.Name)"
            Write-Step "Compiling $($set.Name) $($unit.Name)..."
            # One configuration DSC refuses (for example two resources it cannot tell apart) loses only its own MOF.
            try
            {
                $null = Invoke-M365DSCConfigurationBuild -Path $script -ConfigurationDataPath $dataPath -ConfigurationName $unit.ConfigurationName -OutputPath $mofPath -Engine Standard
                "Compiled $($set.Name) $($unit.Name) -> $mofPath ($(@(Get-ChildItem -LiteralPath $mofPath -Filter *.mof).Count) MOF)"
            }
            catch
            {
                Add-Problem -Set $set.Name -Stage "Compile $($unit.Name)" -Message (Get-FirstLine $_)
                if (Test-Path -LiteralPath $mofPath) { Remove-Item -LiteralPath $mofPath -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    & $writeSummary
}

# The throwaway data folders hold copies of both exports; they are not an output.
Remove-Item -LiteralPath $work -Recurse -Force
Write-Step 'Comparison finished.'
