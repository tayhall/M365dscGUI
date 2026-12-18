# What tools\Invoke-PEDscResource.ps1 needs to read a compiled MOF and load Microsoft365DSC and its DSC engine. Dot-sourced by that script.

$script:PEApplyMetaProperties = @('ModuleName', 'ModuleVersion', 'ResourceID', 'SourceInfo', 'ConfigurationName', 'DependsOn')

function ConvertFrom-PEMofValue
{
    # Embedded CIM instances become hashtables (Invoke-DscResource converts hashtables to the resource's classes).
    param ($Value)

    if ($Value -is [Microsoft.Management.Infrastructure.CimInstance])
    {
        $table = @{}
        foreach ($property in $Value.CimInstanceProperties)
        {
            if ($null -ne $property.Value)
            {
                $table[$property.Name] = ConvertFrom-PEMofValue $property.Value
            }
        }
        return $table
    }
    if ($Value -is [System.Array] -and $Value.Count -gt 0 -and $Value[0] -is [Microsoft.Management.Infrastructure.CimInstance])
    {
        return , [hashtable[]]@($Value | ForEach-Object { ConvertFrom-PEMofValue $_ })
    }
    return , $Value
}

function Get-PEMofResource
{
    <#
    .SYNOPSIS
    Reads the resource instances of a compiled MOF: ResourceId, ResourceType, Module, Properties (without the DSC meta
    properties) and DependsOn.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$MofPath
    )

    # 4 = MofDeserializerSchemaValidationOption.Ignore.
    $instances = [Microsoft.PowerShell.DesiredStateConfiguration.Internal.DscClassCache]::ImportInstances($MofPath, 4)
    foreach ($instance in $instances)
    {
        if ($instance.CimClass.CimClassName -eq 'OMI_ConfigurationDocument')
        {
            continue
        }
        $properties = @{}
        foreach ($property in $instance.CimInstanceProperties)
        {
            if ($property.Name -notin $script:PEApplyMetaProperties -and $null -ne $property.Value)
            {
                $properties[$property.Name] = ConvertFrom-PEMofValue $property.Value
            }
        }
        $dependsOn = $instance.CimInstanceProperties['DependsOn']
        $moduleName = $instance.CimInstanceProperties['ModuleName']
        $moduleVersion = $instance.CimInstanceProperties['ModuleVersion']
        [pscustomobject]@{
            ResourceId   = [string]$instance.CimInstanceProperties['ResourceID'].Value
            ResourceType = [string]$instance.CimClass.CimClassName
            Module       = @{
                ModuleName    = $(if ($null -ne $moduleName) { [string]$moduleName.Value } else { $null })
                ModuleVersion = $(if ($null -ne $moduleVersion) { [string]$moduleVersion.Value } else { $null })
            }
            Properties   = $properties
            DependsOn    = $(if ($null -ne $dependsOn) { @($dependsOn.Value) } else { @() })
        }
    }
}

function Import-PEApplyModules
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$ModuleVersion,

        [Parameter(Mandatory)]
        [string]$EngineVersion
    )

    Import-Module Microsoft365DSC -RequiredVersion $ModuleVersion -WarningAction SilentlyContinue -Global
    Import-Module M365DSC.PSDesiredStateConfiguration -RequiredVersion $EngineVersion -Global
}
