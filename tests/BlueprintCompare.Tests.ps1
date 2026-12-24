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

    function New-Policy ([string]$Name, [string]$State = 'enabled', [string]$User = 'bg@$OrganizationName')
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
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -User 'emergency@$OrganizationName')
        @(Get-Drift $d).Count | Should -Be 0
        $d.Compliance.BlueprintItems | Should -Be 1
        $d.Compliance.Matching | Should -Be 1
        $d.Compliance.Percent | Should -Be 100
    }

    It 'counts a changed item and a missing one as drift' {
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant (New-Policy 'P' -State 'disabled' -User 'emergency@$OrganizationName')
        @(Get-Drift $d | ForEach-Object Kind | Sort-Object) | Should -Be @('Changed', 'Missing')
        $d.Compliance.Matching | Should -Be 0
        $d.Compliance.Percent | Should -Be 0
    }

    It 'counts an extra policy as drift and an extra group as information' {
        $mine = New-Policy 'P' -User 'emergency@$OrganizationName'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant $mine, (New-Group 'G'), (New-Policy 'Added' -User 'x@$OrganizationName'), (New-Group 'Mine')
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
        $mine = New-Policy 'P' -User 'emergency@$OrganizationName'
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
        $mine = New-Policy 'P' -User 'emergency@$OrganizationName'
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
        $mine = New-Policy 'P' -User 'emergency@$OrganizationName'
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'P') -Tenant $mine, (New-Policy 'Added') -FailedInLog 'AADConditionalAccessPolicy'
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('Added')
        $d.Compliance.Extras | Should -Be 1
        $d.Compliance.NotAssessed | Should -Be 1
        @($d.Items | Where-Object NotCompared | ForEach-Object CauseLabel) | Should -Not -Contain 'Empty (unconfirmed)'
    }

    It 'does not let a noise rule hide drift of an item the Blueprint lists' {
        $tooling = New-Block 'AADApplication' 'M365DSC-Policy-Reader'
        $d = Compare-WithBlueprint -Blueprint $tooling, (New-Group 'G') -Tenant (New-Group 'G') -ReadInLog 'AADApplication'
        @(Get-Drift $d | ForEach-Object Key) | Should -Be @('M365DSC-Policy-Reader')
        $d.Compliance.Matching | Should -Be 1
        $d.Compliance.Percent | Should -Be 50
    }
}

Describe 'Get-PEBlueprintCandidate' {
    BeforeAll {
        function Get-Candidate ([string[]]$Blueprint, [string[]]$Tenant)
        {
            $prod = New-PEStateFromExport -Path (New-Export -Block $Blueprint) -TenantId 'contoso.onmicrosoft.com'
            $records = @(Select-PEBlueprintRecord -Record $prod.Records -Include '*' | ForEach-Object { ConvertTo-PEToken -Record $_ -Map $script:Prod })
            $file = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
            Save-PEBlueprintFile -Path $file -Record $records -SourceTenant 'Prod' -SavedBy 'Test'
            $state = New-PEStateFromExport -Path (New-Export -Block $Tenant) -TenantId 'fabrikam.onmicrosoft.com'
            Get-PEBlueprintCandidate -Blueprint (Read-PEBlueprintFile -Path $file) -Target $state -Map $script:Dev
        }
    }

    It 'holds tokens, not tenant values' {
        $c = @(Get-Candidate -Blueprint (New-Group 'G') -Tenant (New-Group 'G'), (New-Policy 'New' -User 'emergency@$OrganizationName'))
        $new = $c | Where-Object Id -eq 'AADConditionalAccessPolicy|New'
        $new.InBlueprint | Should -BeFalse
        $new.TargetRecord.Properties.ExcludeUsers | Should -Be @('{{BreakGlass}}')
        ($c | Where-Object Id -eq 'AADGroup|G').Changed | Should -BeFalse
    }

    It 'marks a changed item and keeps one the tenant no longer has' {
        $c = @(Get-Candidate -Blueprint (New-Policy 'P'), (New-Group 'Gone') -Tenant (New-Policy 'P' -State 'disabled' -User 'emergency@$OrganizationName'))
        $p = $c | Where-Object Id -eq 'AADConditionalAccessPolicy|P'
        $p.InBlueprint | Should -BeTrue
        $p.Changed | Should -BeTrue
        $p.Record.Properties.State | Should -Be 'enabled'
        $p.TargetRecord.Properties.State | Should -Be 'disabled'
        $gone = $c | Where-Object Id -eq 'AADGroup|Gone'
        $gone.InBlueprint | Should -BeTrue
        $gone.TargetRecord | Should -BeNullOrEmpty
    }

    It 'marks a name used twice as blocked, and lists what an item needs' {
        $policy = New-Block 'AADConditionalAccessPolicy' 'P' 'ExcludeGroups = @("Twice", "Ghost");'
        $c = @(Get-Candidate -Blueprint (New-Group 'G') -Tenant $policy, (New-Group 'Twice'), (New-Group 'Twice'))
        ($c | Where-Object Id -eq 'AADGroup|Twice').Blocked | Should -BeTrue
        $p = $c | Where-Object Id -eq 'AADConditionalAccessPolicy|P'
        $p.Needs | Should -Be @('AADGroup|Twice')
        $p.Missing | Should -Be @('AADGroup|Ghost')
    }

    It 'leaves out Microsoft built-in roles and what noise rules suppress' {
        $c = @(Get-Candidate -Blueprint (New-Group 'G') -Tenant (New-Block 'AADRoleDefinition' 'Global Reader' 'IsBuiltIn = $True;'), (New-Block 'AADApplication' 'M365DSC-Policy-Reader'))
        @($c.Id) | Should -Be @('AADGroup|G')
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

    It 'offers the Edit Blueprint screen only when asked' {
        $file = Join-Path $TestDrive 'edit.json'
        Save-PEBlueprintFile -Path $file -Record @() -SourceTenant 'Dev' -SavedBy 'Test'
        $export = New-Export -Block (New-Group 'Global-x')
        foreach ($case in @{ Folder = 'on'; Edit = $true }, @{ Folder = 'off'; Edit = $false })
        {
            $out = Join-Path $TestDrive $case.Folder
            $null = & (Join-Path $PSScriptRoot '..\tools\New-PEDriftReport.ps1') -BlueprintPath $file -ConfigValues $script:Dev -TargetExportPath $export `
                -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $out -TargetRun '5' -Tenant dev -TargetLabel Dev -BlueprintEdit:$case.Edit
            $html = Get-Content (Join-Path $out 'drift-report.html') -Raw
            $block = [regex]::Match($html, '(?s)id="report-blueprint">(.*?)</script>').Groups[1].Value
            if (-not $case.Edit) { $block | Should -BeNullOrEmpty; continue }
            $stream = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String($block)), [IO.Compression.CompressionMode]::Decompress)
            $payload = [IO.StreamReader]::new($stream).ReadToEnd() | ConvertFrom-Json
            $payload.Meta.SourceTenant | Should -Be 'Dev'
            @($payload.Candidates.Id) | Should -Be @('AADGroup|Global-x')
            $payload.Candidates[0].Tenant.DisplayName | Should -Be 'Global-x'
        }
    }

    It 'does not offer to remove anything of a type that has an item whose name the tenant cannot fill in' {
        $map = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com' }
        $d = Compare-WithBlueprint -Blueprint (New-Policy 'bg@contoso.onmicrosoft.com') -Tenant (New-Policy 'emergency@fabrikam.onmicrosoft.com') -Map $map
        $extra = @($d.Items | Where-Object Kind -EQ 'TargetOnly')
        $extra.Count | Should -Be 1
        $extra[0].Approvable | Should -BeFalse
        $extra[0].Reason | Should -BeLike '*BreakGlass*'
    }
}

# DSC writes the tenant's own domain in an export as the literal text $OrganizationName (C1).
Describe 'tenant values in the form an export writes them' {
    BeforeAll {
        $script:ProdCfg = Get-PETokenMap -Config @{ TenantDomain = 'contoso.onmicrosoft.com'; Values = @{ BreakGlass = 'bg@contoso.onmicrosoft.com' } }
        $script:DevCfg = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com'; Values = @{ BreakGlass = 'emergency@fabrikam.onmicrosoft.com' } }
        function New-Record ($Properties) { [pscustomobject]@{ ResourceType = 'AADConditionalAccessPolicy'; Key = 'P'; Workload = 'Entra ID'; TenantId = 't'; Properties = $Properties } }
    }
    It 'writes the break-glass account as its token and fills in the other tenant''s, in the export''s form' {
        $saved = ConvertTo-PEToken -Record (New-Record @{ ExcludeUsers = @('bg@$OrganizationName', 'other@$OrganizationName') }) -Map $ProdCfg
        $saved.Properties['ExcludeUsers'] | Should -Be @('{{BreakGlass}}', 'other@$OrganizationName')
        (Expand-PEToken -Record $saved -Map $DevCfg).Record.Properties['ExcludeUsers'] | Should -Be @('emergency@$OrganizationName', 'other@$OrganizationName')
    }
    It 'writes SharePoint and mail-routing hosts of the tenant as a token too, and no other name' {
        $saved = ConvertTo-PEToken -Record (New-Record @{ A = 'https://contoso.sharepoint.com/sites/x'; B = 'https://contoso-my.sharepoint.com'; C = 'u@contoso.mail.onmicrosoft.com'; D = 'https://mycontoso.sharepoint.com'; E = 'contoso' }) -Map $ProdCfg
        $out = (Expand-PEToken -Record $saved -Map $DevCfg).Record.Properties
        $out['A'] | Should -Be 'https://fabrikam.sharepoint.com/sites/x'
        $out['B'] | Should -Be 'https://fabrikam-my.sharepoint.com'
        $out['C'] | Should -Be 'u@fabrikam.mail.onmicrosoft.com'
        $out['D'] | Should -Be 'https://mycontoso.sharepoint.com'
        $out['E'] | Should -Be 'contoso'
    }
}

Describe 'a figure that does not say 100 about what was not read' {
    BeforeAll {
        function Get-Figure ([string]$Log, [switch]$NoLog, [string[]]$Tenant = @((New-Group 'G')), [string[]]$Blueprint = @((New-Group 'G')))
        {
            $file = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
            $prod = New-PEStateFromExport -Path (New-Export -Block $Blueprint) -TenantId 'contoso.onmicrosoft.com'
            Save-PEBlueprintFile -Path $file -Record @($prod.Records) -SourceTenant 'Prod' -SavedBy 'Test'
            $export = New-Export -Block $Tenant
            if ($NoLog) { Remove-Item (Join-Path $export 'export.log') } elseif ($Log) { Add-Content (Join-Path $export 'export.log') -Value $Log -Encoding utf8 }
            $out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = & (Join-Path $PSScriptRoot '..\tools\New-PEDriftReport.ps1') -BlueprintPath $file -ConfigValues $script:Dev -TargetExportPath $export `
                -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $out -TargetRun '5' -Tenant dev -TargetLabel Dev
            (Get-Content (Join-Path $out 'compliance.json') -Raw | ConvertFrom-Json).Compliance
        }
    }
    It 'stays under 100 when Graph returned fewer items than it reported' {
        $c = Get-Figure -Log 'Graph reported 40 items but only 1 were returned'
        $c.Percent | Should -BeLessThan 100
        ($c.Warnings -join ' ') | Should -BeLike '*fewer*'
    }
    It 'stays under 100 when there is no export log' {
        $c = Get-Figure -NoLog
        $c.Percent | Should -Not -Be 100
        ($c.Warnings -join ' ') | Should -BeLike '*export.log*'
    }
    It 'counts a Blueprint type the export never looked at as not assessed, not as missing' {
        $c = Get-Figure -Blueprint (New-Policy 'P'), (New-Group 'G')
        $c.NotAssessed | Should -Be 1
    }
}

Describe 'what the Edit Blueprint screen is given' {
    It 'includes security types the export read that have no items, so they can be marked must be empty' {
        $file = Join-Path $TestDrive 'empty-types.json'
        Save-PEBlueprintFile -Path $file -Record @() -MustBeEmpty 'EXOTransportRule' -SourceTenant 'Dev' -SavedBy 'Test'
        $types = @(Get-PEBlueprintEmptyType -Blueprint (Read-PEBlueprintFile -Path $file) -ReadType 'AADConditionalAccessPolicy', 'AADApplication' -Candidate @())
        @($types.ResourceType | Sort-Object) | Should -Be @('AADConditionalAccessPolicy', 'EXOTransportRule')
        ($types | Where-Object ResourceType -EQ 'EXOTransportRule').Workload | Should -Not -BeNullOrEmpty
    }
}

Describe 'exclusive areas' {
    It 'includes <_>' -ForEach 'EXOSafeLinksRule', 'EXOSafeAttachmentRule', 'EXOAntiPhishRule', 'EXOMalwareFilterRule', 'IntuneWifiConfigurationPolicyWindows10', 'IntuneVPNConfigurationPolicyIOS',
        'IntuneTrustedRootCertificateIOS', 'IntuneDeviceFeaturesConfigurationPolicyIOS', 'IntuneEndpointDetectionAndResponsePolicyWindows10', 'IntuneExploitProtectionPolicyWindows10SettingCatalog', 'AADPermissionGrantPolicy',
        'SCDLPCompliancePolicy', 'SCDLPComplianceRule', 'SCSensitivityLabel', 'SCLabelPolicy', 'SCAutoSensitivityLabelPolicy', 'SCRetentionCompliancePolicy', 'SCRetentionComplianceRule', 'SCAppRetentionCompliancePolicy' {
        Test-PEBlueprintExclusive -ResourceType $_ | Should -BeTrue
    }
}
