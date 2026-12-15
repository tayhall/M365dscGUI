<#
.SYNOPSIS
    Applies (or only tests) the MOF files of a compare run on Dev through the Local Configuration Manager. The whole apply step.
.DESCRIPTION
    Dev's identifiers come from pipelines\config\Dev.psd1. The Writer certificate is imported (it must be the one the MOFs were compiled
    with: its thumbprint is in the report's ConfigurationData.psd1) and always removed again. Changes are applied before Removals; with
    -Workloads the workload folders are applied in the order given. The LCM only runs from Windows PowerShell 5.1, so
    tools\Invoke-PELcm.ps1 is run with powershell.exe. Run it from an AzurePowerShell task.
    It stops, rather than apply nothing, when the layout of the compare run (Combined or PerWorkload, in the report's summary.json) does not
    match -Workloads, or when a named workload has no folder. In Apply mode a resource that is still not in the desired state fails the step.
#>
param
(
    # The DriftReport artifact folder of the compare run.
    [Parameter(Mandatory)]
    [string]$ReportPath,

    [ValidateSet('Test', 'Apply')]
    [string]$Mode = 'Test',

    # Empty: a Combined compare run. Otherwise the workload prefixes to apply, in order, for example AAD,Intune.
    [ValidatePattern('\A[A-Za-z0-9,]*\z')]
    [string]$Workloads = '',

    [ValidateSet('True', 'False')]
    [string]$IncludeRemovals = 'False',

    # Only these resource types, for example AADGroup,AADUser (empty: every type). Needs a compare run that was split by type.
    [ValidatePattern('\A[A-Za-z0-9,]*\z')]
    [string]$Types = '',

    # Name of the compare run being applied, shown in the log with the export runs it used (from the report's summary.json).
    [ValidatePattern('\A[\w .#()-]{0,100}\z')]
    [string]$CompareRun = '',

    # For a tenant-changes report (its summary.json carries the tenant): refuse a report that does not say which tenant it is for.
    [switch]$RequireTenant
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$lcm = Join-Path $repoRoot 'tools\Invoke-PELcm.ps1'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Text from a tenant or from the LCM's output goes to the log only through this: a ##vso[ in it would be run as a logging command.
$protect = Join-Path $PSScriptRoot 'Protect-LogText.ps1'

# What is being applied.
$summary = Get-Content -LiteralPath (Join-Path $ReportPath 'summary.json') -Raw | ConvertFrom-Json
# A read-only comparison (any pair other than PreProd to Dev) has no MOF files and can never be applied: refused by rule, not by a missing file.
if ($summary.PSObject.Properties.Name -contains 'ReadOnly' -and $summary.ReadOnly)
{
    throw "This compare run is a read-only comparison ($($summary.SourceTenant) to $($summary.TargetTenant)) and cannot be applied. Pick a PreProd-to-Dev compare run. Nothing was applied."
}
# A compare run can now target any tenant; this pipeline only applies to Dev, so another target is refused before anything connects.
if ($summary.PSObject.Properties.Name -contains 'TargetTenant' -and [string]$summary.TargetTenant -cne 'Dev')
{
    throw "This compare run brings $($summary.TargetTenant) in line with $($summary.SourceTenant), but this pipeline applies to Dev. Nothing was applied."
}
# This pipeline applies to Dev and nothing else. A tenant-changes report says which tenant it was made for: another tenant's is refused
# before anything connects. A compare report has no Tenant (it is always Dev's); -RequireTenant is for the tenant-changes source.
if ($summary.PSObject.Properties.Name -contains 'Tenant')
{
    if ([string]$summary.Tenant -cne 'Dev') { throw "This report is for tenant '$($summary.Tenant)', but this pipeline applies to Dev. Nothing was applied." }
}
elseif ($RequireTenant) { throw 'This report has no tenant in its summary.json, so it is not a tenant-changes report. Nothing was applied.' }

if ($summary.PSObject.Properties.Name -contains 'Tenant')
{
    "Tenant changes of $($summary.Tenant): previous $($summary.PreviousName) (run $($summary.PreviousRun)), latest $($summary.LatestName) (run $($summary.LatestRun)); generated $($summary.GeneratedAtUtc); run $(if ($CompareRun) { $CompareRun } else { '(unknown)' })"
}
else
{
    "Compare run: $(if ($CompareRun) { $CompareRun } else { '(unknown)' }); generated $($summary.GeneratedAtUtc); PreProd export run $($summary.PreProdExportRun); Dev export run $($summary.DevExportRun)"
}
"Drift: $($summary.OpenFindings) open ($($summary.ByKind)); layout $($summary.MofLayout); mode $Mode; removals $IncludeRemovals"

$names = @($Workloads -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($summary.MofLayout -eq 'PerWorkload' -and $names.Count -eq 0) { throw 'This compare run was PerWorkload: set the workloads parameter (for example AAD,Intune,EXO,Teams), or nothing would be applied.' }
if ($summary.MofLayout -ne 'PerWorkload' -and $names.Count -gt 0) { throw 'This compare run was Combined: leave the workloads parameter empty.' }
if ($names.Count -eq 0) { $roots = @(Join-Path $ReportPath 'MOF') }
else
{
    foreach ($name in $names) { if (-not (Test-Path -LiteralPath (Join-Path $ReportPath $name) -PathType Container)) { throw "No folder for workload '$name' in the compare run (it has: $(@(Get-ChildItem -LiteralPath $ReportPath -Directory | ForEach-Object Name) -join ', '))." } }
    $roots = @($names | ForEach-Object { Join-Path (Join-Path $ReportPath $_) 'MOF' })
}
$kinds = @('Changes')
if ($IncludeRemovals -eq 'True') { $kinds += 'Removals' }

$expected = [string](Import-PowerShellDataFile -Path (Join-Path $ReportPath 'ConfigurationData.psd1')).NonNodeData.CertificateThumbprint
if ($expected -notmatch '^[0-9A-Fa-f]{40}$') { throw 'No valid certificate thumbprint in the compare run''s ConfigurationData.psd1; refusing to apply.' }

$found = 0
try
{
    & (Join-Path $PSScriptRoot 'Connect-PipelineTenant.ps1') -Environment Dev -Role Writer -ExpectedThumbprint $expected

    $typeNames = @($Types -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($kind in $kinds)
    {
        foreach ($root in $roots)
        {
            # A report split by type lists its files in summary.json (apply order); an older one has one MOF per kind.
            $setName = if ($names.Count -eq 0) { 'Combined' } else { Split-Path (Split-Path $root -Parent) -Leaf }
            $set = @($summary.Sets | Where-Object { $_.Name -eq $setName })[0]
            $parts = @(if ($set -and $set.PSObject.Properties.Name -contains 'Parts') { $set.Parts | Where-Object { $_ } })
            if ($parts.Count -gt 0)
            {
                $folders = @($parts | Where-Object { $_.Phase -eq $kind -and ($typeNames.Count -eq 0 -or $typeNames -contains $_.ResourceType) } | ForEach-Object { [pscustomobject]@{ Label = "$kind $($_.Name)"; Path = Join-Path $root $_.Name } })
            }
            else
            {
                if ($typeNames.Count -gt 0) { throw 'This compare run was not split by type, so the types parameter cannot be used: leave it empty or run the compare again.' }
                $folders = @([pscustomobject]@{ Label = $kind; Path = Join-Path $root $kind })
            }
            foreach ($folder in $folders)
            {
                $mof = Get-ChildItem -LiteralPath $folder.Path -Filter *.mof -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $mof) { "No $($folder.Label) MOF under ${root}: nothing to do there."; continue }
                $found++
                "== $($folder.Label) ($($mof.FullName)) mode $Mode"
                $output = @(& $windowsPowerShell -NoProfile -File $lcm -MofPath $mof.FullName -Mode $Mode 2>&1)
                $exit = $LASTEXITCODE
                $json = $output | Where-Object { "$_" -match '^\s*\{' } | Select-Object -Last 1
                if ($exit -ne 0 -or -not $json) { throw "The LCM step for $($folder.Label) ($root) did not return a result (exit code $exit). Output:`n$(& $protect -Text ($output -join "`n"))" }
                $result = $json | ConvertFrom-Json
                "In desired state: $(@($result.InDesiredState).Count); not in desired state: $(@($result.NotInDesiredState).Count)"
                $result.NotInDesiredState | ForEach-Object { "  $(& $protect -Text ([string]$_.ResourceId) -SingleLine) $(& $protect -Text ([string]$_.Error) -SingleLine)" }
                if ($result.Error) { throw "LCM error in $($folder.Label) ($root): $(& $protect -Text ([string]$result.Error))" }
                # A test is expected to find differences; an apply that leaves some has failed, and what follows must not run.
                if ($Mode -eq 'Apply' -and @($result.NotInDesiredState).Count -gt 0) { throw "$($folder.Label) ($root): $(@($result.NotInDesiredState).Count) resource(s) are still not in the desired state after the apply." }
            }
        }
    }
    if ($found -eq 0) { 'Nothing to apply: the compare run has no MOF files for the chosen kinds and types (there is no drift, or no Changes).' }
}
finally
{
    & (Join-Path $PSScriptRoot 'Disconnect-PipelineTenant.ps1') -Slug dev -Role Writer
}
