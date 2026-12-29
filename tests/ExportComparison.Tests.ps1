BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures\upload'

    function New-ExportCopy
    {
        param ([string]$Fixture)
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-cmp-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:Fixtures $Fixture) -Destination (Join-Path $folder 'export.ps1')
        Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value '' -Encoding utf8
        $folder
    }
    function Invoke-Fixture
    {
        param ([object[]]$Decision = @())
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-cmp-root-' + [guid]::NewGuid().ToString('N'))
        Invoke-PEExportComparison -SourceExportPath (New-ExportCopy 'entra.ps1') -TargetExportPath (New-ExportCopy 'entra-drift.ps1') `
            -TargetTenantDomain 'contoso-dev.onmicrosoft.com' -DataRoot $root -CompleteWorkload 'AAD' -Decision $Decision -WarningAction SilentlyContinue
    }
}

Describe 'Invoke-PEExportComparison' {
    It 'finds the missing, target-only and changed group' {
        $r = Invoke-Fixture
        $open = @($r.Findings | Where-Object { $_.State -eq 'Open' -and $_.ResourceType -eq 'AADGroup' })
        ($open | Where-Object Kind -eq 'Missing').Key | Should -Be 'Finance'
        ($open | Where-Object Kind -eq 'TargetOnly').Key | Should -Be 'Marketing'
        $changed = $open | Where-Object Kind -eq 'Changed'
        $changed.Key | Should -Be 'Sales'
        @($changed.Differences.Property) | Should -Be @('MailNickname')
        $open.Count | Should -Be 3
    }

    It 'returns the pieces the callers need' {
        $r = Invoke-Fixture
        $r.PSObject.Properties.Name | Should -Contain 'Check'
        $r.PSObject.Properties.Name | Should -Contain 'Blueprint'
        $r.PSObject.Properties.Name | Should -Contain 'DataRoot'
        @($r.SourceState.Records).Count | Should -BeGreaterThan 0
    }

    It 'passes decisions through' {
        $decision = [pscustomobject]@{ Kind = 'PropertyExcluded'; Tenant = 'target'; ResourceType = 'AADGroup'; Key = 'Sales'; Property = 'MailNickname' }
        $r = Invoke-Fixture -Decision @($decision)
        $withDifferences = @($r.Findings | Where-Object { $_.Kind -eq 'Changed' -and $_.Key -eq 'Sales' -and @($_.Differences).Count -gt 0 })
        $withDifferences.Count | Should -Be 0
        # The other two findings are untouched.
        @($r.Findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -in 'Missing', 'TargetOnly' }).Count | Should -Be 2
    }
}

Describe 'Invoke-PEExportComparison -SourceTenantDomain (two different tenants)' {
    BeforeAll {
        function New-TenantExport
        {
            # A group whose id and description differ only by the name of its own tenant (a value that names the tenant, not a setting).
            param ([string]$TenantName, [string]$GroupId)
            $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-two-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $folder | Out-Null
            @"
# Generated with Microsoft365DSC version 2.26.1104.1
param (
)

Configuration Entra
{
    param (
    )

    `$OrganizationName = `$ConfigurationData.NonNodeData.OrganizationName

    Import-DscResource -ModuleName 'Microsoft365DSC' -ModuleVersion '2.26.1104.1'

    Node localhost
    {
        AADGroup "AADGroup-Sales"
        {
            ApplicationId         = `$ConfigurationData.NonNodeData.ApplicationId;
            DisplayName           = "Sales";
            Ensure                = "Present";
            Id                    = "$GroupId";
            MailEnabled           = `$False;
            Description          = "owner@$TenantName.onmicrosoft.com";
            MailNickname          = "sales";
            SecurityEnabled       = `$True;
            TenantId              = `$ConfigurationData.NonNodeData.TenantId;
        }
    }
}

Entra -ConfigurationData .\ConfigurationData.psd1
"@ | Set-Content -LiteralPath (Join-Path $folder 'export.ps1') -Encoding utf8
            Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value '' -Encoding utf8
            $folder
        }
        function Invoke-TwoTenants
        {
            param ([string]$SourceDomain)
            $arguments = @{ SourceExportPath = (New-TenantExport 'contoso-prod' 'bbbbbbbb-0000-0000-0000-000000000001'); TargetExportPath = (New-TenantExport 'contoso-dev' 'bbbbbbbb-0000-0000-0000-000000000002')
                TargetTenantDomain = 'contoso-dev.onmicrosoft.com'; DataRoot = (Join-Path ([System.IO.Path]::GetTempPath()) ('pe-two-root-' + [guid]::NewGuid().ToString('N'))); CompleteWorkload = 'AAD' }
            if ($SourceDomain) { $arguments.SourceTenantDomain = $SourceDomain }
            Invoke-PEExportComparison @arguments -WarningAction SilentlyContinue
        }
    }

    It 'shows a value that names the tenant as a difference when the source tenant is not given' {
        $open = @((Invoke-TwoTenants).Findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -eq 'Changed' -and $_.ResourceType -eq 'AADGroup' })
        $open.Count | Should -Be 1
        @($open.Differences.Property) | Should -Be @('Description')
    }

    It 'does not show it when the source is another tenant, so the group is identical' {
        $open = @((Invoke-TwoTenants -SourceDomain 'contoso-prod.onmicrosoft.com').Findings | Where-Object { $_.State -eq 'Open' })
        $open.Count | Should -Be 0
    }

    It 'still shows it when the source domain is the target''s own' {
        $open = @((Invoke-TwoTenants -SourceDomain 'contoso-dev.onmicrosoft.com').Findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -eq 'Changed' })
        $open.Count | Should -Be 1
    }
}

Describe 'Invoke-PEExportComparison with a section that only one export holds' {
    BeforeAll {
        function New-LoggedExport ([string]$Fixture, [string[]]$Type)
        {
            $folder = New-ExportCopy $Fixture
            $n = 0
            $lines = @(foreach ($t in $Type) { $n++; "[$n/$($Type.Count)] Extracting [$t] using {CertificateThumbprint}...$([char]0x2705)" })
            Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value $lines -Encoding utf8
            $folder
        }
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-cmp-root-' + [guid]::NewGuid().ToString('N'))
        $script:r = Invoke-PEExportComparison -SourceExportPath (New-LoggedExport 'entra.ps1' 'AADGroup') `
            -TargetExportPath (New-LoggedExport 'exchange.ps1' 'EXOAcceptedDomain') `
            -TargetTenantDomain 'contoso-dev.onmicrosoft.com' -DataRoot $root -CompleteWorkload 'AAD', 'EXO' -WarningAction SilentlyContinue
    }

    It 'says the type was not checked and reports nothing as missing or extra' {
        @($r.Findings | Where-Object { $_.State -eq 'Open' -and $_.Kind -ne 'NotChecked' }).Count | Should -Be 0
        $group = @($r.Findings | Where-Object ResourceType -eq 'AADGroup')
        $group.Count | Should -Be 1
        $domain = @($r.Findings | Where-Object ResourceType -eq 'EXOAcceptedDomain')
        $domain.Count | Should -Be 1
        $domain[0].Hint | Should -BeLike '*Exchange Online is not in both exports*'
    }
}
