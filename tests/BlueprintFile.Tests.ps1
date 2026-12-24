BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Script = Join-Path $PSScriptRoot '..\tools\New-PEBlueprintFile.ps1'
    $script:Log = Get-Content (Join-Path $PSScriptRoot 'fixtures\export-log-filtered-single.txt') -Raw
    $script:Pin = InModuleScope PolicyEngine { Get-PEPinnedVersion -Name Microsoft365DSC }

    function New-Record ([string]$Type, [string]$Key, [hashtable]$Properties = @{})
    {
        $all = @{ DisplayName = $Key } + $Properties
        [pscustomobject]@{ ResourceType = $Type; Key = $Key; Workload = 'Entra ID'; TenantId = 'contoso.onmicrosoft.com'; Properties = $all }
    }
    function Save-Sample ([object[]]$Record, [string[]]$MustBeEmpty = @())
    {
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        Save-PEBlueprintFile -Path $path -Record $Record -MustBeEmpty $MustBeEmpty -SourceTenant 'Dev' -SavedBy 'Test'
        $path
    }
    function New-Block ([string]$Type, [string]$Name, [string]$Body = '')
    {
        @"
        $Type "$Type-$([guid]::NewGuid().ToString('N'))"
        {
            ApplicationId         = `$ConfigurationData.NonNodeData.ApplicationId;
            CertificateThumbprint = `$ConfigurationData.NonNodeData.CertificateThumbprint;
            DisplayName           = "$Name";
            Ensure                = "Present";
            $Body
            TenantId              = `$ConfigurationData.NonNodeData.TenantId;
        }
"@
    }
    function New-Export ([string[]]$Block)
    {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        $text = @"
# Generated with Microsoft365DSC version $Pin
param (
)

Configuration Entra
{
    param (
    )

    `$OrganizationName = `$ConfigurationData.NonNodeData.OrganizationName

    Import-DscResource -ModuleName 'Microsoft365DSC' -ModuleVersion '$Pin'

    Node localhost
    {
$($Block -join "`n")
    }
}

Entra -ConfigurationData .\ConfigurationData.psd1
"@
        Set-Content -LiteralPath (Join-Path $folder 'export.ps1') -Value $text -Encoding utf8
        Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value $Log -Encoding utf8
        $folder
    }
    function Invoke-Save ([string]$Export, [string[]]$Include)
    {
        $config = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $config | Out-Null
        Set-Content -LiteralPath (Join-Path $config 'Dev.psd1') -Value "@{ TenantDomain = 'contoso.onmicrosoft.com'; Values = @{ BreakGlassAccount1 = 'bg1@contoso.onmicrosoft.com' } }"
        $out = Join-Path $config 'Blueprint.json'
        $null = & $Script -ExportPath $Export -ConfigPath $config -Tenant Dev -Include $Include -OutputPath $out
        Read-PEBlueprintFile -Path $out
    }
}

Describe 'Blueprint file' {
    It 'round-trips records, sorted, with LF and no BOM' {
        $path = Save-Sample -Record (New-Record 'AADNamedLocationPolicy' 'b'), (New-Record 'AADGroup' 'b'), (New-Record 'AADGroup' 'B2'), (New-Record 'AADGroup' 'a') -MustBeEmpty 'EXOTransportRule'
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[0] | Should -Be ([byte][char]'{')
        $bytes | Should -Not -Contain 13
        $state = Read-PEBlueprintFile -Path $path
        @($state.Records | ForEach-Object { "$($_.ResourceType)|$($_.Key)" }) | Should -Be @('AADGroup|B2', 'AADGroup|a', 'AADGroup|b', 'AADNamedLocationPolicy|b')
        $state.Meta.TenantId | Should -Be 'blueprint.invalid'
        $state.Records[0].TenantId | Should -Be 'blueprint.invalid'
        $state.Meta.MustBeEmpty | Should -Be @('EXOTransportRule')
        $state.Meta.ModuleVersion | Should -Be $Pin
        $state.Meta.SourceTenant | Should -Be 'Dev'
        @($state.NotChecked).Count | Should -Be 0
    }

    It 'gives the same fingerprint for CRLF and LF' {
        $path = Save-Sample -Record (New-Record 'AADGroup' 'a')
        $lf = Get-PEBlueprintFingerprint -Path $path
        $lf | Should -Match '\A[0-9a-f]{64}\z'
        [IO.File]::WriteAllText($path, ([IO.File]::ReadAllText($path) -replace "`n", "`r`n"))
        Get-PEBlueprintFingerprint -Path $path | Should -Be $lf
        @((Read-PEBlueprintFile -Path $path).Records).Count | Should -Be 1
    }

    It 'reads a missing file as an empty blueprint' {
        $state = Read-PEBlueprintFile -Path (Join-Path $TestDrive 'none.json')
        @($state.Records).Count | Should -Be 0
        $state.Meta.Empty | Should -BeTrue
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'bad JSON'; Change = { param ($t) $t.Substring(0, 20) }; Message = '*not valid JSON*' }
        @{ Name = 'a duplicate item'; Change = { param ($t) $t -replace '"Key": "b"', '"Key": "A"' }; Message = '*twice*' }
        @{ Name = 'another DSC version'; Change = { param ($t) $t -replace '"ModuleVersion": "[\d.]+"', '"ModuleVersion": "1.0.0.0"' }; Message = '*1.0.0.0*' }
        @{ Name = 'a record without a key'; Change = { param ($t) $t -replace '"Key": "b",', '' }; Message = '*ResourceType, Key and Properties*' }
    ) {
        $path = Save-Sample -Record (New-Record 'AADGroup' 'a'), (New-Record 'AADGroup' 'b')
        [IO.File]::WriteAllText($path, (& $Change ([IO.File]::ReadAllText($path))))
        { Read-PEBlueprintFile -Path $path } | Should -Throw $Message
    }

    It 'refuses to save a type as must be empty while it holds an item of it' {
        { Save-Sample -Record (New-Record 'AADGroup' 'a') -MustBeEmpty 'AADGroup' } | Should -Throw '*AADGroup*'
    }
}

Describe 'Get-PEBlueprintNeed' {
    It 'needs the groups and named locations a Conditional Access policy names, and no keywords' {
        $policy = New-Record 'AADConditionalAccessPolicy' 'p' @{ IncludeGroups = @('G1'); ExcludeGroups = @('G2'); IncludeLocations = @('All'); ExcludeLocations = @('Office', 'AllTrusted') }
        Get-PEBlueprintNeed -Record $policy | Should -Be @('AADGroup|G1', 'AADGroup|G2', 'AADNamedLocationPolicy|Office')
    }

    It 'needs the groups an Intune policy assigns' {
        $policy = New-Record 'IntuneDeviceConfigurationPolicyWindows10' 'p' @{ Assignments = @(@{ groupDisplayName = 'Global-devices'; dataType = 'x' }, @{ dataType = '#microsoft.graph.allDevicesAssignmentTarget' }) }
        Get-PEBlueprintNeed -Record $policy | Should -Be @('AADGroup|Global-devices')
    }
}

Describe 'New-PEBlueprintFile.ps1' {
    It 'adds what an included item needs, writes tokens and holds no members' {
        $export = New-Export -Block @(
            (New-Block 'AADConditionalAccessPolicy' 'Block legacy' 'ExcludeGroups = @("BreakGlass"); ExcludeUsers = @("bg1@contoso.onmicrosoft.com"); State = "enabled";')
            (New-Block 'AADGroup' 'BreakGlass' 'MailNickname = "bg"; Members = @("bg1@contoso.onmicrosoft.com");')
            (New-Block 'AADGroup' 'Other' 'MailNickname = "other";')
        )
        $state = Invoke-Save -Export $export -Include 'AADConditionalAccessPolicy|*'
        @($state.Records | ForEach-Object Key) | Should -Be @('Block legacy', 'BreakGlass')
        $policy = $state.Records | Where-Object ResourceType -eq 'AADConditionalAccessPolicy'
        $policy.Properties.ExcludeUsers | Should -Be @('{{BreakGlassAccount1}}')
        $group = $state.Records | Where-Object ResourceType -eq 'AADGroup'
        $group.Properties.PSObject.Properties.Name | Should -Not -Contain 'Members'
    }

    It 'stops and names the item when a needed group is not in the export' {
        $export = New-Export -Block @((New-Block 'AADConditionalAccessPolicy' 'P' 'IncludeGroups = @("Ghost");'))
        { Invoke-Save -Export $export -Include 'AADConditionalAccessPolicy|*' } | Should -Throw "*'P'*Ghost*"
    }

    It 'refuses an item whose name is used twice' {
        $export = New-Export -Block @((New-Block 'AADConditionalAccessPolicy' 'Test' 'State = "enabled";'), (New-Block 'AADConditionalAccessPolicy' 'Test' 'State = "disabled";'))
        { Invoke-Save -Export $export -Include 'AADConditionalAccessPolicy|*' } | Should -Throw '*Test*more than once*'
    }

    It 'stops when a pattern matches nothing' {
        $export = New-Export -Block @((New-Block 'AADGroup' 'Other' 'MailNickname = "other";'))
        { Invoke-Save -Export $export -Include 'AADGroup|Global*' } | Should -Throw '*Global*'
    }
}
