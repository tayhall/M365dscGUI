BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Mini = Join-Path $PSScriptRoot 'fixtures\mini-export.ps1'
    $script:Log = @'
Exporting Microsoft 365 configuration for Components: AADGroup, AADConditionalAccessPolicy

Starting export in sequential mode...
[1/2] Extracting [AADGroup] using {CertificateThumbprint}...
    |---[1/2] Sales✅
    |---[2/2] Finance✅
[2/2] Extracting [AADConditionalAccessPolicy] using {CertificateThumbprint}...
    |---[1/1] Require MFA✅
⌛ Export took {5 seconds} for {3 instances}
Successful exports: {2}
Failed exports: {0}
✅ Export completed successfully.
'@

    function New-ExportFolder
    {
        param ([string]$Root, [switch]$CaDisabled)
        $folder = Join-Path $Root ('export-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        $text = Get-Content -LiteralPath $script:Mini -Raw
        if ($CaDisabled) { $text = $text.Replace('State                 = "enabled";', 'State                 = "disabled";') }
        [System.IO.File]::WriteAllText((Join-Path $folder 'export.ps1'), $text)
        [System.IO.File]::WriteAllText((Join-Path $folder 'export.log'), $script:Log, [System.Text.UTF8Encoding]::new($false))
        return $folder
    }
}

Describe 'Tenant app files' {
    It 'keeps the first tenant where the registration tool wrote it and gives every other tenant a folder' {
        $master = & (Get-Module PolicyEngine) { Get-PEAppInfoPath -Role Reader }
        $master | Should -Be (Join-Path $HOME '.m365dsc-policy\M365DSC-Policy-Reader.json')
        $dev = & (Get-Module PolicyEngine) { Get-PEAppInfoPath -Role Writer -Tenant 'dev' }
        $dev | Should -Be (Join-Path $HOME '.m365dsc-policy\dev\M365DSC-Policy-Writer.json')
    }

    It 'refuses a tenant name that could point somewhere else' {
        foreach ($bad in '..', '..\x', 'a/b', 'UPPER', '')
        {
            { & (Get-Module PolicyEngine) { param ($t) Get-PEAppInfoPath -Role Reader -Tenant $t } $bad } | Should -Throw
        }
    }

}

Describe 'Tenant registry' {
    BeforeEach {
        $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-tenants-' + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Temp | Out-Null
    }

    AfterEach {
        Remove-Item $script:Temp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'always has a master, even before anything is registered' {
        $tenants = @(Get-PETenant -DataRoot $script:Temp)
        $tenants[0].Slug | Should -Be 'master'
        $tenants[0].Role | Should -Be 'Master'
    }

    It 'marks a tenant offline, keeps that when it is updated, and defaults to online' {
        Set-PETenant -Slug 'pre' -Offline -DataRoot $script:Temp | Out-Null
        Set-PETenant -Slug 'dev' -DataRoot $script:Temp | Out-Null
        (Get-PETenant -Slug 'pre' -DataRoot $script:Temp).Offline | Should -BeTrue
        (Get-PETenant -Slug 'dev' -DataRoot $script:Temp).Offline | Should -BeFalse
        (Get-PETenant -Slug 'master' -DataRoot $script:Temp).Offline | Should -BeFalse
        Set-PETenant -Slug 'pre' -DisplayName 'x' -DataRoot $script:Temp | Out-Null
        (Get-PETenant -Slug 'pre' -DataRoot $script:Temp).Offline | Should -BeTrue
    }

    It 'clears the offline flag only when -Offline:$false is given explicitly' {
        Set-PETenant -Slug 'pre' -Offline -DataRoot $script:Temp | Out-Null
        Set-PETenant -Slug 'pre' -DisplayName 'kept' -DataRoot $script:Temp | Out-Null
        (Get-PETenant -Slug 'pre' -DataRoot $script:Temp).Offline | Should -BeTrue
        Set-PETenant -Slug 'pre' -Offline:$false -DataRoot $script:Temp | Out-Null
        (Get-PETenant -Slug 'pre' -DataRoot $script:Temp).Offline | Should -BeFalse
    }

    It 'never lets the master be offline' {
        { Set-PETenant -Slug 'master' -Offline -DataRoot $script:Temp } | Should -Throw '*master*'
    }

    It 'reads a tenants.json written before the Offline property as online' {
        '[{"Slug":"old","Role":"Replica","DisplayName":"Old","TenantId":"","Blueprints":[]}]' | Set-Content -LiteralPath (Join-Path $script:Temp 'tenants.json') -Encoding utf8
        (Get-PETenant -Slug 'old' -DataRoot $script:Temp).Offline | Should -BeFalse
    }

}

Describe 'Test-PEAppOwnership (an application is reused only when this tool recorded creating it)' {
    BeforeAll {
        $script:Admin = 'admin-object-id'
        $script:Recorded = 'app-object-id-1'
        function Test-Owner
        {
            param ($Id = 'app-object-id-1', $Keys = @([pscustomobject]@{ displayName = 'CN=x' }), $Secrets = @(), $Owners = @(), $Federated = @(), $RecordedId = 'app-object-id-1')
            $app = [pscustomobject]@{ id = $Id; keyCredentials = @($Keys); passwordCredentials = @($Secrets) }
            & (Get-Module PolicyEngine) { param ($a, $r, $o, $f, $m) Test-PEAppOwnership -Application $a -RecordedObjectId $r -Owners $o -FederatedCredentials $f -AdminObjectId $m } $app $RecordedId $Owners $Federated $script:Admin
        }
    }

    It 'accepts the recorded application with one key, no secret, no federated credential and no foreign owner' {
        Test-Owner | Should -BeNullOrEmpty
        Test-Owner -Owners @([pscustomobject]@{ id = $script:Admin }) | Should -BeNullOrEmpty
    }

    It 'refuses an application with the right name that this tool did not record, however it looks' {
        Test-Owner -Id 'someone-elses-app' | Should -BeLike '*no record of creating it*'
        Test-Owner -RecordedId '' | Should -BeLike '*no record of creating it*'
        Test-Owner -RecordedId $null | Should -BeLike '*no record of creating it*'
    }

    It 'refuses a recorded application that has since gained a secret, a second or missing key, a federated credential or another owner' {
        Test-Owner -Secrets @([pscustomobject]@{ hint = 'abc' }) | Should -BeLike '*client secret*'
        Test-Owner -Keys @([pscustomobject]@{ displayName = 'a' }, [pscustomobject]@{ displayName = 'b' }) | Should -BeLike '*exactly one certificate*'
        Test-Owner -Keys @() | Should -BeLike '*exactly one certificate*'
        Test-Owner -Federated @([pscustomobject]@{ name = 'github' }) | Should -BeLike '*federated credential*'
        Test-Owner -Owners @([pscustomobject]@{ id = $script:Admin }, [pscustomobject]@{ id = 'someone-else' }) | Should -BeLike '*1 owner(s) other than*'
    }
}

Describe 'Test-PEServicePrincipalOwnership' {
    BeforeAll {
        function Test-Sp
        {
            param ($Keys = @(), $Secrets = @(), $Owners = @())
            $sp = [pscustomobject]@{ id = 'sp'; keyCredentials = @($Keys); passwordCredentials = @($Secrets) }
            & (Get-Module PolicyEngine) { param ($s, $o) Test-PEServicePrincipalOwnership -ServicePrincipal $s -Owners $o -AdminObjectId 'admin' } $sp $Owners
        }
    }

    It 'accepts a service principal with no credentials and no foreign owner' {
        Test-Sp | Should -BeNullOrEmpty
        Test-Sp -Owners @([pscustomobject]@{ id = 'admin' }) | Should -BeNullOrEmpty
    }

    It 'refuses one with its own secret or certificate, or another owner' {
        Test-Sp -Secrets @([pscustomobject]@{ hint = 'x' }) | Should -BeLike '*client secret*'
        Test-Sp -Keys @([pscustomobject]@{ displayName = 'x' }) | Should -BeLike '*certificate*'
        Test-Sp -Owners @([pscustomobject]@{ id = 'other' }) | Should -BeLike '*owner(s) other than*'
    }
}