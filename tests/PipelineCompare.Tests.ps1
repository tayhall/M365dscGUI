BeforeAll {
    $script:Script = Join-Path $PSScriptRoot '..\pipelines\scripts\Invoke-PipelineCompare.ps1'

    # Stand-ins for the compare and report tools: each one records the arguments it got in <name>.args next to it.
    function New-Rig
    {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-cmp-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'config') | Out-Null
        $config = @{
            Dev     = "@{ TenantDomain = 'dev.onmicrosoft.com'; OrganizationName = 'dev.onmicrosoft.com'; KeyVault = 'dev-vault'; ShortName = 'dev'; ReaderAppId = '11111111-2222-3333-4444-555555555551'; WriterAppId = '11111111-2222-3333-4444-555555555552' }"
            PreProd = "@{ TenantDomain = 'preprod.onmicrosoft.com'; KeyVault = 'pre-vault'; ShortName = 'pre'; ReaderAppId = '11111111-2222-3333-4444-555555555553'; WriterAppId = '11111111-2222-3333-4444-555555555563' }"
            Prod    = "@{ TenantDomain = 'prod.onmicrosoft.com'; KeyVault = 'prod-vault'; ShortName = 'prod'; ReaderAppId = '11111111-2222-3333-4444-555555555554'; WriterAppId = '11111111-2222-3333-4444-555555555564' }"
        }
        foreach ($name in $config.Keys) { Set-Content (Join-Path $dir "config\$name.psd1") -Value $config[$name] }
        $record = '$args -join " " | Set-Content (Join-Path $PSScriptRoot ($MyInvocation.MyCommand.Name + ".args"))'
        Set-Content (Join-Path $dir 'compare.ps1') -Value ($record + "`n" + '$out = $args[$args.IndexOf("-OutputPath") + 1]; New-Item -ItemType Directory -Force $out | Out-Null; ''{"OpenFindings":2,"ByKind":"x","Manual":0}'' | Set-Content (Join-Path $out "summary.json")')
        Set-Content (Join-Path $dir 'report.ps1') -Value $record
        $dir
    }
    function Invoke-Compare
    {
        param ([string]$Rig, [hashtable]$Arguments = @{})
        $env:PE_TEST_HOOKS = '1'
        $out = Join-Path $Rig 'out'
        try
        {
            & $script:Script -SourceExportPath 'S' -TargetExportPath 'T' -OutputPath $out -PreProdRun '101' -DevRun '102' `
                -ConfigPath (Join-Path $Rig 'config') -CompareTool (Join-Path $Rig 'compare.ps1') -ReportTool (Join-Path $Rig 'report.ps1') @Arguments 6>&1 3>&1 | Out-Null
        }
        finally { Remove-Item Env:PE_TEST_HOOKS -ErrorAction SilentlyContinue }
        $out
    }
    function Get-Args { param ([string]$Rig, [string]$Name) $f = Join-Path $Rig "$Name.ps1.args"; if (Test-Path $f) { (Get-Content $f -Raw) } else { $null } }
}

Describe 'pipelines\scripts\Invoke-PipelineCompare.ps1 source and target tenant' {
    It 'the default call is PreProd to Dev: reads nothing from a tenant, does not compile, and builds an approvable report' {
        $rig = New-Rig
        $null = Invoke-Compare $rig
        $compare = Get-Args $rig 'compare'
        $compare | Should -Not -Match '-Compile'
        $compare | Should -Not -Match 'CertificateThumbprint|-ApplicationId'
        $compare | Should -Match '-TargetTenantDomain dev\.onmicrosoft\.com'
        (Get-Args $rig 'report') | Should -Match '-SourceRun 101 -TargetRun 102'
        (Get-Args $rig 'report') | Should -Not -Match 'ReadOnlyReason'
    }

    It 'Prod to PreProd builds an approvable report with its own summary' {
        $rig = New-Rig
        $out = Invoke-Compare $rig @{ SourceTenant = 'Prod'; TargetTenant = 'PreProd' }
        $compare = Get-Args $rig 'compare'
        $compare | Should -Not -Match '-Compile'
        $compare | Should -Match '-TargetTenantDomain preprod\.onmicrosoft\.com'
        $report = Get-Args $rig 'report'
        $report | Should -Not -Match 'ReadOnlyReason'
        $report | Should -Match '-SourceLabel Prod'
        $report | Should -Match '-TargetLabel PreProd'
        $report | Should -Match '-Tenant preprod'
        $report | Should -Match '-TargetTenantDomain preprod\.onmicrosoft\.com'
        $summary = Get-Content (Join-Path $out 'summary.json') -Raw | ConvertFrom-Json
        $summary.SourceTenant | Should -Be 'Prod'
        $summary.TargetTenant | Should -Be 'PreProd'
        $summary.SourceExportRun | Should -Be '101'
        $summary.TargetExportRun | Should -Be '102'
    }

    It 'Prod to Dev is approvable like any other pair, with a report without a read-only reason' {
        $rig = New-Rig
        $null = Invoke-Compare $rig @{ SourceTenant = 'Prod'; TargetTenant = 'Dev' }
        (Get-Args $rig 'report') | Should -Not -Match 'ReadOnlyReason'
        (Get-Args $rig 'report') | Should -Match '-SourceLabel Prod -TargetLabel Dev'
    }

    It 'Dev to PreProd works the other way round (promote)' {
        $rig = New-Rig
        $null = Invoke-Compare $rig @{ SourceTenant = 'Dev'; TargetTenant = 'PreProd' }
        (Get-Args $rig 'report') | Should -Match '-SourceLabel Dev -TargetLabel PreProd'
    }

    It 'needs no Writer app, Key Vault or certificate of the target: only its domain' {
        $rig = New-Rig
        Set-Content (Join-Path $rig 'config\Prod.psd1') -Value "@{ TenantDomain = 'prod.onmicrosoft.com'; ShortName = 'prod'; ReaderAppId = '11111111-2222-3333-4444-555555555554' }"
        { Invoke-Compare $rig @{ SourceTenant = 'Dev'; TargetTenant = 'Prod' } } | Should -Not -Throw
        (Get-Args $rig 'compare') | Should -Match '-TargetTenantDomain prod\.onmicrosoft\.com'
    }

    It 'has no parameter that reaches a certificate: no ConnectScript, no MofLayout' {
        $cmd = Get-Command $script:Script
        $cmd.Parameters.Keys | Should -Not -Contain 'ConnectScript'
        $cmd.Parameters.Keys | Should -Not -Contain 'MofLayout'
        (Get-Content $script:Script -Raw) | Should -Not -Match 'Thumbprint|Connect-PipelineTenant|-Compile'
    }

    It 'with -Workload AAD only AAD is complete, in the compare, the report and the summary (PreProd to Dev)' {
        $rig = New-Rig
        $out = Invoke-Compare $rig @{ Workload = 'AAD' }
        (Get-Args $rig 'compare') | Should -Match '-CompleteWorkload AAD\b(?!,)'
        (Get-Args $rig 'report') | Should -Match '-CompleteWorkload AAD\b(?!,)'
        (Get-Content (Join-Path $out 'summary.json') -Raw | ConvertFrom-Json).Workload | Should -Be 'AAD'
    }

    It 'with Full (the default) the complete workloads are still the default list' {
        $rig = New-Rig
        $out = Invoke-Compare $rig
        (Get-Args $rig 'compare') | Should -Match '-CompleteWorkload AAD,Intune,EXO,Teams,SC,SPO,OD'
        (Get-Content (Join-Path $out 'summary.json') -Raw | ConvertFrom-Json).Workload | Should -Be 'Full'
    }

    It 'refuses a workload that is not letters and digits' {
        $rig = New-Rig
        { Invoke-Compare $rig @{ Workload = 'AAD; x' } } | Should -Throw
    }

    It 'the same tenant on both sides stops and names Tenant changes, before anything runs' {
        $rig = New-Rig
        { Invoke-Compare $rig @{ SourceTenant = 'Dev'; TargetTenant = 'Dev' } } | Should -Throw '*Tenant changes*'
        (Get-Args $rig 'report') | Should -BeNullOrEmpty
    }

    It 'refuses the test hooks unless PE_TEST_HOOKS is 1' {
        $rig = New-Rig
        { & $script:Script -SourceExportPath 'S' -TargetExportPath 'T' -OutputPath (Join-Path $rig 'o') -ConfigPath (Join-Path $rig 'config') } | Should -Throw '*test hooks*'
    }
}

Describe 'pipelines\scripts\Invoke-PipelineCompare.ps1 from the Blueprint' {
    BeforeAll {
        Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
        $pin = InModuleScope PolicyEngine { Get-PEPinnedVersion -Name Microsoft365DSC }
        $script:Rig = New-Rig
        $export = Join-Path $script:Rig 'T'
        New-Item -ItemType Directory -Path $export | Out-Null
        Copy-Item (Join-Path $PSScriptRoot 'fixtures\export-log-filtered-single.txt') (Join-Path $export 'export.log')
        Set-Content (Join-Path $export 'export.ps1') -Encoding utf8 -Value @"
# Generated with Microsoft365DSC version $pin
param (
)

Configuration Entra
{
    param (
    )

    `$OrganizationName = `$ConfigurationData.NonNodeData.OrganizationName

    Import-DscResource -ModuleName 'Microsoft365DSC' -ModuleVersion '$pin'

    Node localhost
    {
        AADConditionalAccessPolicy "AADConditionalAccessPolicy-one"
        {
            DisplayName = "Added by hand";
            Ensure      = "Present";
            State       = "enabled";
        }
    }
}

Entra -ConfigurationData .\ConfigurationData.psd1
"@
        $script:Blueprint = Join-Path $script:Rig 'Blueprint.json'
        $wanted = [pscustomobject]@{ ResourceType = 'AADConditionalAccessPolicy'; Key = 'Required'; Workload = 'Entra ID'; TenantId = ''; Properties = @{ DisplayName = 'Required'; State = 'enabled' } }
        Save-PEBlueprintFile -Path $script:Blueprint -Record $wanted -SourceTenant 'Prod' -SavedBy 'Test'
        $env:PE_TEST_HOOKS = '1'
        $script:Out = Join-Path $script:Rig 'out'
        try
        {
            $script:Log = & $script:Script -SourceTenant Blueprint -TargetTenant Dev -TargetExportPath $export -OutputPath $script:Out -DevRun '102' `
                -CompleteWorkloads AAD -ConfigPath (Join-Path $script:Rig 'config') -BlueprintPath $script:Blueprint 6>&1 3>&1 | Out-String
        }
        finally { Remove-Item Env:PE_TEST_HOOKS -ErrorAction SilentlyContinue }
    }

    It 'writes the report and puts Compliance in the summary' {
        Get-Content (Join-Path $script:Out 'drift-report.html') -Raw | Should -Match '"Compliance":\{'
        $summary = Get-Content (Join-Path $script:Out 'summary.json') -Raw | ConvertFrom-Json
        $summary.SourceTenant | Should -Be 'Blueprint'
        $summary.Compliance.BlueprintItems | Should -Be 1
        $summary.Compliance.Matching | Should -Be 0
        $summary.Compliance.Extras | Should -Be 1
        $summary.DriftOpen | Should -Be 2
        $script:Log | Should -Match 'Blueprint: 0 of 1'
    }

    It 'has the Edit Blueprint screen only for the tenant the Blueprint is taken from' {
        (Get-Content (Join-Path $script:Out 'drift-report.html') -Raw) | Should -Match 'id="report-blueprint"></script>'
    }

    It 'writes the findings and no configuration text' {
        Join-Path $script:Out 'drift.json' | Should -Exist
        Join-Path $script:Out 'drift.csv' | Should -Exist
        @(Get-ChildItem -LiteralPath $script:Out -Recurse -Filter '*.ps1').Count | Should -Be 0
    }
}
