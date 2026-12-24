BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Tool = Join-Path $PSScriptRoot '..\tools\Invoke-PEApprovedBuild.ps1'
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures'

    function New-ExportCopy
    {
        param ([string]$Fixture, [string]$Log = '')
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ab-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:Fixtures "upload\$Fixture") -Destination (Join-Path $folder 'export.ps1')
        Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value $Log -Encoding utf8
        $folder
    }

    # Builds a world: two export folders, a list pinned to them, an output folder path that must stay empty when a guard stops the run.
    function New-World
    {
        param ([string]$SourceLog = '', [string]$TargetLog = '', [datetime]$TargetExportedAt = [datetime]::UtcNow, [string]$Tenant = 'dev', [string]$SourceTenant = 'preprod', [object[]]$Item, [switch]$WrongTargetFingerprint)
        if (-not $Item) { $Item = @(@{ Action = 'Create'; ResourceType = 'AADGroup'; Key = 'Finance'; ExcludedProperties = @() }) }
        $source = New-ExportCopy 'entra.ps1' $SourceLog
        $target = New-ExportCopy 'entra-drift.ps1' $TargetLog
        $targetFp = if ($WrongTargetFingerprint) { 'f' * 64 } else { Get-PEExportFingerprint -Path $target }
        $list = New-PEApprovedList -Tenant $Tenant -SourceTenant $SourceTenant -ApprovedBy 'andrew' -ModuleVersion '2.26.1104.1' -Item $Item `
            -Source @{ Run = '101'; ExportedAt = '2026-11-03T10:00:00Z'; Fingerprint = (Get-PEExportFingerprint -Path $source) } `
            -Target @{ Run = '102'; ExportedAt = $TargetExportedAt.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); Fingerprint = $targetFp }
        $listPath = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ab-list-' + [guid]::NewGuid().ToString('N') + '.json')
        Save-PEApprovedList -List $list -Path $listPath
        [pscustomobject]@{ Source = $source; Target = $target; ListPath = $listPath; Out = (Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ab-out-' + [guid]::NewGuid().ToString('N'))) }
    }
    function Invoke-Build
    {
        param ($World, [int]$MaxAgeDays = 7, [hashtable]$Extra = @{})
        $messages = & $script:Tool -ListPath $World.ListPath -SourceExportPath $World.Source -TargetExportPath $World.Target `
            -TargetTenantDomain 'contoso-dev.onmicrosoft.com' -OutputPath $World.Out -MaxAgeDays $MaxAgeDays -NoCompile @Extra 6>&1 3>$null
        @($messages | ForEach-Object { "$_" })
    }
    function Assert-Stopped
    {
        param ([scriptblock]$Run, [string]$Pattern, $World)
        $thrown = $null
        try { & $Run | Out-Null } catch { $thrown = $_.Exception.Message }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown | Should -Match $Pattern
        (Test-Path -LiteralPath $World.Out) -and @(Get-ChildItem -LiteralPath $World.Out -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0 | Should -BeFalse
    }
}

Describe 'tools\Invoke-PEApprovedBuild.ps1 run-level guards' {
    It 'stops on a Dev export that is not the one the list names (fingerprint) and writes nothing' {
        $w = New-World -WrongTargetFingerprint
        Assert-Stopped { Invoke-Build $w } 'fingerprint' $w
    }

    It 'stops on an incomplete export when the failed component is a type the list touches' {
        $log = Get-Content (Join-Path $script:Fixtures 'export-log.txt') -Raw
        $w = New-World -TargetLog $log -Item @(@{ Action = 'Create'; ResourceType = 'EXOFocusedInbox'; Key = 'user@contoso.example'; ExcludedProperties = @() })
        Assert-Stopped { Invoke-Build $w } 'EXOFocusedInbox.*touches' $w
    }

    It 'does not stop on a failed component of a type the list does not touch, and says so' {
        $log = Get-Content (Join-Path $script:Fixtures 'export-log.txt') -Raw
        $w = New-World -TargetLog $log
        $out = Invoke-Build $w
        ($out -join "`n") | Should -Match 'failed component.*does not touch.*EXOFocusedInbox'
    }

    It 'stops on a Graph shortfall line' {
        $w = New-World -SourceLog "WARNING: [/deviceManagement/configurationPolicies] Graph reported 100 items but only 0 were returned (100% shortfall).`n"
        Assert-Stopped { Invoke-Build $w } 'Graph reported 100 items but only 0' $w
    }

    It 'stops when an export has no export.log' {
        $w = New-World
        Remove-Item -LiteralPath (Join-Path $w.Target 'export.log')
        Assert-Stopped { Invoke-Build $w } 'export\.log' $w
    }

    It 'stops when the Dev export is older than MaxAgeDays' {
        $w = New-World -TargetExportedAt ([datetime]::UtcNow.AddDays(-30))
        Assert-Stopped { Invoke-Build $w } 'older than|days old' $w
    }

    It 'stops when the Dev export is dated in the future (a hand-edited date)' {
        $w = New-World -TargetExportedAt ([datetime]::UtcNow.AddDays(3))
        Assert-Stopped { Invoke-Build $w } 'future' $w
    }

    It 'stops when the list is for another tenant than the one this pipeline applies to' {
        $w = New-World -Tenant 'contoso'
        Assert-Stopped { Invoke-Build $w } "tenant 'contoso'" $w
    }

    It 'applies to whichever tenant it is told to: a list for preprod is refused for dev and built with -ExpectedTenant preprod' {
        $w = New-World -Tenant 'preprod' -SourceTenant 'prod'
        Assert-Stopped { Invoke-Build $w } "tenant 'preprod'" $w
        $w2 = New-World -Tenant 'preprod' -SourceTenant 'prod'
        { Invoke-Build $w2 -Extra @{ ExpectedTenant = 'preprod'; ExpectedSourceTenant = 'prod' } } | Should -Not -Throw
    }

    It 'stops when the list''s source export is of another tenant than the one given as the source' {
        $w = New-World -Tenant 'preprod' -SourceTenant 'dev'
        Assert-Stopped { Invoke-Build $w -Extra @{ ExpectedTenant = 'preprod'; ExpectedSourceTenant = 'prod' } } "source export is of tenant 'dev'" $w
    }

    It 'an old list with no SourceTenant counts as PreProd''s' {
        $w = New-World
        $j = Get-Content $w.ListPath -Raw | ConvertFrom-Json -DateKind String
        $j.PSObject.Properties.Remove('SourceTenant')
        [System.IO.File]::WriteAllText($w.ListPath, ($j | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
        { Invoke-Build $w -Extra @{ ExpectedSourceTenant = 'preprod' } } | Should -Not -Throw
        $w2 = New-World
        $j2 = Get-Content $w2.ListPath -Raw | ConvertFrom-Json -DateKind String
        $j2.PSObject.Properties.Remove('SourceTenant')
        [System.IO.File]::WriteAllText($w2.ListPath, ($j2 | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
        Assert-Stopped { Invoke-Build $w2 -Extra @{ ExpectedSourceTenant = 'prod' } } "source export is of tenant 'preprod'" $w2
    }
}

Describe 'tools\Invoke-PEApprovedBuild.ps1 output' -Tag 'Slow' {
    It 'accepts a Dev export within MaxAgeDays' {
        $w = New-World -TargetExportedAt ([datetime]::UtcNow.AddDays(-6))
        { Invoke-Build $w } | Should -Not -Throw
    }

    It 'writes outcomes, summary and one script per type and phase' {
        $w = New-World -Item @(
            @{ Action = 'Create'; ResourceType = 'AADGroup'; Key = 'Finance'; ExcludedProperties = @() }
            @{ Action = 'Remove'; ResourceType = 'AADGroup'; Key = 'Marketing'; ExcludedProperties = @() })
        Invoke-Build $w | Out-Null
        $files = @(Get-ChildItem -LiteralPath $w.Out -File | ForEach-Object Name | Sort-Object)
        $files | Should -Contain 'outcomes.json'
        $files | Should -Contain 'summary.json'
        $files | Should -Contain '01-AADGroup-Changes.ps1'
        $files | Should -Contain '02-AADGroup-Removals.ps1'
        $outcomes = Get-Content (Join-Path $w.Out 'outcomes.json') -Raw | ConvertFrom-Json
        @($outcomes | Where-Object Outcome -EQ 'ToApply').Count | Should -Be 2
        (Get-Content (Join-Path $w.Out '01-AADGroup-Changes.ps1') -Raw) | Should -BeLike '*Configuration PE_AADGroup_Changes*'
    }

    It 'summary lines show per type and action counts, and the outcome totals add up to the approved items' {
        $w = New-World -Item @(
            @{ Action = 'Create'; ResourceType = 'AADGroup'; Key = 'Finance'; ExcludedProperties = @() }
            @{ Action = 'Update'; ResourceType = 'AADGroup'; Key = 'Sales'; ExcludedProperties = @() }
            @{ Action = 'Create'; ResourceType = 'AADGroup'; Key = 'Sales'; ExcludedProperties = @() })
        $messages = Invoke-Build $w
        $summary = Get-Content (Join-Path $w.Out 'summary.json') -Raw | ConvertFrom-Json
        @($summary.Lines) | Should -Contain 'Create 2 AADGroup'
        @($summary.Lines) | Should -Contain 'Update 1 AADGroup'
        ($messages -join "`n") | Should -Match 'Create 2 AADGroup'
        $total = $summary.Totals.ToApply + $summary.Totals.NoActionRequired + $summary.Totals.Skipped + $summary.Totals.NotGenerated
        $total | Should -Be 3
        $summary.Totals.Skipped | Should -Be 1
    }
}

Describe 'tools\Invoke-PEApprovedBuild.ps1 from a Blueprint' {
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

    function New-Policy ([string]$Name, [string]$State = 'enabled', [string]$User = 'bg@contoso.onmicrosoft.com')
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
    function New-BlueprintWorld
    {
        $file = New-BlueprintFile -Block (New-Group 'G')
        $export = New-Export -Block (New-Group 'Other')
        $listPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '-list.json')
        Save-PEApprovedList -List (New-BlueprintList $file (Approve Create AADGroup G) $export) -Path $listPath
        [pscustomobject]@{ File = $file; Export = $export; ListPath = $listPath; Out = (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) }
    }
    function Invoke-FromBlueprint ($World, $Map)
    {
        & $script:Tool -ListPath $World.ListPath -BlueprintPath $World.File -TokenMap $(if ($Map) { $Map } else { $script:Dev }) -TargetExportPath $World.Export `
            -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $World.Out -ExpectedSourceTenant 'blueprint' -NoCompile 6>$null 3>$null
    }
    }

    It 'builds from the Blueprint and records it as the source' {
        $w = New-BlueprintWorld
        $null = Invoke-FromBlueprint $w
        $summary = Get-Content (Join-Path $w.Out 'summary.json') -Raw | ConvertFrom-Json
        $summary.SourceTenant | Should -Be 'blueprint'
        $summary.Totals.ToApply | Should -Be 1
    }

    It 'refuses a list whose Blueprint fingerprint no longer matches' {
        $w = New-BlueprintWorld
        Add-Content -LiteralPath $w.File -Value ' '
        { Invoke-FromBlueprint $w } | Should -Throw '*Blueprint*changed since*'
        Test-Path -LiteralPath (Join-Path $w.Out 'summary.json') | Should -BeFalse
    }

    It 'refuses a Blueprint list built against an export, and the other way round' {
        $w = New-BlueprintWorld
        { & $script:Tool -ListPath $w.ListPath -SourceExportPath $w.Export -TargetExportPath $w.Export -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $w.Out -NoCompile } |
            Should -Throw '*-BlueprintPath*'
    }

    It 'refuses a list when the tenant''s values changed since it was approved' {
        $w = New-BlueprintWorld
        $map = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com'; Values = @{ BreakGlass = 'someone.else@fabrikam.onmicrosoft.com' } }
        { Invoke-FromBlueprint $w $map } | Should -Throw '*changed since*'
    }

    It 'writes no pipeline logging command from a tenant name' {
        $w = New-BlueprintWorld
        $listPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '-list.json')
        Save-PEApprovedList -List (New-BlueprintList $w.File (Approve Update AADGroup 'x ##vso[task.setvariable variable=a]b') $w.Export) -Path $listPath
        $w.ListPath = $listPath
        $out = @(& $script:Tool -ListPath $w.ListPath -BlueprintPath $w.File -TokenMap $script:Dev -TargetExportPath $w.Export -TargetTenantDomain 'fabrikam.onmicrosoft.com' -OutputPath $w.Out -NoCompile 6>&1 3>$null) -join "`n"
        $out | Should -Match 'Skipped: Update AADGroup'
        $out | Should -Not -Match '##vso\['
    }
}
