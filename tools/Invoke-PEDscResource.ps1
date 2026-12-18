<#
.SYNOPSIS
    Applies or tests one compiled Microsoft365DSC configuration from PowerShell 7 with Invoke-DscResource: no Local Configuration Manager,
    no Windows PowerShell 5.1, no WinRM endpoint.
.DESCRIPTION
    Input: a compiled MOF and a mode. Result: one JSON line. It reads the instances of the compiled MOF
    (Get-PEMofResource) and, in the order of the MOF (= the order of the configuration), calls Microsoft365DSC's own resources through
    Invoke-DscResource of M365DSC.PSDesiredStateConfiguration (the engine Microsoft365DSC itself compiles with; its version is the one
    DSC's dependency manifest requires).
    Prints one JSON line: { Error, Overall, Detailed, InDesiredState: [resource id], NotInDesiredState: [{ ResourceId, Error }] }.
    -Mode Test: Test per resource. Nothing is changed. Detailed is always true: every resource is listed as in or not in the desired state
    (an item about to be created is expected to be not in the desired state).
    -Mode Apply: Test per resource; a resource not in the desired state gets Set, then Test again (a few tries: the tenant is eventually
    consistent). The run carries on after a failed resource; the failure is that resource's Error.
    The MOF is refused when an instance has DependsOn (Invoke-DscResource does not evaluate it; the generator never emits it).
    Authentication is the certificate named in the MOF, found by thumbprint in the certificate stores of the current user and machine.
#>
[CmdletBinding()]
param
(
    [Parameter(Mandatory)]
    [string]$MofPath,

    [Parameter(Mandatory)]
    [ValidateSet('Apply', 'Test')]
    [string]$Mode,

    [string]$ModuleVersion = (Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot '..\src\PolicyEngine\Data\Versions.psd1')).Microsoft365DSC,

    # After a Set, how many times the resource is tested again, and how long to wait between tests.
    [ValidateRange(1, 10)]
    [int]$VerifyTries = 3,
    [ValidateRange(0, 120)]
    [int]$VerifyWaitSeconds = 10,

    # A failed Set is tried again up to this many times in all, this many seconds apart.
    [int]$SetTries = 2,
    [int]$SetWaitSeconds = 20
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Core' -or $PSVersionTable.PSVersion -lt [version]'7.6')
{
    throw "Run this from PowerShell 7.6 or later (this is $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion))."
}
. (Join-Path $PSScriptRoot 'PEMof.ps1')

$errorText = $null
$inDesired = [System.Collections.Generic.List[string]]::new()
$notInDesired = [System.Collections.Generic.List[object]]::new()
try
{
    # The engine is the one DSC's own dependency manifest requires: nothing is hard-coded here.
    $module = Get-Module -ListAvailable -Name Microsoft365DSC | Where-Object { $_.Version -eq [version]$ModuleVersion } | Select-Object -First 1
    if ($null -eq $module) { throw "Microsoft365DSC $ModuleVersion is not installed." }
    $engine = @((Import-PowerShellDataFile -LiteralPath (Join-Path $module.ModuleBase 'Dependencies\Manifest.psd1')).Dependencies | Where-Object ModuleName -eq 'M365DSC.PSDesiredStateConfiguration') | Select-Object -First 1
    if (-not $engine) { throw "The dependency manifest of Microsoft365DSC $ModuleVersion does not list M365DSC.PSDesiredStateConfiguration." }
    Import-PEApplyModules -ModuleVersion $ModuleVersion -EngineVersion ([string]$engine.RequiredVersion)

    $resources = @(Get-PEMofResource -MofPath $MofPath)
    if ($resources.Count -eq 0) { throw "No resource instances in $MofPath." }
    $withDepends = @($resources | Where-Object { @($_.DependsOn | Where-Object { $_ }).Count -gt 0 })
    if ($withDepends.Count -gt 0) { throw "The configuration uses DependsOn ($($withDepends[0].ResourceId)), which Invoke-DscResource does not evaluate. Nothing was done." }

    foreach ($resource in $resources)
    {
        $invoke = @{
            Name       = $resource.ResourceType
            ModuleName = @{ ModuleName = $resource.Module.ModuleName; ModuleVersion = $resource.Module.ModuleVersion }
            Property   = $resource.Properties
        }
        $test = { [bool](M365DSC.PSDesiredStateConfiguration\Invoke-DscResource @invoke -Method Test).InDesiredState }
        try
        {
            $ok = & $test
            if (-not $ok -and $Mode -eq 'Apply')
            {
                # A Set that fails is tried again after a short wait: an object created a moment ago is often not findable yet.
                for ($setTry = 1; ; $setTry++)
                {
                    try { $null = M365DSC.PSDesiredStateConfiguration\Invoke-DscResource @invoke -Method Set; break }
                    catch { if ($setTry -ge $SetTries) { throw }; if ($SetWaitSeconds -gt 0) { Start-Sleep -Seconds $SetWaitSeconds } }
                }
                for ($try = 1; $try -le $VerifyTries -and -not $ok; $try++)
                {
                    if ($try -gt 1 -and $VerifyWaitSeconds -gt 0) { Start-Sleep -Seconds $VerifyWaitSeconds }
                    $ok = & $test
                }
                if (-not $ok)
                {
                    # Say what DSC found different: one more Test with its verbose stream, the lines that name a difference (at most 12).
                    $detail = ''
                    try
                    {
                        $said = @(M365DSC.PSDesiredStateConfiguration\Invoke-DscResource @invoke -Method Test -Verbose 4>&1 |
                                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { [string]$_.Message } |
                                Where-Object { $_ -match 'differ|drift|mismatch' -and $_ -notmatch 'Current Values|Target Values|Desired Values' } | Select-Object -First 12 |
                                ForEach-Object {
                                    # Names of the properties only: a line that names a credential, secret, key or thumbprint is withheld, the rest is cut short.
                                    if ($_ -match 'secret|password|credential|thumbprint|token|key') { '(line withheld: it names a sensitive property)' }
                                    else { $_.Substring(0, [Math]::Min($_.Length, 200)) }
                                })
                        if ($said.Count -gt 0) { $detail = '. DSC said: ' + ($said -join ' | ') }
                    }
                    catch { }
                    throw "not in the desired state after the Set$detail"
                }
            }
            if ($ok) { $inDesired.Add($resource.ResourceId) }
            else { $notInDesired.Add([ordered]@{ ResourceId = $resource.ResourceId; Error = $null }) }
        }
        catch
        {
            # Carry on with the next resource: the caller reports each one on its own.
            $notInDesired.Add([ordered]@{ ResourceId = $resource.ResourceId; Error = $_.Exception.Message })
        }
    }
}
catch
{
    $errorText = $_.Exception.Message
}
# A preview that could not test a resource (it could not sign in, for example) is not a preview: the caller is told.
$untested = @($notInDesired | Where-Object { $_.Error })
if ($Mode -eq 'Test' -and $untested.Count -gt 0 -and $null -eq $errorText)
{
    $errorText = "$($untested.Count) resource(s) could not be tested; first: $($untested[0].ResourceId): $($untested[0].Error)"
}

$output = [ordered]@{
    Error             = $errorText
    Overall           = ($notInDesired.Count -eq 0 -and $null -eq $errorText)
    Detailed          = $true
    InDesiredState    = @($inDesired)
    NotInDesiredState = @($notInDesired)
}
ConvertTo-Json -InputObject $output -Compress -Depth 5
