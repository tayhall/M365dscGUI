BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures\upload'
    $script:Fp = ('a' * 64)

    function New-ExportCopy
    {
        param ([string]$Fixture)
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ac-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:Fixtures $Fixture) -Destination (Join-Path $folder 'export.ps1')
        Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value '' -Encoding utf8
        $folder
    }
    function New-List
    {
        param ([object[]]$Item)
        $side = { param ($run) @{ Run = $run; ExportedAt = '2026-11-03T10:00:00Z'; Fingerprint = $script:Fp } }
        New-PEApprovedList -Tenant 'dev' -ApprovedBy 'andrew' -Source (& $side '1') -Target (& $side '2') -Item $Item -ModuleVersion '2.26.1104.1'
    }
    function Get-Approved
    {
        param ([object[]]$Item, [string]$Target = 'entra-drift.ps1')
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ac-root-' + [guid]::NewGuid().ToString('N'))
        New-PEApprovedConfig -List (New-List $Item) -SourceExportPath (New-ExportCopy 'entra.ps1') -TargetExportPath (New-ExportCopy $Target) `
            -TargetTenantDomain 'contoso-dev.onmicrosoft.com' -DataRoot $root -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
    }
    function Item { param ($Action, $Key, [string[]]$Excluded = @()) @{ Action = $Action; ResourceType = 'AADGroup'; Key = $Key; ExcludedProperties = $Excluded } }
}

Describe 'New-PEApprovedConfig outcomes that need no generation' {
    It 'is NoActionRequired for every item when Dev already matches' {
        $r = Get-Approved @((Item Create 'Finance'), (Item Update 'Sales'), (Item Remove 'Marketing')) -Target 'entra.ps1'
        @($r.Items.Outcome | Select-Object -Unique) | Should -Be @('NoActionRequired')
        @($r.Configs).Count | Should -Be 0
    }

    It 'skips a Remove of an object PreProd also has' {
        $r = Get-Approved @((Item Remove 'Finance')) -Target 'entra.ps1'
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*PreProd*'
    }

    It 'skips a Create that exists but differs' {
        $r = Get-Approved @((Item Create 'Sales'))
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*differs*'
    }

    It 'skips an Update whose object is gone' {
        $r = Get-Approved @((Item Update 'Finance'))
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*no longer exists*'
    }

    It 'skips an item a noise rule suppressed (an expected difference between the tenants), and says which rule' {
        $viva = 'Group for Answers in Viva Engage 1'
        $source = New-ExportCopy 'entra.ps1'
        $file = Join-Path $source 'export.ps1'
        Set-Content -LiteralPath $file -Value ((Get-Content -LiteralPath $file -Raw) -replace 'Finance', $viva) -Encoding utf8
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ac-root-' + [guid]::NewGuid().ToString('N'))
        $r = New-PEApprovedConfig -List (New-List @((Item Create $viva))) -SourceExportPath $source -TargetExportPath (New-ExportCopy 'entra-drift.ps1') `
            -TargetTenantDomain 'contoso-dev.onmicrosoft.com' -SourceTenantDomain 'contoso-pre.onmicrosoft.com' -DataRoot $root -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*viva-engage-groups*'
        @($r.Configs).Count | Should -Be 0
    }

    It 'skips an item the comparison cannot match to one object' {
        $r = Get-Approved @((Item Create 'Nobody'))
        $r.Items[0].Outcome | Should -Be 'Skipped'
    }

    It 'keeps Dev''s value for an excluded property, so an Update of only that property needs no action' {
        $r = Get-Approved @((Item Update 'Sales' -Excluded @('MailNickname')))
        $r.Items[0].Outcome | Should -Be 'NoActionRequired'
    }

    It 'returns one row per approved item, in the order of the list' {
        $r = Get-Approved @((Item Remove 'Marketing'), (Item Create 'Finance'), (Item Update 'Sales'))
        @($r.Items.Key) | Should -Be @('Marketing', 'Finance', 'Sales')
    }
}

Describe 'New-PEApprovedConfig generation' -Tag 'Slow' {
    It 'creates, updates and removes only the approved items' {
        $r = Get-Approved @((Item Create 'Finance'), (Item Update 'Sales'), (Item Remove 'Marketing'))
        @($r.Items.Outcome | Select-Object -Unique) | Should -Be @('ToApply')
        $changes = @($r.Configs | Where-Object Phase -EQ 'Changes')
        $removals = @($r.Configs | Where-Object Phase -EQ 'Removals')
        $changes.Count | Should -Be 1
        $removals.Count | Should -Be 1
        $changes[0].ResourceType | Should -Be 'AADGroup'
        $changes[0].ItemCount | Should -Be 2
        $changes[0].Text | Should -BeLike '*Finance*'
        $changes[0].Text | Should -BeLike '*Sales*'
        $changes[0].Text | Should -Not -BeLikeExactly '*AADGroup-Marketing*'
        $removals[0].Text | Should -BeLike '*Marketing*'
        $removals[0].Text | Should -Not -BeLikeExactly '*AADGroup-Finance*'
        @($r.Configs.Phase) | Should -Be @('Changes', 'Removals')
    }

    It 'does not plan a group that is not in the list' {
        $r = Get-Approved @((Item Create 'Finance'))
        @($r.Configs).Count | Should -Be 1
        $r.Configs[0].Text | Should -Not -BeLikeExactly '*AADGroup-Sales*'
        $r.Configs[0].Text | Should -Not -BeLikeExactly '*AADGroup-Marketing*'
    }

    It 'names each configuration after its type and phase' {
        $r = Get-Approved @((Item Create 'Finance'), (Item Remove 'Marketing'))
        @($r.Configs.ConfigurationName) | Should -Be @('PE_AADGroup_Changes', 'PE_AADGroup_Removals')
        $r.Configs[0].Text | Should -BeLike '*Configuration PE_AADGroup_Changes*'
    }

    It 'fills ResourceId for ToApply items, in the form the LCM reports' {
        $r = Get-Approved @((Item Create 'Finance'), (Item Update 'Sales'))
        foreach ($row in $r.Items)
        {
            $row.ResourceId | Should -Match '\A\[AADGroup\]\S+\z'
            $row.ResourceId | Should -BeLike "*$($row.Key)*"
        }
    }

    It 'names the configuration of each ToApply item, and none for the others' {
        $r = Get-Approved @((Item Create 'Finance'), (Item Remove 'Marketing'), (Item Create 'Sales'))
        ($r.Items | Where-Object Key -eq 'Finance').ConfigurationName | Should -Be 'PE_AADGroup_Changes'
        ($r.Items | Where-Object Key -eq 'Marketing').ConfigurationName | Should -Be 'PE_AADGroup_Removals'
        ($r.Items | Where-Object Key -eq 'Sales').ConfigurationName | Should -BeNullOrEmpty
    }

    It 'marks an engine refusal NotGenerated with the engine''s message and generates the rest' {
        Mock -ModuleName PolicyEngine New-PERectifyPlan { throw 'refused for the test' } -ParameterFilter { $Action -eq 'Update' }
        $r = Get-Approved @((Item Create 'Finance'), (Item Update 'Sales'))
        ($r.Items | Where-Object Key -eq 'Sales').Outcome | Should -Be 'NotGenerated'
        ($r.Items | Where-Object Key -eq 'Sales').Reason | Should -Be 'refused for the test'
        ($r.Items | Where-Object Key -eq 'Finance').Outcome | Should -Be 'ToApply'
        @($r.Configs).Count | Should -Be 1
    }
}

Describe 'New-PEApprovedConfig when the generator returns no text' {
    It 'marks the items NotGenerated instead of leaving them ToApply with no configuration' {
        Mock -ModuleName PolicyEngine ConvertTo-PEDscConfig { '' }
        $r = Get-Approved @((Item Create 'Finance'))
        $r.Items[0].Outcome | Should -Be 'NotGenerated'
        $r.Items[0].Reason | Should -BeLike '*no configuration*'
        @($r.Configs).Count | Should -Be 0
    }
}

Describe 'New-PEApprovedConfig from a Blueprint' -Tag 'Slow' {
    BeforeAll {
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
    function New-Group ([string]$Name) { New-Block 'AADGroup' $Name "MailNickname = `"$Name`"; SecurityEnabled = `$True; MailEnabled = `$False;" }

    function New-BlueprintFile ([string[]]$Block, [string[]]$MustBeEmpty = @())
    {
        $file = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        $prod = New-PEStateFromExport -Path (New-Export -Block $Block) -TenantId 'contoso.onmicrosoft.com'
        $records = @(Select-PEBlueprintRecord -Record $prod.Records -Include '*' | ForEach-Object { ConvertTo-PEToken -Record $_ -Map $script:Prod })
        Save-PEBlueprintFile -Path $file -Record $records -MustBeEmpty $MustBeEmpty -SourceTenant 'Prod' -SavedBy 'Test'
        $file
    }
    function New-BlueprintList ([string]$File, [object[]]$Item, [string]$TargetExport)
    {
        New-PEApprovedList -Tenant 'dev' -SourceTenant 'blueprint' -ApprovedBy 'andrew' -ModuleVersion $script:Pin -Item $Item `
            -Source @{ Run = '0'; ExportedAt = '2026-11-03T10:00:00Z'; Fingerprint = (Get-PEBlueprintFingerprint -Path $File -TokenMap $script:Dev) } `
            -Target @{ Run = '2'; ExportedAt = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); Fingerprint = (Get-PEExportFingerprint -Path $TargetExport) }
    }
    function Approve ($Action, $Type, $Key) { @{ Action = $Action; ResourceType = $Type; Key = $Key; ExcludedProperties = @() } }
    function Get-FromBlueprint ([string[]]$Blueprint, [string[]]$Tenant, [object[]]$Item, [string[]]$MustBeEmpty = @(), [hashtable]$Map = $script:Dev, [string[]]$ReadInLog = @())
    {
        $file = New-BlueprintFile -Block $Blueprint -MustBeEmpty $MustBeEmpty
        $export = New-Export -Block $Tenant
        # A type the export looked at and found nothing of has an Ok line in its log.
        foreach ($type in $ReadInLog) { Add-Content -LiteralPath (Join-Path $export 'export.log') -Encoding utf8 -Value "[1/1] Extracting [$type] using {CertificateThumbprint}...$([char]0x2705)`n$([char]0x231B) Export took {1 seconds} for {0 instances}`nSuccessful exports: {1}`nFailed exports: {0}`n$([char]0x2705) Export completed successfully." }
        New-PEApprovedConfig -List (New-BlueprintList $file $Item $export) -BlueprintPath $file -TokenMap $Map -TargetExportPath $export `
            -TargetTenantDomain 'fabrikam.onmicrosoft.com' -DataRoot (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
    }
    }

    It 'creates and updates with the Blueprint''s values and the target''s tokens' {
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant (New-Policy 'P' -State 'disabled' -User 'emergency@$OrganizationName') `
            -Item (Approve Create AADGroup G), (Approve Update AADConditionalAccessPolicy P)
        @($r.Items.Outcome) | Should -Be @('ToApply', 'ToApply') -Because ($r.Items.Reason -join '; ')
        $text = @($r.Configs.Text) -join "`n"
        $text | Should -Match "\(-join @\('emergency@', \`$OrganizationName\)\)"
        $text | Should -Not -Match 'contoso|\{\{'
        $text | Should -Match "State\s*=\s*'enabled'"
    }

    It 'removes an exclusive extra' {
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -User 'emergency@$OrganizationName'), (New-Policy 'Q') -Item (Approve Remove AADConditionalAccessPolicy Q)
        $r.Items[0].Outcome | Should -Be 'ToApply'
        $r.Configs[0].Phase | Should -Be 'Removals'
    }

    It 'removes the only item of a MustBeEmpty type' {
        $r = Get-FromBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G'), (New-Policy 'Q') -MustBeEmpty 'AADConditionalAccessPolicy' -Item (Approve Remove AADConditionalAccessPolicy Q)
        $r.Items[0].Outcome | Should -Be 'ToApply'
    }

    It 'skips a Remove of an information item' {
        $r = Get-FromBlueprint -Blueprint (New-Group 'G') -Tenant (New-Group 'G'), (New-Group 'Other') -Item (Approve Remove AADGroup Other)
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*information*'
        @($r.Configs).Count | Should -Be 0
    }

    It 'skips an item with an unresolved token and says which' {
        $map = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com' }
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Group 'G') -Map $map -Item (Approve Create AADConditionalAccessPolicy P)
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*BreakGlass*'
    }

    It 'creates a group before the policy that uses it' {
        $policy = New-Block 'AADConditionalAccessPolicy' 'P' 'State = "enabled"; ExcludeGroups = @("Exempt");'
        $r = Get-FromBlueprint -ReadInLog AADConditionalAccessPolicy -Blueprint $policy, (New-Group 'Exempt') -Tenant (New-Group 'G') -Item (Approve Create AADConditionalAccessPolicy P), (Approve Create AADGroup Exempt)
        @($r.Configs.ResourceType) | Should -Be @('AADGroup', 'AADConditionalAccessPolicy')
    }

    It 'creates a policy as report-only when nobody is excluded in the tenant, and says so' {
        # The tenant's users were exported, and the excluded one is not among them.
        $r = Get-FromBlueprint -ReadInLog AADConditionalAccessPolicy -Blueprint (New-Policy 'P') -Tenant (New-Group 'G'), (New-Block 'AADUser' 'x' 'UserPrincipalName = "x@$OrganizationName";') -Item @(Approve Create AADConditionalAccessPolicy P)
        $r.Items[0].Outcome | Should -Be 'ToApply'
        $r.Items[0].Reason | Should -Be 'created as report-only: nobody is excluded in this tenant yet'
        $r.Configs[0].Text | Should -Match "State\s*=\s*'enabledForReportingButNotEnforced'"
    }

    It 'leaves a disabled policy disabled' {
        $r = Get-FromBlueprint -ReadInLog AADConditionalAccessPolicy -Blueprint (New-Policy 'P' -State 'disabled') -Tenant (New-Group 'G') -Item @(Approve Create AADConditionalAccessPolicy P)
        $r.Items[0].Reason | Should -BeNullOrEmpty
        $r.Configs[0].Text | Should -Match "State\s*=\s*'disabled'"
    }

    It 'keeps a disabled policy disabled when the Update keeps the tenant''s State' {
        $item = @{ Action = 'Update'; ResourceType = 'AADConditionalAccessPolicy'; Key = 'P'; ExcludedProperties = @('State') }
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -State 'disabled' -User 'nobody@$OrganizationName'), (New-Block 'AADUser' 'x' 'UserPrincipalName = "x@$OrganizationName";') -Item @($item)
        $r.Items[0].Outcome | Should -Be 'ToApply'
        $r.Configs[0].Text | Should -Match "State\s*=\s*'disabled'"
    }

    It 'does not switch off a policy that is enforced now: the Update is skipped' {
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -User 'nobody@$OrganizationName'), (New-Block 'AADUser' 'x' 'UserPrincipalName = "x@$OrganizationName";') -Item @(Approve Update AADConditionalAccessPolicy P)
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*enforced now*'
        @($r.Configs).Count | Should -Be 0
    }

    It 'updates a policy that is not enforced now as report-only' {
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P') -Tenant (New-Policy 'P' -State 'disabled' -User 'nobody@$OrganizationName'), (New-Block 'AADUser' 'x' 'UserPrincipalName = "x@$OrganizationName";') -Item @(Approve Update AADConditionalAccessPolicy P)
        $r.Items[0].Outcome | Should -Be 'ToApply'
        $r.Configs[0].Text | Should -Match "State\s*=\s*'enabledForReportingButNotEnforced'"
    }

    It 'skips rather than downgrades when the export did not read the groups completely' {
        $policy = New-Block 'AADConditionalAccessPolicy' 'P' 'State = "enabled"; ExcludeGroups = @("Exempt");'
        $file = New-BlueprintFile -Block $policy, (New-Group 'Exempt')
        $export = New-Export -Block (New-Group 'Other'), (New-Policy 'Z')
        $cross = [string][char]0x274C
        Set-Content -LiteralPath (Join-Path $export 'export.log') -Encoding utf8 -Value "[1/1] Extracting [AADGroup] using {CertificateThumbprint}...`n    |---[1/1] x$cross`n    An error occurred while exporting resource {AADGroup}: Access denied.`n"
        $r = New-PEApprovedConfig -List (New-BlueprintList $file @(Approve Create AADConditionalAccessPolicy P) $export) -BlueprintPath $file -TokenMap $script:Dev -TargetExportPath $export `
            -TargetTenantDomain 'fabrikam.onmicrosoft.com' -DataRoot (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*AADGroup*export*'
    }

    It 'does not remove anything of a type that has an item whose name this tenant cannot fill in' {
        $map = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com' }
        $r = Get-FromBlueprint -Blueprint (New-Policy 'bg@contoso.onmicrosoft.com') -Tenant (New-Policy 'emergency@fabrikam.onmicrosoft.com') -Map $map `
            -Item @(Approve Remove AADConditionalAccessPolicy 'emergency@fabrikam.onmicrosoft.com')
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*BreakGlass*'
        @($r.Configs).Count | Should -Be 0
    }

    It 'skips rather than trusts an excluded user when the export failed to read users' {
        $file = New-BlueprintFile -Block (New-Policy 'P')
        $export = New-Export -Block (New-Group 'Other'), (New-Policy 'Z')
        $cross = [string][char]0x274C
        Set-Content -LiteralPath (Join-Path $export 'export.log') -Encoding utf8 -Value "[1/1] Extracting [AADUser] using {CertificateThumbprint}...`n    |---[1/1] x$cross`n    An error occurred while exporting resource {AADUser}: Access denied.`n"
        $r = New-PEApprovedConfig -List (New-BlueprintList $file @(Approve Create AADConditionalAccessPolicy P) $export) -BlueprintPath $file -TokenMap $script:Dev -TargetExportPath $export `
            -TargetTenantDomain 'fabrikam.onmicrosoft.com' -DataRoot (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -CompleteWorkload 'AAD' -WarningAction SilentlyContinue
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*AADUser*export*'
    }

    It 'says that a dynamic excluded group cannot be checked' {
        $policy = New-Block 'AADConditionalAccessPolicy' 'P' 'State = "enabled"; ExcludeGroups = @("Dyn");'
        $dynamic = New-Block 'AADGroup' 'Dyn' 'MailNickname = "Dyn"; SecurityEnabled = $True; MailEnabled = $False; MembershipRuleProcessingState = "On";'
        $r = Get-FromBlueprint -Blueprint $policy, $dynamic -Tenant $dynamic, (New-Policy 'Z') -Item @(Approve Create AADConditionalAccessPolicy P)
        $r.Items[0].Reason | Should -BeLike '*dynamic*'
    }

    It 'applies drift of a listed item that a noise rule matches' {
        $name = 'Group for Answers in Viva Engage 1'
        $r = Get-FromBlueprint -Blueprint (New-Group $name) -Tenant (New-Block 'AADGroup' $name 'MailNickname = "other"; SecurityEnabled = $True; MailEnabled = $False;') -Item @(Approve Update AADGroup $name)
        $r.Items[0].Outcome | Should -Be 'ToApply' -Because $r.Items[0].Reason
    }

    It 'does not create an item of a type the export never looked at' {
        $r = Get-FromBlueprint -Blueprint (New-Policy 'P'), (New-Group 'G') -Tenant (New-Group 'G') -Item @(Approve Create AADConditionalAccessPolicy P)
        $r.Items[0].Outcome | Should -Be 'Skipped'
        $r.Items[0].Reason | Should -BeLike '*not compared*'
    }
}
