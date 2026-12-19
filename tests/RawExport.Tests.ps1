BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    Import-Module DSCParser -RequiredVersion 3.1.0.7 -ErrorAction Stop
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures'
    $script:Entra = Get-Content (Join-Path $script:Fixtures 'upload\entra.ps1') -Raw
    $script:GoodLog = Get-Content (Join-Path $script:Fixtures 'export-log-filtered-single.txt') -Raw
    $script:FailLog = Get-Content (Join-Path $script:Fixtures 'export-log.txt') -Raw

    function New-ExportFolder
    {
        param ([string]$Content, [string]$Log)
        $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-raw-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $folder | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $folder 'export.ps1'), $Content, [System.Text.UTF8Encoding]::new($false))
        if ($PSBoundParameters.ContainsKey('Log')) { Set-Content -LiteralPath (Join-Path $folder 'export.log') -Value $Log -Encoding utf8 }
        $folder
    }
    # The same module-private functions the production code calls.
    function Get-OkTypes
    {
        param ([string]$Log)
        $path = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-rawlog-' + [guid]::NewGuid().ToString('N') + '.log')
        Set-Content -LiteralPath $path -Value $Log -Encoding utf8
        & (Get-Module PolicyEngine) { param ($p) @(Read-PEExportLog -Path $p | Where-Object Status -eq 'Ok' | ForEach-Object { [string]$_.ResourceType }) } $path
    }
}

Describe 'New-PERawExport' {
    It 'keeps every property DSC exported, including ones the normaliser ignores' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:GoodLog
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder
        $objects = @(ConvertTo-DSCObject -Path (Join-Path $folder 'export.ps1'))
        $raw.Records.Count | Should -Be $objects.Count
        for ($i = 0; $i -lt $objects.Count; $i++)
        {
            $expected = @($objects[$i].Keys | Where-Object { $_ -notin 'ResourceName', 'ResourceInstanceName' } | Sort-Object)
            @($raw.Records[$i].Properties.Keys | Sort-Object) | Should -Be $expected
        }
        # Id is on the ignore list (Data\IgnoredProperties.psd1), so the normalised state would have dropped it.
        $raw.Records[0].Properties.Contains('Id') | Should -BeTrue
        $raw.Records[0].Properties.Id | Should -Be '11111111-1111-1111-1111-111111111111'
    }

    It 'adds no Key, Workload or TenantId to a record' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:GoodLog
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder
        @($raw.Records[0].PSObject.Properties.Name) | Should -Be @('ResourceType', 'Properties')
        $raw.Records[0].ResourceType | Should -Be 'AADGroup'
    }

    It 'lists every Ok component in ExportedTypes, sorted and unique' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:FailLog
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder
        $expected = @(Get-OkTypes -Log $script:FailLog | Sort-Object -Unique -CaseSensitive)
        $expected.Count | Should -BeGreaterThan 0
        @($raw.Meta.ExportedTypes) | Should -Be $expected
    }

    It 'leaves Failed and Incomplete components out of ExportedTypes, lists them in NotChecked and keeps their records' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:FailLog
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder
        $raw.NotChecked.Count | Should -BeGreaterThan 0
        foreach ($n in $raw.NotChecked)
        {
            $raw.Meta.ExportedTypes | Should -Not -Contain $n.ResourceType
            $n.PSObject.Properties.Name | Should -Contain 'Reason'
        }
        # the records are as DSC wrote them, whatever the log says
        $raw.Records.Count | Should -Be @(ConvertTo-DSCObject -Path (Join-Path $folder 'export.ps1')).Count
    }

    It 'has no ExportedTypes without a log, and refuses to run without -AllowMissingLog' {
        $folder = New-ExportFolder -Content $script:Entra
        { & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder } | Should -Throw '*No export.log*'
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' -AllowMissingLog } $folder
        $raw.Meta.Contains('ExportedTypes') | Should -BeFalse
    }

    It 'carries TenantId and ExportedAt, and ModuleVersion only when given' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:GoodLog
        $without = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 'contoso' } $folder
        $without.Meta.TenantId | Should -Be 'contoso'
        $without.Meta.ExportedAt | Should -Match '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z'
        $without.Meta.Contains('ModuleVersion') | Should -BeFalse
        $with = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 'contoso' -ModuleVersion '2.26.1021.1' } $folder
        $with.Meta.ModuleVersion | Should -Be '2.26.1021.1'
    }

    It 'writes JSON that keeps ExportedTypes an array (also with one item) and the property values' {
        $folder = New-ExportFolder -Content $script:Entra -Log $script:GoodLog
        $raw = & (Get-Module PolicyEngine) { param ($f) New-PERawExport -Path $f -TenantId 't' } $folder
        $raw.Meta.ExportedTypes = @('AADGroup')
        $out = Join-Path $folder 'export.json'
        & (Get-Module PolicyEngine) { param ($p, $o) Write-PEJson -Path $p -InputObject $o } $out $raw
        $back = Get-Content -LiteralPath $out -Raw | ConvertFrom-Json -Depth 100
        ($back.Meta.ExportedTypes -is [array]) | Should -BeTrue
        $back.Records[0].Properties.DisplayName | Should -Be 'Sales'
        $back.Records[0].Properties.MailEnabled | Should -BeFalse
    }
}
