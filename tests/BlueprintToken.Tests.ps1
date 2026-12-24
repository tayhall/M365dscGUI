BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:ConfigScript = Join-Path $PSScriptRoot '..\pipelines\scripts\Get-PipelineConfig.ps1'
    $script:Contoso = Get-PETokenMap -Config @{ TenantDomain = 'contoso.onmicrosoft.com'; Values = @{ BreakGlassAccount1 = 'bg1@contoso.onmicrosoft.com' } }
    $script:Fabrikam = Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com'; Values = @{ BreakGlassAccount1 = 'emergency@fabrikam.onmicrosoft.com' } }

    function New-Record ([hashtable]$Properties, [string]$Key = 'Block legacy')
    {
        [pscustomobject]@{ ResourceType = 'AADConditionalAccessPolicy'; Key = $Key; Workload = 'Entra ID'; TenantId = 'contoso.onmicrosoft.com'; Properties = $Properties }
    }
}

Describe 'Blueprint tokens' {
    It 'replaces a whole value with its token' {
        $out = ConvertTo-PEToken -Record (New-Record @{ ExcludeUsers = @('BG1@contoso.onmicrosoft.com') }) -Map $Contoso
        $out.Properties.ExcludeUsers | Should -Be @('{{BreakGlassAccount1}}')
        , $out.Properties.ExcludeUsers | Should -BeOfType [array]
    }

    It 'replaces the domain inside an address or URL only on a label boundary' {
        $out = ConvertTo-PEToken -Record (New-Record @{ A = 'x@contoso.onmicrosoft.com'; B = 'x@mycontoso.onmicrosoft.com'; C = 'https://contoso.onmicrosoft.com/app'; D = 'my-contoso.onmicrosoft.com' }) -Map $Contoso
        $out.Properties.A | Should -Be 'x@{{TenantDomain}}'
        $out.Properties.B | Should -Be 'x@mycontoso.onmicrosoft.com'
        $out.Properties.C | Should -Be 'https://{{TenantDomain}}/app'
        $out.Properties.D | Should -Be 'my-contoso.onmicrosoft.com'
    }

    It 'tokenises the Key and nested values' {
        $record = New-Record @{ Assignments = @(@{ mail = 'g@contoso.onmicrosoft.com'; flag = $true; count = 2 }) } -Key 'contoso.onmicrosoft.com'
        $out = ConvertTo-PEToken -Record $record -Map $Contoso
        $out.Key | Should -Be '{{TenantDomain}}'
        $out.Properties.Assignments[0].mail | Should -Be 'g@{{TenantDomain}}'
        $out.Properties.Assignments[0].flag | Should -BeTrue
        $out.Properties.Assignments[0].count | Should -Be 2
    }

    It 'expands for another tenant' {
        $record = New-Record @{ ExcludeUsers = @('bg1@contoso.onmicrosoft.com'); Url = 'https://contoso.onmicrosoft.com' }
        $out = Expand-PEToken -Record (ConvertTo-PEToken -Record $record -Map $Contoso) -Map $Fabrikam
        # A Values entry comes out as the target's own export writes it.
        $out.Record.Properties.ExcludeUsers | Should -Be @('emergency@$OrganizationName')
        $out.Record.Properties.Url | Should -Be 'https://fabrikam.onmicrosoft.com'
        @($out.Unresolved).Count | Should -Be 0
    }

    It 'reports a token the target has no value for' {
        $out = Expand-PEToken -Record (New-Record @{ ExcludeUsers = @('{{BreakGlassAccount1}}') }) -Map (Get-PETokenMap -Config @{ TenantDomain = 'fabrikam.onmicrosoft.com' })
        $out.Unresolved | Should -Be @('BreakGlassAccount1')
        $out.Record.Properties.ExcludeUsers | Should -Be @('{{BreakGlassAccount1}}')
    }

    It 'does not change the input record' {
        $record = New-Record @{ Nested = @(@{ A = 'x@contoso.onmicrosoft.com' }) }
        $null = ConvertTo-PEToken -Record $record -Map $Contoso
        $record.Properties.Nested[0].A | Should -Be 'x@contoso.onmicrosoft.com'
    }
}

Describe 'Get-PipelineConfig Values' {
    BeforeAll {
        function Read-Config ([string]$Body)
        {
            $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $folder | Out-Null
            Set-Content -LiteralPath (Join-Path $folder 'Dev.psd1') -Value "@{ TenantDomain = 'contoso.onmicrosoft.com'; $Body }"
            & $ConfigScript -Environment Dev -ConfigPath $folder
        }
    }

    It 'returns the table' {
        (Read-Config "Values = @{ BreakGlassAccount1 = 'bg1@contoso.onmicrosoft.com' }").Values.BreakGlassAccount1 | Should -Be 'bg1@contoso.onmicrosoft.com'
    }

    It 'returns an empty table without the key' {
        $config = Read-Config ''
        $config.Values.Count | Should -Be 0
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a value that is not a string'; Body = 'Values = @{ A = 1 }' }
        @{ Name = 'a bad name'; Body = "Values = @{ 'a b' = 'x' }" }
        @{ Name = 'a reserved name'; Body = "Values = @{ TenantDomain = 'x' }" }
        @{ Name = 'two lines'; Body = "Values = @{ A = `"x``ny`" }" }
        @{ Name = 'something that is not a table'; Body = "Values = 'x'" }
    )  {
        { Read-Config $Body } | Should -Throw '*Values*'
    }
}

Describe 'Blueprint tokens: single braces are ordinary text' {
    It 'leaves them alone and reports nothing' {
        $out = Expand-PEToken -Record (New-Record @{ Url = 'https://login/{tenantid}/v2' }) -Map $Fabrikam
        $out.Record.Properties.Url | Should -Be 'https://login/{tenantid}/v2'
        @($out.Unresolved).Count | Should -Be 0
    }
}
