BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Tool = (Resolve-Path "$PSScriptRoot\..\tools\Export-M365DscTenant.ps1").Path
    $script:Pwsh = (Get-Process -Id $PID).Path

    function Invoke-ToolBindingProbe
    {
        # Runs ONLY the real tool's param block and its first statement (the Workloads normalisation) in a child
        # `pwsh -File`, exactly as Invoke-PEFullCheck starts the tool, and returns what was bound. No tenant call.
        param ([string[]]$ArgumentList)

        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Tool, [ref]$null, [ref]$null)
        $paramText = $ast.ParamBlock.Extent.Text
        $first = $ast.EndBlock.Statements[0].Extent.Text
        $probe = Join-Path $TestDrive ('probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $body = "$paramText`n$first`n[pscustomobject]@{ Role = `$Role; Workloads = @(`$Workloads); OutputPath = `$OutputPath; Components = @(`$Components) } | ConvertTo-Json -Compress`n"
        Set-Content -LiteralPath $probe -Value $body
        $output = & $script:Pwsh -NoProfile -File $probe @ArgumentList 2>&1
        if ($LASTEXITCODE -ne 0)
        {
            throw "probe failed: $($output -join ' ')"
        }
        return ($output | Select-Object -Last 1 | ConvertFrom-Json)
    }
}

Describe 'tools\Export-M365DscTenant.ps1 parameter binding (offline)' {
    It 'splits a comma-joined value and trims blanks' {
        $bound = Invoke-ToolBindingProbe -ArgumentList @('-Workloads', 'AAD, Intune,,EXO')
        @($bound.Workloads) | Should -Be @('AAD', 'Intune', 'EXO')
    }

    It 'still accepts an array in-process' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Tool, [ref]$null, [ref]$null)
        $probe = [scriptblock]::Create($ast.ParamBlock.Extent.Text + "`n" + $ast.EndBlock.Statements[0].Extent.Text + "`n@(`$Workloads)")
        @(& $probe -Workloads 'AAD', 'EXO') | Should -Be @('AAD', 'EXO')
    }

    It 'documents the failure the old call had: an array through -File lands in -Role' {
        { Invoke-ToolBindingProbe -ArgumentList @('-Workloads', 'AAD', 'Intune') } | Should -Throw '*Role*'
    }
}

Describe 'Split-PEExportComponent' {
    It 'puts the components of a workload that needs its own process apart, keeping the order of the rest' {
        $split = & (Get-Module PolicyEngine) { Split-PEExportComponent -Component 'TeamsMeetingPolicy', 'AADGroup', 'SCRoleGroup', 'EXOAcceptedDomain', 'SCComplianceTag' }
        @($split.Main) | Should -Be @('TeamsMeetingPolicy', 'AADGroup', 'EXOAcceptedDomain')
        @($split.Isolated) | Should -Be @('SCRoleGroup', 'SCComplianceTag')
    }

    It 'has nothing apart when no component needs its own process, and nothing in Main when all do' {
        $none = & (Get-Module PolicyEngine) { Split-PEExportComponent -Component 'AADGroup', 'EXOAcceptedDomain' }
        @($none.Isolated).Count | Should -Be 0
        @($none.Main).Count | Should -Be 2
        $all = & (Get-Module PolicyEngine) { Split-PEExportComponent -Component 'SCRoleGroup' }
        @($all.Main).Count | Should -Be 0
        @($all.Isolated) | Should -Be @('SCRoleGroup')
    }

    It 'takes the workloads from Data\Workloads.psd1 (only Security and Compliance today)' {
        $prefixes = @(& (Get-Module PolicyEngine) { Get-PEOwnProcessPrefix })
        $prefixes | Should -Be @('SC')
    }
}

Describe 'Merge-PEExportPart' {
    BeforeEach {
        $script:Main = Join-Path $TestDrive ('main-' + [guid]::NewGuid().ToString('N'))
        $script:Part = Join-Path $TestDrive ('part-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Main, $script:Part | Out-Null
        Copy-Item (Join-Path $PSScriptRoot 'fixtures\mini-export.ps1') (Join-Path $script:Main 'export.ps1')
        Set-Content -LiteralPath (Join-Path $script:Main 'export.log') -Value @('Exporting Microsoft 365 configuration for Components: AADGroup', '[1/1] Extracting [AADGroup] using {CertificateThumbprint}...✅')
        @'
# Generated with Microsoft365DSC version 2.26.1104.1
param (
)

Configuration export
{
    param (
    )

    $OrganizationName = $ConfigurationData.NonNodeData.OrganizationName

    Import-DscResource -ModuleName 'Microsoft365DSC' -ModuleVersion '2.26.1104.1'

    Node localhost
    {
        SCRoleGroup "SCRoleGroup-Help"
        {
            ApplicationId         = $ConfigurationData.NonNodeData.ApplicationId;
            CertificateThumbprint = $ConfigurationData.NonNodeData.CertificateThumbprint;
            Description           = "";
            DisplayName           = "Help";
            Ensure                = "Present";
            Name                  = "Help";
            Roles                 = @("MyBaseOptions");
            TenantId              = $ConfigurationData.NonNodeData.TenantId;
        }
    }
}

export -ConfigurationData .\ConfigurationData.psd1
'@ | Set-Content -LiteralPath (Join-Path $script:Part 'export.ps1')
        Set-Content -LiteralPath (Join-Path $script:Part 'export.log') -Value @('Exporting Microsoft 365 configuration for Components: SCRoleGroup', '[1/1] Extracting [SCRoleGroup] using {CertificateThumbprint}...✅')
    }

    It 'puts the resources of the part into the main export and appends its log' {
        & (Get-Module PolicyEngine) { Merge-PEExportPart -Path $args[0] -PartPath $args[1] } $script:Main $script:Part
        $records = @(& (Get-Module PolicyEngine) { Read-PEExport -Path (Join-Path $args[0] 'export.ps1') } $script:Main)
        ($records.ResourceType | Sort-Object -Unique) | Should -Contain 'SCRoleGroup'
        ($records.ResourceType | Sort-Object -Unique) | Should -Contain 'AADGroup'
        @($records | Where-Object ResourceType -EQ 'SCRoleGroup').Count | Should -Be 1
        @($records | Where-Object ResourceType -EQ 'AADGroup').Count | Should -BeGreaterThan 1
        $log = Get-Content -LiteralPath (Join-Path $script:Main 'export.log')
        $log -join "`n" | Should -Match 'Extracting \[AADGroup\]'
        $log -join "`n" | Should -Match 'Extracting \[SCRoleGroup\]'
        @(& (Get-Module PolicyEngine) { Read-PEExportLog -Path (Join-Path $args[0] 'export.log') -Warnings ([System.Collections.Generic.List[string]]::new()) } $script:Main | Where-Object Status -NE 'Ok').Count | Should -Be 0
    }

    It 'keeps every resource: the merged file holds as many resource blocks as the two files together' {
        $count = { param ($p) @([regex]::Matches((Get-Content -LiteralPath $p -Raw), '(?m)^        [A-Za-z0-9]+ "[^"]*"\s*$')).Count }
        $before = (& $count (Join-Path $script:Main 'export.ps1')) + (& $count (Join-Path $script:Part 'export.ps1'))
        & (Get-Module PolicyEngine) { Merge-PEExportPart -Path $args[0] -PartPath $args[1] } $script:Main $script:Part
        (& $count (Join-Path $script:Main 'export.ps1')) | Should -Be $before
    }

    It 'refuses a part that is not in the generated layout and leaves the main export untouched' {
        Set-Content -LiteralPath (Join-Path $script:Part 'export.ps1') -Value 'not an export'
        $before = Get-Content -LiteralPath (Join-Path $script:Main 'export.ps1') -Raw
        { & (Get-Module PolicyEngine) { Merge-PEExportPart -Path $args[0] -PartPath $args[1] } $script:Main $script:Part } | Should -Throw '*layout*'
        Get-Content -LiteralPath (Join-Path $script:Main 'export.ps1') -Raw | Should -Be $before
        (Get-Content -LiteralPath (Join-Path $script:Main 'export.log') -Raw) | Should -Not -Match 'SCRoleGroup'
    }
}

Describe 'Remove-PEExportPart' {
    BeforeEach {
        $script:PartDir = Join-Path $TestDrive ('part-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:PartDir | Out-Null
        Set-Content -LiteralPath (Join-Path $script:PartDir 'export.ps1') -Value 'x'
    }

    It 'removes the folder of a merged part' {
        (& (Get-Module PolicyEngine) { Remove-PEExportPart -PartPath $args[0] } $script:PartDir) | Should -BeTrue
        Test-Path -LiteralPath $script:PartDir | Should -BeFalse
    }

    It 'never throws when a file in it is held by another process (antivirus, indexer): it warns and leaves the folder' {
        $held = [System.IO.File]::Open((Join-Path $script:PartDir 'export.ps1'), 'Open', 'ReadWrite', 'None')
        try
        {
            $result = & (Get-Module PolicyEngine) { Remove-PEExportPart -PartPath $args[0] -Attempts 2 -DelayMilliseconds 10 -WarningVariable w -WarningAction SilentlyContinue; $w } $script:PartDir
            @($result) -join ' ' | Should -BeLike '*not removed*'
        }
        finally { $held.Dispose() }
        Test-Path -LiteralPath $script:PartDir | Should -BeTrue
    }

    It 'tries again, so a file that is released a moment later does not matter' {
        $path = Join-Path $script:PartDir 'export.ps1'
        $held = [System.IO.File]::Open($path, 'Open', 'ReadWrite', 'None')
        $release = Start-ThreadJob -ScriptBlock { Start-Sleep -Milliseconds 600; ($using:held).Dispose() }
        (& (Get-Module PolicyEngine) { Remove-PEExportPart -PartPath $args[0] -Attempts 20 -DelayMilliseconds 200 } $script:PartDir) | Should -BeTrue
        $release | Wait-Job | Remove-Job
        Test-Path -LiteralPath $script:PartDir | Should -BeFalse
    }
}
Describe 'Test-PEExportPartFailed' {
    BeforeEach {
        $script:PartDir = Join-Path $TestDrive ('part-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:PartDir | Out-Null
    }

    It 'is false when the log reports no failed exports' {
        Set-Content -LiteralPath (Join-Path $script:PartDir 'export.log') -Value @('Successful exports: {7}', 'Failed exports: {0}')
        & (Get-Module PolicyEngine) { Test-PEExportPartFailed -PartPath $args[0] } $script:PartDir | Should -BeFalse
    }

    It 'is true when a dropped connection made Microsoft365DSC skip the rest' {
        Set-Content -LiteralPath (Join-Path $script:PartDir 'export.log') -Value @('An error occurred while exporting resource {SCLabelPolicy}: Connection to SecurityComplianceCenter failed earlier in this session: A task was canceled. Skipping.', 'Successful exports: {7}', 'Failed exports: {11}')
        & (Get-Module PolicyEngine) { Test-PEExportPartFailed -PartPath $args[0] } $script:PartDir | Should -BeTrue
    }

    # Types the app has no role for fail every time; running the whole part again only doubles the time.
    It 'is false when types failed for another reason' {
        Set-Content -LiteralPath (Join-Path $script:PartDir 'export.log') -Value @('An error occurred while exporting resource {SCComplianceCase}: The term ''Get-ComplianceCase'' is not recognized', 'Successful exports: {30}', 'Failed exports: {10}')
        & (Get-Module PolicyEngine) { Test-PEExportPartFailed -PartPath $args[0] } $script:PartDir | Should -BeFalse
    }

    It 'is true when there is no log or no summary line (the export did not finish)' {
        & (Get-Module PolicyEngine) { Test-PEExportPartFailed -PartPath $args[0] } $script:PartDir | Should -BeTrue
        Set-Content -LiteralPath (Join-Path $script:PartDir 'export.log') -Value 'Starting export'
        & (Get-Module PolicyEngine) { Test-PEExportPartFailed -PartPath $args[0] } $script:PartDir | Should -BeTrue
    }
}

Describe 'Remove-PESkippedComponent' {
    It 'drops the per-user and per-mailbox types and keeps tenant settings, in order' {
        Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue
        $kept = @(& (Get-Module PolicyEngine) { Remove-PESkippedComponent -Component 'AADUser', 'AADGroup', 'EXOMailboxSettings', 'EXOManagementRoleEntry', 'TeamsUser', 'SPOUserProfileProperty', 'SPOPropertyBag', 'EXOMailboxPlan' })
        $kept | Should -Be @('AADGroup', 'EXOManagementRoleEntry', 'SPOPropertyBag', 'EXOMailboxPlan')
    }

    It 'never exports built-in definitions or investigation records, and users only when asked' {
        Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue
        $all = 'SCDLPSensitiveInformationType', 'SCDLPSensitiveInformationTypeRulePackage', 'SCComplianceCase', 'SCComplianceSearch', 'SCComplianceSearchAction', 'SCCaseHoldPolicy', 'SCCaseHoldRule', 'SCAuditConfigurationPolicy', 'TeamsAIPolicy', 'TeamsMeetingPolicy', 'AADUser'
        $kept = @(& (Get-Module PolicyEngine) { Remove-PESkippedComponent -Component $args[0] -IncludeUserData } $all)
        $kept | Should -Be @('SCDLPSensitiveInformationTypeRulePackage', 'SCAuditConfigurationPolicy', 'TeamsMeetingPolicy', 'AADUser')
    }
}
