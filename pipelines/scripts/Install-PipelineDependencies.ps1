<#
.SYNOPSIS
    Checks and installs Microsoft365DSC, its dependencies and the Graph authentication module into the Windows PowerShell 5.1
    all-users module path, for a pipeline agent.
.DESCRIPTION
    Microsoft365DSC 2.x runs its exports from PowerShell 7.6+, but the Local Configuration Manager (which applies MOF files)
    runs as SYSTEM and only sees C:\Program Files\WindowsPowerShell\Modules. PowerShell 7 also reads that folder, so one copy
    there serves both. Only Microsoft365DSC is pinned by the repo (src\PolicyEngine\Data\Versions.psd1); every other module, the
    Graph authentication module and the Az modules included, is the exact version that DSC's own dependency manifest
    (Dependencies\Manifest.psd1) requires, so a bump of the DSC pin moves them all. Nothing is listed twice here. Safe to re-run: an installed version is
    skipped. Needs an elevated session (the agent's local admin) because the target is under Program Files.
.EXAMPLE
    pwsh -NoProfile -File pipelines\scripts\Install-PipelineDependencies.ps1
#>
param
(
    # Default: the AllUsers 5.1 path. Only change it for a test run.
    [string]$ModulePath = (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent

"PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)); Windows PowerShell 5.1 present: $([bool](Get-Command "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ErrorAction SilentlyContinue))"
if ($PSVersionTable.PSVersion -lt [version]'7.6')
{
    throw "Microsoft365DSC 2.x needs PowerShell 7.6 or later. This agent has $($PSVersionTable.PSVersion). Use an image with pwsh 7.6+."
}
$principal = [System.Security.Principal.WindowsPrincipal]::new([System.Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator))
{
    throw "Installing into $ModulePath needs an elevated session. Run the agent as an administrator."
}
New-Item -ItemType Directory -Force -Path $ModulePath | Out-Null

# The LCM runs in Windows PowerShell 5.1 and relays each Microsoft365DSC call into PowerShell 7 over the PowerShell.7 WinRM endpoint. A fresh
# agent (a Microsoft-hosted image, for example) does not have it, and the LCM test then fails with "requires PowerShell Core ... WinRM".
# This is the command DSC's own error message asks for; it is skipped when the endpoint exists, and only run on a Microsoft-hosted agent or one that sets PE_ENABLE_WINRM=1 (a throwaway container). Not run for a test with a different module path.
if (-not $PSBoundParameters.ContainsKey('ModulePath'))
{
    $endpoint = try { Get-PSSessionConfiguration -Name 'PowerShell.7' -ErrorAction Stop } catch { $null }
    if ($endpoint) { 'ok        WinRM endpoint PowerShell.7' }
    elseif ($env:AGENT_ISSELFHOSTED -ne '0' -and $env:PE_ENABLE_WINRM -ne '1')
    {
        # Turning remoting on opens a WinRM listener and a firewall rule: not something a pipeline run does to a machine that outlives it.
        throw "The PowerShell.7 WinRM endpoint is missing on this self-hosted agent and the LCM needs it. Set it up once, from an elevated PowerShell 7 on the agent (or in its image): Enable-PSRemoting -Force -SkipNetworkProfileCheck. For a throwaway agent (a container that is discarded after the run), set the environment variable PE_ENABLE_WINRM=1 in its image and this step turns it on for you. See docs\apply-mechanics.md."
    }
    else
    {
        'WinRM endpoint PowerShell.7 is missing on a throwaway agent (Microsoft-hosted or PE_ENABLE_WINRM=1): running Enable-PSRemoting -Force -SkipNetworkProfileCheck'
        Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
        if (-not $(try { Get-PSSessionConfiguration -Name 'PowerShell.7' -ErrorAction Stop } catch { $null })) { throw 'Enable-PSRemoting ran but the PowerShell.7 endpoint is still missing. Run it from an elevated PowerShell 7 on the agent.' }
        'enabled   WinRM endpoint PowerShell.7'
    }
}

# Both PowerShell 5.1 and 7 must find the folder; the LCM needs it in the machine PSModulePath.
$machinePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
if (@($machinePath -split ';') -notcontains $ModulePath)
{
    [Environment]::SetEnvironmentVariable('PSModulePath', "$machinePath;$ModulePath".Trim(';'), 'Machine')
    "Added $ModulePath to the machine PSModulePath"
}
if (@($env:PSModulePath -split ';') -notcontains $ModulePath) { $env:PSModulePath = "$env:PSModulePath;$ModulePath" }

function Write-AzDiagnostics
{
    # What the AzurePowerShell task's Azure login (the next step) will find on this agent. On screen only; nothing here is a secret.
    # Every probe is guarded: a problem while looking is printed and never stops the install.
    param ([string]$When)
    function Show ([string]$Label, [scriptblock]$Probe)
    {
        try { Write-Host ("{0}: {1}" -f $Label, (& $Probe)) } catch { Write-Host ("{0}: (could not read: {1})" -f $Label, $_.Exception.Message) }
    }
    Write-Host "--- Azure module diagnostics ($When) ---"
    Show 'Agent' { "$env:COMPUTERNAME, account $([Security.Principal.WindowsIdentity]::GetCurrent().Name), pwsh $($PSVersionTable.PSVersion)" }
    Show 'PSModulePath (this process)' { $env:PSModulePath }
    Show 'PSModulePath (machine)' { [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') }
    try
    {
        $azModules = @(Get-Module -ListAvailable -Name 'Az.Accounts', 'Az.KeyVault', 'Az.Resources', 'Microsoft.Graph.Authentication' -ErrorAction SilentlyContinue)
        if ($azModules.Count -eq 0) { Write-Host 'No Az.Accounts, Az.KeyVault, Az.Resources or Microsoft.Graph.Authentication found on the module path.' }
        foreach ($m in $azModules | Sort-Object Name, Version) { Write-Host ('  {0,-34} {1,-12} {2}' -f $m.Name, $m.Version, $m.ModuleBase) }
    }
    catch { Write-Host "Modules: (could not list: $($_.Exception.Message))" }
    Show 'Already loaded in this process' { (@(Get-Module -Name 'Az.*', 'Microsoft.Graph.*') | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', ' }
    Show 'Azure sign-in variables' { "AZURESUBSCRIPTION_CLIENT_ID set: $([bool]$env:AZURESUBSCRIPTION_CLIENT_ID); SYSTEM_OIDCREQUESTURI set: $([bool]$env:SYSTEM_OIDCREQUESTURI)" }
    Write-Host '--- end diagnostics ---'
}

Write-AzDiagnostics -When 'before the install'

$pin = Import-PowerShellDataFile -Path (Join-Path $repoRoot 'src\PolicyEngine\Data\Versions.psd1')

function Test-ModuleInPath
{
    param ([string]$Name, [string]$Version)
    # A module folder under the target path with that version folder (Save-PSResource lays out <Name>\<Version>).
    Test-Path -LiteralPath (Join-Path $ModulePath "$Name\$Version")
}

function Install-ToPath
{
    param ([string]$Name, [string]$Version)
    if (Test-ModuleInPath -Name $Name -Version $Version)
    {
        "ok        $Name $Version"
        return
    }
    # The gallery sometimes answers 503 or times out for a moment: try again a few times, waiting longer each time, before failing.
    $attempts = 5
    for ($attempt = 1; $attempt -le $attempts; $attempt++)
    {
        try
        {
            Save-PSResource -Name $Name -Version $Version -Repository PSGallery -Path $ModulePath -TrustRepository -SkipDependencyCheck -AcceptLicense -ErrorAction Stop
            break
        }
        catch
        {
            if ($attempt -eq $attempts) { throw }
            $wait = 15 * $attempt
            "retry     $Name $Version (attempt $attempt of $attempts failed: $(($_.Exception.Message -split "`r?`n")[0])); waiting $wait seconds"
            Start-Sleep -Seconds $wait
        }
    }
    if (-not (Test-ModuleInPath -Name $Name -Version $Version)) { throw "$Name $Version was not saved to $ModulePath" }
    "installed $Name $Version"
}

if (-not (Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue) -and -not (Get-PSResourceRepository -Name PSGallery -ErrorAction SilentlyContinue))
{
    Register-PSResourceRepository -PSGallery -Trusted
}

Install-ToPath -Name 'Microsoft365DSC' -Version $pin.Microsoft365DSC

$manifestPath = Join-Path $ModulePath "Microsoft365DSC\$($pin.Microsoft365DSC)\Dependencies\Manifest.psd1"
if (-not (Test-Path -LiteralPath $manifestPath)) { throw "Dependency manifest not found at $manifestPath" }
$dependencies = @((Import-PowerShellDataFile $manifestPath).Dependencies)
foreach ($dependency in $dependencies)
{
    Install-ToPath -Name $dependency.ModuleName -Version $dependency.RequiredVersion
}
# The sign-in and the engine need the Graph authentication module: it must be one DSC requires, or this DSC version changed how it signs in.
$graph = @($dependencies | Where-Object { $_.ModuleName -eq 'Microsoft.Graph.Authentication' }) | Select-Object -First 1
if (-not $graph) { throw "The dependency manifest of Microsoft365DSC $($pin.Microsoft365DSC) does not list Microsoft.Graph.Authentication. Check what this version uses to sign in before going on." }

# Other copies of a module DSC requires (an image with a newer Az or Graph, for example) are not an error: DSC and our code load the
# version DSC requires, by explicit version. They are listed so the log shows which copy is used and which only sits on the path.
foreach ($dependency in $dependencies)
{
    $others = @(Get-Module -ListAvailable -Name $dependency.ModuleName -ErrorAction SilentlyContinue | Where-Object { [string]$_.Version -ne $dependency.RequiredVersion })
    if ($others) { "note      $($dependency.ModuleName): DSC requires $($dependency.RequiredVersion); also on the module path (not used): $((($others | Sort-Object Version -Unique | ForEach-Object { "$($_.Version) at $($_.ModuleBase)" })) -join '; ')" }
}

# Prove it: load the pinned module from the target path and let DSC check its own dependencies.
Import-Module (Join-Path $ModulePath "Microsoft365DSC\$($pin.Microsoft365DSC)\Microsoft365DSC.psd1") -Force -WarningAction SilentlyContinue
Confirm-M365DSCDependencies
# The Graph module loads at the version DSC requires, even when a newer copy is on the path.
Import-Module Microsoft.Graph.Authentication -RequiredVersion $graph.RequiredVersion -Force -WarningAction SilentlyContinue
$loadedGraph = @(Get-Module -Name Microsoft.Graph.Authentication)
if ($loadedGraph.Count -ne 1 -or [string]$loadedGraph[0].Version -ne $graph.RequiredVersion) { throw "Microsoft.Graph.Authentication $($graph.RequiredVersion) (required by DSC) did not load; loaded: $(($loadedGraph | ForEach-Object { [string]$_.Version }) -join ', ')." }
"Dependency check passed. Modules are under $ModulePath."
Write-AzDiagnostics -When "after the install: what the next step's Azure login will see"
