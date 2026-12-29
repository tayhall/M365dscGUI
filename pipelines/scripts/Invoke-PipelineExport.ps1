<#
.SYNOPSIS
    Exports one tenant (config from pipelines\config\<Environment>.psd1) into -OutputPath. The whole export pipeline step.
.DESCRIPTION
    Imports the Reader certificate from Key Vault, runs tools\Export-M365DscTenant.ps1, and always removes the certificate again.
    Run it from an AzurePowerShell task (already signed in to Azure).
#>
param
(
    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$Environment,

    # DSC workload prefixes, comma separated, for example AAD,Intune,EXO,Teams.
    # Not given: the ticked workload boxes of the run (PE_WL_<Prefix>) are used.
    [ValidatePattern('\A[A-Za-z0-9,]*\z')]
    [string]$Workloads,

    [Parameter(Mandatory)]
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$slug = $Environment.ToLowerInvariant()

# Nothing may be imported or connected when there is nothing valid to export, so the list is settled first (a typed list wins). The run
# keeps the name the pipeline gave it (<Tenant>-<Workload>-v<counter>).
if (-not $Workloads)
{
    $Workloads = & (Join-Path $PSScriptRoot Get-WorkloadSelection.ps1)
}

try
{
    & (Join-Path $PSScriptRoot 'Connect-PipelineTenant.ps1') -Environment $Environment -Role Reader
    # What the sign-in will use and whether it works, on screen. Its own process (the Graph module it loads must not affect the export), never stops the run.
    & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'Test-PipelineSignIn.ps1') -Environment $Environment -Role Reader | Out-Host
    # A process of its own: Security and Compliance cannot connect in the session the Azure PowerShell task has signed in (every SC type
    # failed with a null reference there, and read in a new process). One comma list, as the tool's -Workloads expects from -File.
    # The run's "Also export users and mailboxes" box (PE_USER_DATA).
    $userData = @(if ($env:PE_USER_DATA -ieq 'True') { '-IncludeUserData' })
    & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $repoRoot 'tools\Export-M365DscTenant.ps1') -Role Reader -Tenant $slug -Workloads ($Workloads -join ',') -OutputPath $OutputPath @userData
    if ($LASTEXITCODE -ne 0) { throw "The export failed with exit code $LASTEXITCODE." }
    # What the run holds, as run tags: Resolve-TenantExports.ps1 reads them to offer a Full run for a one-workload comparison.
    foreach ($prefix in $Workloads -split ',') { Write-Host "##vso[build.addbuildtag]workload-$prefix" }
}
finally
{
    & (Join-Path $PSScriptRoot 'Disconnect-PipelineTenant.ps1') -Slug $slug -Role Reader
}
