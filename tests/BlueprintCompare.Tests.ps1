BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Log = Get-Content (Join-Path $PSScriptRoot 'fixtures\export-log-filtered-single.txt') -Raw
    $script:Pin = InModuleScope PolicyEngine { Get-PEPinnedVersion -Name Microsoft365DSC }
    $script:Prod = Get-PETokenMap -Config @{ TenantDomain = 'contoso.onmicrosoft.com'; Values = @{ BreakGlass = 'bg@contoso.onmicrosoft.com' } }
    $script:Dev = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com'; Values = @{ BreakGlass = 'emergency@fabrikam.onmicrosoft.com' } }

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

    function New-Policy ([string]$Name, [string]$State = 'enabled', [string]$User = 'bg@contoso.onmicrosoft.com')
    {
        New-Block 'AADConditionalAccessPolicy' $Name "State = `"$State`"; ExcludeUsers = @(`"$User`");"
    }
    function New-Group ([string]$Name) { New-Block 'AADGroup' $Name "MailNickname = `"$Name`";" }

    # The Blueprint from a 'production' export, compared with a 'dev' export, as report data.
    function Compare-WithBlueprint
    {
        param ([string[]]$Blueprint, [string[]]$Tenant, [string[]]$Include = @('*'), [string[]]$MustBeEmpty = @(), [hashtable]$Map = $script:Dev, [string]$FailedInLog = '', [string]$ReadInLog = '')

        $file = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        if ($Blueprint)
        {
            $prod = New-PEStateFromExport -Path (New-Export -Block $Blueprint) -TenantId 'contoso.onmicrosoft.com'
            $records = @(Select-PEBlueprintRecord -Record $prod.Records -Include $Include | ForEach-Object { ConvertTo-PEToken -Record $_ -Map $script:Prod })
            Save-PEBlueprintFile -Path $file -Record $records -MustBeEmpty $MustBeEmpty -SourceTenant 'Prod' -SavedBy 'Test'
        }
        $loaded = Get-PEBlueprintState -Path $file -Map $Map
        $export = New-Export -Block $Tenant
        if ($FailedInLog)
        {
            $text = "[1/1] Extracting [$FailedInLog] using {CertificateThumbprint}...`n    |---[1/1] x$([char]0x274C)`n    An error occurred while exporting resource {$($FailedInLog)}: Access denied.`n" +
                "$([char]0x231B) Export took {1 seconds} for {0 instances}`nSuccessful exports: {0}`nFailed exports: {1}`n$([char]0x274C) Export completed with errors.`n"
            Set-Content -LiteralPath (Join-Path $export 'export.log') -Value $text -Encoding utf8
        }
        if ($ReadInLog)
        {
            $text = "[1/1] Extracting [$ReadInLog] using {CertificateThumbprint}...$([char]0x2705)`n$([char]0x231B) Export took {1 seconds} for {0 instances}`nSuccessful exports: {1}`nFailed exports: {0}`n$([char]0x2705) Export completed successfully.`n"
            Set-Content -LiteralPath (Join-Path $export 'export.log') -Value $text -Encoding utf8
        }
        $comparison = Invoke-PEExportComparison -SourceState $loaded.State -TargetExportPath $export -TargetTenantDomain $Map['TenantDomain'] `
            -SourceTenantDomain 'blueprint.invalid' -DataRoot (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
        $side = @{ Run = '0'; ExportedAt = '2026-12-24T00:00:00Z'; Fingerprint = ('a' * 64) }
        Get-PEDriftReportData -Comparison $comparison -Tenant 'dev' -SourceTenant 'blueprint' -Source $side -Target $side -SourceLabel 'Blueprint' `
            -BlueprintMode -MustBeEmpty @($loaded.State.Meta.MustBeEmpty) -Unresolved $loaded.Unresolved
    }
    function Get-Drift ($Data) { @($Data.Items | Where-Object { -not $_.Information -and -not $_.NotCompared -and -not $_.Suppressed }) }
}

Describe 'Compare a tenant with the Blueprint' {
    It 'reads 100 for a matching tenant, with the tenant values filled in' {
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -User 'emergency@fabrikam.onmicrosoft.com')
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.BlueprintItems | Should -Be 1
        $d.Compliance.Matching | Should -Be 1
        $d.Compliance.Percent | Should -Be 100
    }

    It 'counts a changed item and a missing one as drift' {
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant (New-Policy 'P' -State 'disabled' -User 'emergency@fabrikam.onmicrosoft.com')
        @(Get-Drift $d | ForEach-Object Kind | Sort-Object) | Should -Be @('Changed', 'Missing')
        $d.Compliance.Matching | Should -Be 0
        $d.Compliance.Percent | Should -Be 0
    }

    It 'counts an extra policy as drift and an extra group as information' {
        $mine = New-Policy 'P' -User 'emergency@fabrikam.onmicrosoft.com'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant $mine, (New-Group 'G'), (New-Policy 'Added' -User 'x@fabrikam.onmicrosoft.com'), (New-Group 'Mine')
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('Added')
        @($d.Items | Where-Object Information | ForEach-Object Key) | Should -Be @('Mine')
        $d.Compliance.Matching | Should -Be 2
        $d.Compliance.Extras | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
        $d.Totals.OnlyTarget | Should -Be 1
        $d.Totals.Information | Should -Be 1
    }

    It 'treats an extra of a type the Blueprint has none of as information, unless it must be empty' {
        $tenant = (New-Group 'G'), (New-Policy 'Added')
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant $tenant
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.Percent | Should -Be 100
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant $tenant -MustBeEmpty 'AADConditionalAccessPolicy'
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('Added')
        $d.Compliance.Percent | Should -BeLessThan 100
    }

    It 'never counts a built-in role definition as an extra' {
        $custom = New-Block 'AADRoleDefinition' 'Custom' 'IsBuiltIn = $False;'
        $d = Compare-WithBlueprint -Blueprint $custom -Tenant $custom, (New-Block 'AADRoleDefinition' 'Global Reader' 'IsBuiltIn = $True;')
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.Percent | Should -Be 100
    }

    It 'does not count a suppressed noise item as an extra' {
        $app = New-Block 'AADApplication' 'Kept' ''
        $mine = New-Block 'AADServicePrincipal' 'M365DSC-Policy-Reader' 'AppId = "x";'
        $d = Compare-WithBlueprint -Blueprint $app -Tenant $app, $mine
        @(Get-Drift $d).Count | Should -Be 0
    }

    It 'counts an unresolved token as not assessed, not as missing or extra' {
        $map = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com' }
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P') -Map $map
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
        @($d.Items | Where-Object NotCompared | ForEach-Object Reason) -join ' ' | Should -Match 'BreakGlass'
    }

    It 'counts a name used twice as not assessed' {
        $mine = New-Policy 'P' -User 'emergency@fabrikam.onmicrosoft.com'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant $mine, (New-Policy 'P' -State 'disabled')
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Matching | Should -Be 0
        $d.Compliance.Percent | Should -BeLessThan 100
    }

    It 'leaves tenant-bound properties out, also against the tenant the Blueprint came from' {
        $block = { param ($id) New-Block 'AADApplication' 'App' "AppId = `"$id`";" }
        $d = Compare-WithBlueprint -Blueprint (& $block 'one') -Tenant (& $block 'two') -Map $script:Prod
        @(Get-Drift $d).Count | Should -Be 0
    }

    It 'shows everything as information, with no percentage, when there is no Blueprint yet' {
        $d = Compare-WithBlueprint -Tenant (New-Policy 'P'), (New-Group 'G')
        @(Get-Drift $d).Count | Should -Be 0
        @($d.Items | Where-Object Information).Count | Should -Be 2
        $d.Compliance.BlueprintItems | Should -Be 0
        $d.Compliance.Percent | Should -BeNullOrEmpty
    }
}

Describe 'Blueprint compliance never reads higher than what was checked' {
    It 'counts an extra role without an IsBuiltIn flag as custom' {
        $custom = New-Block 'AADRoleDefinition' 'Custom' 'IsBuiltIn = $False;'
        $d = Compare-WithBlueprint -Blueprint $custom -Tenant $custom, (New-Block 'AADRoleDefinition' 'No flag')
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('No flag')
        $d.Compliance.Percent | Should -BeLessThan 100
    }

    It 'does not read 100 while a policy without a name is in the tenant' {
        $mine = New-Policy 'P' -User 'emergency@fabrikam.onmicrosoft.com'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant $mine, (New-Policy '')
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
    }

    It 'counts a must-be-empty type as not assessed when its workload was not read' {
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G') -MustBeEmpty 'EXOTransportRule'
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
        @($d.Items | Where-Object NotCompared | ForEach-Object ResourceType) | Should -Contain 'EXOTransportRule'
    }

    It 'trusts a must-be-empty type as empty only when the export log says it was read' {
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G') -MustBeEmpty 'AADConditionalAccessPolicy'
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G') -MustBeEmpty 'AADConditionalAccessPolicy' -ReadInLog 'AADConditionalAccessPolicy'
        $d.Compliance.NotAssessed | Should -Be 0
        $d.Compliance.Percent | Should -Be 100
    }

    It 'counts a type the export log says failed as not assessed, not as empty' {
        $d = Compare-WithBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G') -MustBeEmpty 'AADConditionalAccessPolicy' -FailedInLog 'AADConditionalAccessPolicy'
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
        @($d.Items | Where-Object NotCompared | ForEach-Object ResourceType) | Should -Contain 'AADConditionalAccessPolicy'
        $d.Coverage.TypesNotCompared | Should -BeGreaterThan 0
    }

    It 'does not call a Blueprint item missing, or a match, when its type failed to export' {
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant (New-Group 'G') -FailedInLog 'AADConditionalAccessPolicy'
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.NotAssessed | Should -Be 1
        $d.Compliance.Matching | Should -Be 1
        $d.Compliance.Percent | Should -BeLessThan 100
    }

    It 'still shows an extra that is in the export of a type that did not finish' {
        $mine = New-Policy 'P' -User 'emergency@fabrikam.onmicrosoft.com'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant $mine, (New-Policy 'Added') -FailedInLog 'AADConditionalAccessPolicy'
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('Added')
        $d.Compliance.Extras | Should -Be 1
        $d.Compliance.NotAssessed | Should -Be 1
        @($d.Items | Where-Object NotCompared | ForEach-Object CauseLabel) | Should -Not -Contain 'Empty (unconfirmed)'
    }

    It 'does not let a noise rule hide drift of an item the Blueprint lists' {
        $tooling = New-Block 'AADApplication' 'M365DSC-Policy-Reader'
        $d = Compare-WithBlueprint -Blueprint $tooling, (New-Group 'G') -Tenant (New-Group 'G')
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('M365DSC-Policy-Reader')
        $d.Compliance.Matching | Should -Be 1
        $d.Compliance.Percent | Should -Be 50
    }
}

Describe 'New-PEDriftReport.ps1 with a Blueprint' {
    It 'writes a read-only report with the compliance figure' {
        $file = Join-Path $TestDrive 'bp.json'
        Save-PEBlueprintFile -Path $file -Record @() -SourceTenant 'Prod' -SavedBy 'Test'
        $out = Join-Path $TestDrive 'out'
        $null = & (Join-Path $PSScriptRoot '..\tools\New-PEDriftReport.ps1') -BlueprintPath $file -ConfigValues $script:Dev -TargetExportPath (New-Export -Block (New-Group 'G')) `
            -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $out -TargetRun '5' -Tenant dev -TargetLabel Dev
        Get-Content (Join-Path $out 'drift-report.html') -Raw | Should -Match '"Compliance":\{"Matching":0,"BlueprintItems":0'
    }
}
