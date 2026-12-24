# Values that differ by design between tenants are written in the Blueprint as {{Name}} tokens. A tenant's values come from its
# pipelines\config\<Tenant>.psd1: TenantDomain, OrganizationName and the Values table. TenantName (the label of the onmicrosoft.com
# domain, as in SharePoint host names) is worked out from them. A DSC export writes the tenant's own organisation domain as the literal
# text $OrganizationName; values from the config are matched against, and filled in, in that form.

function Get-PEOrganizationDomain
{
    param ([System.Collections.IDictionary]$Map)
    $name = [string]$Map['OrganizationName']
    if (-not $name -or $name -match 'CHANGE-ME') { $name = [string]$Map['TenantDomain'] }
    $name
}

function Get-PETokenMap
{
    <# .SYNOPSIS Token name to value for one tenant, from its config (Get-PipelineConfig.ps1): TenantDomain, OrganizationName, Values. #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param ([Parameter(Mandatory)] [System.Collections.IDictionary]$Config)

    $map = [ordered]@{}
    foreach ($name in 'TenantDomain', 'OrganizationName') { if ($Config[$name]) { $map[$name] = [string]$Config[$name] } }
    $domain = Get-PEOrganizationDomain -Map $map
    if ($domain -match '\A([A-Za-z0-9-]+)\.onmicrosoft\.com\z') { $map['TenantName'] = $Matches[1] }
    if ($Config['Values']) { foreach ($name in @($Config['Values'].get_Keys() | Sort-Object)) { $map[[string]$name] = [string]$Config['Values'][$name] } }
    $map
}

# A copy of a value with -Text applied to every string in it (tables, objects and arrays are copied, never changed in place).
function Copy-PETokenValue
{
    param ($Value, [scriptblock]$Text)

    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return (& $Text $Value) }
    if ($Value -is [System.Collections.IDictionary])
    {
        $copy = [ordered]@{}
        foreach ($key in @($Value.get_Keys())) { $copy[$key] = Copy-PETokenValue -Value $Value[$key] -Text $Text }
        return $copy
    }
    if ($Value -is [System.Collections.IEnumerable])
    {
        $list = @(foreach ($item in $Value) { , (Copy-PETokenValue -Value $item -Text $Text) })
        return , $list
    }
    if ($Value -is [System.Management.Automation.PSCustomObject])
    {
        $copy = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $copy[$property.Name] = Copy-PETokenValue -Value $property.Value -Text $Text }
        return [pscustomobject]$copy
    }
    $Value
}

function Copy-PETokenRecord
{
    param ($Record, [scriptblock]$Text)

    $properties = Copy-PETokenValue -Value $Record.Properties -Text $Text
    [pscustomobject]@{
        ResourceType = $Record.ResourceType
        Key          = (& $Text ([string]$Record.Key))
        Workload     = $Record.Workload
        TenantId     = $Record.TenantId
        Properties   = $properties
    }
}

function ConvertTo-PEToken
{
    <#
    .SYNOPSIS
    A copy of a record with the tenant's values written as tokens: a whole value that equals a value of the map, else the tenant's
    domain where it stands as a name of its own inside an address or URL.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory)] [object]$Record,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Map
    )

    $organization = Get-PEOrganizationDomain -Map $Map
    $text = {
        param ([string]$value)
        # The Values entries first: a whole address wins over the domain inside it.
        $written = $value.Replace('$OrganizationName', $organization)
        foreach ($name in @($Map.get_Keys() | Where-Object { $_ -notin 'TenantDomain', 'OrganizationName', 'TenantName' }))
        {
            if ($Map[$name] -and $written -ieq ([string]$Map[$name]).Replace('$OrganizationName', $organization)) { return "{{$name}}" }
        }
        foreach ($name in 'TenantDomain', 'OrganizationName')
        {
            if ($Map[$name] -and $value -ieq $Map[$name]) { return "{{$name}}" }
        }
        foreach ($name in 'TenantDomain', 'OrganizationName')
        {
            if ($Map[$name]) { $value = [regex]::Replace($value, '(?i)(?<![A-Za-z0-9-])' + [regex]::Escape($Map[$name]) + '(?![A-Za-z0-9-])', "{{$name}}") }
        }
        if ($Map['TenantName'])
        {
            $hosts = '(?i)(?<![A-Za-z0-9-])' + [regex]::Escape($Map['TenantName']) + '(?=(?:-my|-admin|-\*)?\.sharepoint\.com(?![A-Za-z0-9-])|\.mail\.onmicrosoft\.com(?![A-Za-z0-9-]))'
            $value = [regex]::Replace($value, $hosts, '{{TenantName}}')
        }
        $value
    }
    Copy-PETokenRecord -Record $Record -Text $text
}

function Expand-PEToken
{
    <# .SYNOPSIS Fills a record's tokens in for one tenant. Returns @{ Record; Unresolved = the token names the tenant has no value for }. #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param
    (
        [Parameter(Mandatory)] [object]$Record,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Map
    )

    $unresolved = [System.Collections.Generic.List[string]]::new()
    $organization = Get-PEOrganizationDomain -Map $Map
    $text = {
        param ([string]$value)
        [regex]::Replace($value, '\{\{([A-Za-z][A-Za-z0-9]{0,39})\}\}', {
                param ($m)
                $name = $m.Groups[1].Value
                if ($Map[$name])
                {
                    $filled = [string]$Map[$name]
                    # A value from the config, written the way the tenant's own export writes it.
                    if ($organization -and $name -notin 'TenantDomain', 'OrganizationName', 'TenantName')
                    {
                        $filled = [regex]::Replace($filled, '(?i)(?<![A-Za-z0-9.-])' + [regex]::Escape($organization) + '(?![A-Za-z0-9-]|\.[A-Za-z0-9])|(?<=@)' + [regex]::Escape($organization) + '\z', '$$OrganizationName')
                    }
                    return $filled
                }
                if (-not $unresolved.Contains($name)) { $unresolved.Add($name) }
                $m.Value
            })
    }
    [pscustomobject]@{ Record = (Copy-PETokenRecord -Record $Record -Text $text); Unresolved = $unresolved.ToArray() }
}
