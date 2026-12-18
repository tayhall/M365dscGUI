BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force

    function New-TestRecord
    {
        param ([string]$Type, [string]$Key, [hashtable]$Props = @{})
        $p = [ordered]@{ DisplayName = $Key }
        foreach ($k in $Props.Keys) { $p[$k] = $Props[$k] }
        [pscustomobject]@{ ResourceType = $Type; Key = $Key; Workload = 'Entra ID'; TenantId = 'tenant-1'; Properties = $p }
    }

    function New-Finding
    {
        param ([string]$Kind = 'TargetOnly', [string]$Type = 'AADGroup', [string]$Key)
        [pscustomobject]@{ Kind = $Kind; ResourceType = $Type; Key = $Key; Workload = 'Entra ID'; Hint = $null; State = 'Open' }
    }

    function New-FakeProvider
    {
        # A provider whose inventory is the given keys.
        param ([string]$Type = 'AADGroup', [string[]]$Keys)
        $items = @(foreach ($k in $Keys) { @{ Key = $k; Id = [guid]::NewGuid().ToString(); Modified = $null } })
        @{ ResourceType = $Type; GetInventory = { param($App) $items }.GetNewClosure() }
    }

    function New-ExportText
    {
        # A Microsoft365DSC-shaped export holding one AADGroup per display name.
        param ([string[]]$Names, [string]$Type = 'AADGroup')
        $blocks = foreach ($name in $Names)
        {
            $escaped = $name.Replace('`', '``').Replace('"', '`"').Replace('$', '`$')
            @"
        $Type "$Type-$([guid]::NewGuid().ToString('N'))"
        {
            ApplicationId         = `$ConfigurationData.NonNodeData.ApplicationId;
            CertificateThumbprint = `$ConfigurationData.NonNodeData.CertificateThumbprint;
            DisplayName           = "$escaped";
            Ensure                = "Present";
            Id                    = "$([guid]::NewGuid())";
            MailNickname          = "nick";
            SecurityEnabled       = `$True;
            TenantId              = `$ConfigurationData.NonNodeData.TenantId;
        }
"@
        }
        @"
Configuration delta-export
{
    Import-DscResource -ModuleName 'Microsoft365DSC' -ModuleVersion '2.26.1104.1'
    Node localhost
    {
$($blocks -join "`n")
    }
}
"@
    }

    function New-ExportLogText
    {
        # export.log for one component that exported the given number of instances.
        param ([string]$Type, [string[]]$Names, [switch]$Failed)
        $check = [string][char]0x2705
        $redX = [string][char]0x274C
        if ($Failed)
        {
            return "[1/1] Extracting [$Type] using {CertificateThumbprint}...$redX`r`n    An error occurred while exporting resource {$Type}: throttled`r`n"
        }
        if ($Names.Count -eq 0)
        {
            return "[1/1] Extracting [$Type] using {CertificateThumbprint}...$check`r`n"
        }
        $lines = @("[1/1] Extracting [$Type] using {CertificateThumbprint}...")
        for ($i = 1; $i -le $Names.Count; $i++)
        {
            $line = "    |---[$i/$($Names.Count)] $($Names[$i - 1])"
            if ($i -eq $Names.Count) { $line += $check }
            $lines += $line
        }
        return ($lines -join "`r`n") + "`r`n"
    }
}

Describe 'Pinned versions' {
    It 'Data\Versions.psd1 pins only Microsoft365DSC; the Graph version is the one DSC requires' {
        $pins = Import-PowerShellDataFile "$PSScriptRoot\..\src\PolicyEngine\Data\Versions.psd1"
        $pins.Microsoft365DSC | Should -Match '^\d+\.\d+\.\d+\.\d+$'
        $pins.ContainsKey('MicrosoftGraphAuthentication') | Should -BeFalse
        InModuleScope PolicyEngine -Parameters @{ P = $pins } {
            Get-PEPinnedVersion -Name Microsoft365DSC | Should -Be $P.Microsoft365DSC
        }
        foreach ($file in "$PSScriptRoot\..\src\PolicyEngine\Private\Delta.ps1", "$PSScriptRoot\..\tools\Export-M365DscTenant.ps1")
        {
            (Get-Content $file -Raw) | Should -Not -Match ([regex]::Escape($pins.Microsoft365DSC))
            (Get-Content $file -Raw) | Should -Not -Match "RequiredVersion '?\d"
        }
    }

    It 'the export tool defaults its module version to the shared pin' {
        $tool = "$PSScriptRoot\..\tools\Export-M365DscTenant.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $tool), [ref]$null, [ref]$null)
        $param = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ModuleVersion' }
        # No parameter default (so the param block can be bound offline); the body reads the pin when unbound.
        $param.DefaultValue | Should -BeNullOrEmpty
        $body = $ast.EndBlock.Extent.Text
        $body | Should -Match 'if \(-not \$ModuleVersion\)'
        $body | Should -Match ([regex]::Escape('Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot ''..\src\PolicyEngine\Data\Versions.psd1'')).Microsoft365DSC'))
    }
}

Describe 'Versions DSC requires (Get-PEDscDependencyVersion)' {
    BeforeAll {
        $script:Manifest = Join-Path ([IO.Path]::GetTempPath()) ('pe-manifest-' + [guid]::NewGuid().ToString('N') + '.psd1')
        Set-Content -LiteralPath $script:Manifest -Encoding utf8 -Value @"
@{
    Dependencies = @(
        @{ ModuleName = 'Az.Resources'; RequiredVersion = '9.0.1' },
        @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.99.0' }
    )
}
"@
    }
    AfterAll { Remove-Item -LiteralPath $script:Manifest -Force -ErrorAction SilentlyContinue }

    It 'reads the required version of a module from the manifest' {
        InModuleScope PolicyEngine -Parameters @{ M = $script:Manifest } {
            Get-PEDscDependencyVersion -Name 'Microsoft.Graph.Authentication' -ManifestPath $M | Should -Be '2.99.0'
            Get-PEDscDependencyVersion -Name 'Az.Resources' -ManifestPath $M | Should -Be '9.0.1'
        }
    }

    It 'says so when the manifest does not name the module, or does not exist' {
        InModuleScope PolicyEngine -Parameters @{ M = $script:Manifest } {
            { Get-PEDscDependencyVersion -Name 'Az.Nothing' -ManifestPath $M } | Should -Throw '*does not name a required version of Az.Nothing*'
            { Get-PEDscDependencyVersion -Name 'Az.Resources' -ManifestPath "$M.missing" } | Should -Throw "*manifest was not found*"
        }
    }

    It 'asks the installed copy of the pinned DSC for MicrosoftGraphAuthentication, and says how to install it when absent' {
        InModuleScope PolicyEngine {
            Mock Get-Module { $null } -ParameterFilter { $ListAvailable }
            { Get-PEPinnedVersion -Name MicrosoftGraphAuthentication } | Should -Throw '*is not installed*Install-PipelineDependencies*'
        }
    }

    It 'with the pinned DSC installed, gives the version in its manifest' {
        $pin = (Import-PowerShellDataFile "$PSScriptRoot\..\src\PolicyEngine\Data\Versions.psd1").Microsoft365DSC
        $installed = Get-Module Microsoft365DSC -ListAvailable | Where-Object { [string]$_.Version -eq $pin } | Select-Object -First 1
        if (-not $installed) { Set-ItResult -Skipped -Because "Microsoft365DSC $pin is not installed here"; return }
        $expected = (Import-PowerShellDataFile (Join-Path $installed.ModuleBase 'Dependencies\Manifest.psd1')).Dependencies | Where-Object ModuleName -EQ 'Microsoft.Graph.Authentication'
        InModuleScope PolicyEngine -Parameters @{ E = $expected.RequiredVersion } { Get-PEPinnedVersion -Name MicrosoftGraphAuthentication | Should -Be $E }
    }
}
