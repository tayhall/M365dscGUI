BeforeAll {
    $script:Script = Join-Path $PSScriptRoot '..\pipelines\scripts\Invoke-PipelineApprovedApply.ps1'
    $script:Pwsh = (Get-Command pwsh).Source
    $script:Thumb = '0123456789ABCDEF0123456789ABCDEF01234567'

    # A throwaway world: fake build / LCM / connect / disconnect scripts, a Dev config, an approvals folder and a prepared build output.
    function New-World
    {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-aa-' + [guid]::NewGuid().ToString('N'))
        foreach ($d in 'fakes', 'cfg', 'approvals', 'scenario', 'out') { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        $fakes = Join-Path $root 'fakes'
        Set-Content (Join-Path $fakes 'Build.ps1') -Value @'
param ($ListPath, $SourceExportPath, $TargetExportPath, $TargetTenantDomain, $OutputPath, $MaxAgeDays, $ApplicationId, $CertificateThumbprint, $OrganizationName, $ExpectedTenant, $ExpectedSourceTenant, $SourceTenantDomain, $BlueprintPath, $TokenMap)
Add-Content $env:PE_FAKE_LOG "build thumb=$CertificateThumbprint app=$ApplicationId"
Add-Content $env:PE_FAKE_LOG "build tenants expected=$ExpectedTenant source=$ExpectedSourceTenant domain=$TargetTenantDomain org=$OrganizationName"
if ($env:PE_FAKE_BUILD_FAIL) { throw 'the export is not complete (fake)' }
Add-Content $env:PE_FAKE_LOG "paths src=$SourceExportPath tgt=$TargetExportPath"
if ($BlueprintPath) { Add-Content $env:PE_FAKE_LOG "blueprint $(Split-Path $BlueprintPath -Leaf) domain=$($TokenMap['TenantDomain'])" }
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
Copy-Item -Path (Join-Path $env:PE_FAKE_BUILD_DIR '*') -Destination $OutputPath -Recurse -Force
'@
        Set-Content (Join-Path $fakes 'Lcm.ps1') -Value @'
param ($MofPath, $Mode)
$dir = Split-Path $MofPath
Add-Content $env:PE_FAKE_LOG ("lcm $Mode " + (Split-Path $dir -Leaf))
# The Nth Apply of a configuration answers with lcm-Apply<N>.json when that exists (a retry that gets further), else lcm-Apply.json.
$file = Join-Path $dir "lcm-$Mode.json"
if ($Mode -eq 'Apply')
{
    $counter = Join-Path $dir 'apply-count.txt'
    $n = 1 + $(if (Test-Path $counter) { [int](Get-Content $counter) } else { 0 })
    Set-Content $counter $n
    $nth = Join-Path $dir "lcm-Apply$n.json"
    if (Test-Path $nth) { $file = $nth }
}
Get-Content $file -Raw
'@
        Set-Content (Join-Path $fakes 'Connect.ps1') -Value @'
param ($Environment, $Role, $ExpectedThumbprint, [switch]$ThumbprintOnly, $ConfigPath)
if ($ThumbprintOnly) { '0123456789ABCDEF0123456789ABCDEF01234567'; return }
Add-Content $env:PE_FAKE_LOG "connect $Environment expected=$ExpectedThumbprint"
'@
        Set-Content (Join-Path $fakes 'Disconnect.ps1') -Value @'
param ($Slug, $Role)
Add-Content $env:PE_FAKE_LOG "disconnect $Slug $Role"
'@
        Set-Content (Join-Path $root 'cfg\Dev.psd1') -Value "@{ TenantDomain = 'contoso-dev.onmicrosoft.com'; OrganizationName = 'contoso-dev.onmicrosoft.com'; WriterAppId = '$([guid]::NewGuid())' }"
        # PreProd has no OrganizationName (it defaults to the tenant domain); Prod has no Writer app at all.
        Set-Content (Join-Path $root 'cfg\PreProd.psd1') -Value "@{ TenantDomain = 'contoso-pre.onmicrosoft.com'; WriterAppId = '$([guid]::NewGuid())' }"
        Set-Content (Join-Path $root 'cfg\Prod.psd1') -Value "@{ TenantDomain = 'contoso-prod.onmicrosoft.com' }"
        Set-Content (Join-Path $root 'approvals\a.json') -Value '{}'
        $env:PE_FAKE_LOG = Join-Path $root 'log.txt'
        $env:PE_FAKE_BUILD_DIR = Join-Path $root 'scenario'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $env:PE_FAKE_BUILD_FAIL = $null
        $env:PE_TEST_HOOKS = '1'
        [pscustomobject]@{ Root = $root; Out = (Join-Path $root 'out\apply'); Log = $env:PE_FAKE_LOG }
    }

    # outcomes.json, summary.json and one MOF folder per configuration, each with the LCM answers the fake LCM will give.
    function Set-Scenario
    {
        param ($World, [object[]]$Outcomes, [hashtable]$Lcm)
        $s = Join-Path $World.Root 'scenario'
        ConvertTo-Json -InputObject @($Outcomes) -Depth 4 | Set-Content (Join-Path $s 'outcomes.json')
        # Like the real build: only configurations that hold at least one item exist.
        $used = @($Outcomes | ForEach-Object { $_.ConfigurationName })
        $configs = @(
            @{ Name = '01-AADGroup-Changes'; ConfigurationName = 'PE_AADGroup_Changes'; ItemCount = 1 }
            @{ Name = '02-AADGroup-Removals'; ConfigurationName = 'PE_AADGroup_Removals'; ItemCount = 1 }) | Where-Object { $used -contains $_.ConfigurationName }
        [ordered]@{ Totals = @{ Items = @($Outcomes).Count }; Lines = @('Create 1 AADGroup', 'Remove 1 AADGroup'); Configs = $configs } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $s 'summary.json')
        foreach ($c in $configs)
        {
            $dir = Join-Path $s "MOF\$($c.Name)"
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content (Join-Path $dir 'localhost.mof') -Value '// fake'
            foreach ($mode in 'Test', 'Apply', 'Apply2', 'Apply3')
            {
                if ($mode -in 'Apply2', 'Apply3' -and -not $Lcm["$($c.Name)|$mode"]) { continue }
                $answer = $Lcm["$($c.Name)|$mode"]
                if (-not $answer) { $answer = @{ InDesiredState = @(); NotInDesiredState = @() } }
                $answer | ConvertTo-Json -Depth 4 -Compress | Set-Content (Join-Path $dir "lcm-$mode.json")
            }
        }
    }
    function Row { param ($Action, $Key, $Cfg) [ordered]@{ Action = $Action; ResourceType = 'AADGroup'; Key = $Key; Outcome = 'ToApply'; Reason = ''; ResourceId = "[AADGroup]AADGroup-$Key"; ConfigurationName = $Cfg } }

    function Invoke-ApprovedApply
    {
        param ($World, [string]$Mode = 'Test', [string]$IncludeRemovals = 'False', [string]$List, [string]$PreProd, [string]$Dev, [string]$Target = 'Dev', [string]$Source = 'PreProd', [string]$Reviewed = '')
        if (-not $List) { $List = Join-Path $World.Root 'approvals\a.json' }
        foreach ($name in 'pre', 'dev')
        {
            $dir = Join-Path $World.Root "exp\$name"
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null; Set-Content (Join-Path $dir 'export.ps1') -Value '# x' }
        }
        if (-not $PreProd) { $PreProd = Join-Path $World.Root 'exp\pre' }
        if (-not $Dev) { $Dev = Join-Path $World.Root 'exp\dev' }
        $fakes = Join-Path $World.Root 'fakes'
        $extra = @{}
        if ($Reviewed) { $extra.ReviewedPath = $Reviewed }
        $messages = & $script:Script @extra -ListPath $List -TargetTenant $Target -SourceTenant $Source -SourceExportPath $PreProd -TargetExportPath $Dev -OutputPath $World.Out -Mode $Mode -IncludeRemovals $IncludeRemovals `
            -ApprovalsRoot (Join-Path $World.Root 'approvals') -ConfigPath (Join-Path $World.Root 'cfg') `
            -BuildScript (Join-Path $fakes 'Build.ps1') -LcmScript (Join-Path $fakes 'Lcm.ps1') -LcmHost $script:Pwsh -RetryWaitSeconds 0 `
            -ConnectScript (Join-Path $fakes 'Connect.ps1') -DisconnectScript (Join-Path $fakes 'Disconnect.ps1') 6>&1 3>$null
        @($messages | ForEach-Object { "$_" })
    }
    function Get-Log { param ($World) if (Test-Path $World.Log) { @(Get-Content $World.Log) } else { @() } }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 guards' {
    It 'stops before any tenant access when the run is not on the default branch (G9)' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $env:BUILD_SOURCEBRANCH = 'refs/heads/feature/x'
        { Invoke-ApprovedApply $w } | Should -Throw '*default branch*'
        @(Get-Log $w).Count | Should -Be 0
    }

    It 'stops when the list is outside the approvals folder (G9)' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $elsewhere = Join-Path $w.Root 'cfg\Dev.psd1'
        { Invoke-ApprovedApply $w -List $elsewhere } | Should -Throw '*approvals*'
        @(Get-Log $w).Count | Should -Be 0
    }

    It 'refuses an unknown mode' {
        $w = New-World
        { Invoke-ApprovedApply $w -Mode 'Destroy' } | Should -Throw
    }

    It 'compiles with Dev''s Writer app and the thumbprint taken from the certificate, and always disconnects' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        Invoke-ApprovedApply $w | Out-Null
        $log = Get-Log $w
        ($log | Where-Object { $_ -like 'build thumb=0123456789ABCDEF0123456789ABCDEF01234567 app=*' }).Count | Should -Be 1
        $log[-1] | Should -Be 'disconnect dev Writer'
    }

    It 'compiles for the tenant the list is for: PreProd as the target uses PreProd''s Writer app, its domain (also as the organization name) and its own certificate' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{ '01-AADGroup-Changes|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @() } }
        Invoke-ApprovedApply $w -Mode Apply -Target PreProd -Source Prod | Out-Null
        $log = Get-Log $w
        $log | Should -Contain 'build tenants expected=preprod source=prod domain=contoso-pre.onmicrosoft.com org=contoso-pre.onmicrosoft.com'
        $log | Should -Contain 'connect PreProd expected=0123456789ABCDEF0123456789ABCDEF01234567'
        $log[-1] | Should -Be 'disconnect preprod Writer'
    }

    It 'stops before any tenant access when the source and the target are the same tenant' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        { Invoke-ApprovedApply $w -Target Dev -Source Dev } | Should -Throw '*itself*'
        @(Get-Log $w).Count | Should -Be 0
    }

    It 'stops, saying so, when the target tenant has no Writer app in its config' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        { Invoke-ApprovedApply $w -Target Prod -Source Dev } | Should -Throw '*WriterAppId is missing*'
        @(Get-Log $w).Count | Should -Be 0
    }

    It 'disconnects even when the LCM fails, and reports the item as Failed' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{ '01-AADGroup-Changes|Apply' = @{ Error = 'LCM exploded'; InDesiredState = @(); NotInDesiredState = @() } }
        Invoke-ApprovedApply $w -Mode Apply | Out-Null
        (Get-Log $w)[-1] | Should -Be 'disconnect dev Writer'
        $result = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        $result.Items[0].Outcome | Should -Be 'Failed'
        $result.Items[0].Reason | Should -BeLike '*LCM exploded*'
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 export folders' {
    It 'finds export.ps1 directly in the download folder or one folder down, named after the artifact' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $pre = Join-Path $w.Root 'pre'
        $dev = Join-Path $w.Root 'dev'
        New-Item -ItemType Directory -Path (Join-Path $pre 'ProdExport') -Force | Out-Null
        New-Item -ItemType Directory -Path $dev -Force | Out-Null
        Set-Content (Join-Path $pre 'ProdExport\export.ps1') -Value '# x'
        Set-Content (Join-Path $dev 'export.ps1') -Value '# x'
        Invoke-ApprovedApply $w -PreProd $pre -Dev $dev -Source Prod | Out-Null
        $paths = @(Get-Log $w | Where-Object { $_ -like 'paths *' })[0]
        $paths | Should -BeLike "*src=$(Join-Path $pre 'ProdExport') *"
        $paths | Should -BeLike "*tgt=$dev"
    }

    It 'stops with a clear message when a download folder has no export.ps1' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $empty = Join-Path $w.Root 'empty'
        New-Item -ItemType Directory -Path $empty | Out-Null
        { Invoke-ApprovedApply $w -PreProd $empty -Dev $empty } | Should -Throw '*export.ps1*PreProdExport*'
        @(Get-Log $w).Count | Should -Be 0
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 plan and reviewed apply' {
    It 'writes the plan (what an Apply would do) as plan.md for the run summary and plan.json, grouped by action and type' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes'), (Row Create 'Sales' 'PE_AADGroup_Changes')) @{}
        $messages = Invoke-ApprovedApply $w
        $plan = Get-Content (Join-Path $w.Out 'plan.json') -Raw | ConvertFrom-Json
        $plan.Mode | Should -Be 'Test'
        @($plan.Lines) | Should -Be @("Create AADGroup 'Finance'", "Create AADGroup 'Sales'")
        $md = Get-Content (Join-Path $w.Out 'plan.md') -Raw
        $md | Should -Match '\*\*Create AADGroup\*\* \(2\)'
        $md | Should -Match 'Finance'
        ($messages -join "`n") | Should -Match 'task.uploadsummary'
    }

    It 'applies when the items are exactly the ones the Test stage showed' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{ '01-AADGroup-Changes|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @() } }
        Invoke-ApprovedApply $w | Out-Null
        $reviewed = Join-Path $w.Root 'reviewed'
        New-Item -ItemType Directory -Path $reviewed | Out-Null
        Copy-Item (Join-Path $w.Out 'plan.json') $reviewed
        Remove-Item (Join-Path $w.Root 'log.txt') -ErrorAction SilentlyContinue
        $messages = Invoke-ApprovedApply $w -Mode Apply -Reviewed $reviewed
        ($messages -join "`n") | Should -Match 'exactly the 1 the Test stage showed'
        (Get-Log $w) | Should -Contain 'lcm Apply 01-AADGroup-Changes'
    }

    It 'refuses to apply anything when the plan differs from the one that was reviewed' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        Invoke-ApprovedApply $w | Out-Null
        $reviewed = Join-Path $w.Root 'reviewed'
        New-Item -ItemType Directory -Path $reviewed | Out-Null
        [ordered]@{ Mode = 'Test'; IncludeRemovals = $false; Lines = @("Create AADGroup 'Other'") } | ConvertTo-Json | Set-Content (Join-Path $reviewed 'plan.json')
        { Invoke-ApprovedApply $w -Mode Apply -Reviewed $reviewed } | Should -Throw '*plan changed*'
        @(Get-Log $w | Where-Object { $_ -like 'lcm Apply*' }).Count | Should -Be 0
    }

    It 'refuses to apply when no reviewed plan is given, unless the test hooks are on' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $env:PE_TEST_HOOKS = ''
        try { { Invoke-ApprovedApply $w -Mode Apply } | Should -Throw }
        finally { $env:PE_TEST_HOOKS = '1' }
        @(Get-Log $w | Where-Object { $_ -like 'lcm Apply*' }).Count | Should -Be 0
    }

    It 'refuses to apply when the reviewed plan is missing' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $empty = Join-Path $w.Root 'reviewed'
        New-Item -ItemType Directory -Path $empty | Out-Null
        { Invoke-ApprovedApply $w -Mode Apply -Reviewed $empty } | Should -Throw '*No plan.json*'
        @(Get-Log $w | Where-Object { $_ -like 'lcm Apply*' }).Count | Should -Be 0
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 test and apply' {
    It 'in Test mode runs only the LCM test of the Changes (removals not asked for), never an apply, and does not fail the step' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes'), (Row Remove 'Marketing' 'PE_AADGroup_Removals')) @{}
        $messages = Invoke-ApprovedApply $w
        $log = Get-Log $w
        $log | Should -Contain 'lcm Test 01-AADGroup-Changes'
        $log | Should -Not -Contain 'lcm Test 02-AADGroup-Removals'
        ($log | Where-Object { $_ -like 'lcm Apply*' }).Count | Should -Be 0
        ($messages -join "`n") | Should -Not -Match 'task.complete'
        ($messages -join "`n") | Should -Match 'Create 1 AADGroup'
        $result = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        $result.Mode | Should -Be 'Test'
        ($result.Items | Where-Object Key -eq 'Finance').Outcome | Should -Be 'ToApply'
    }

    It 'runs every LCM test before the first apply' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes'), (Row Remove 'Marketing' 'PE_AADGroup_Removals')) @{
            '01-AADGroup-Changes|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @() }
            '02-AADGroup-Removals|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Marketing'); NotInDesiredState = @() } }
        Invoke-ApprovedApply $w -Mode Apply -IncludeRemovals 'True' | Out-Null
        $log = @(Get-Log $w | Where-Object { $_ -like 'lcm *' })
        $log | Should -Be @('lcm Test 01-AADGroup-Changes', 'lcm Test 02-AADGroup-Removals', 'lcm Apply 01-AADGroup-Changes', 'lcm Apply 02-AADGroup-Removals')
    }

    It 'ends green when every item is Applied' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{ '01-AADGroup-Changes|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @() } }
        $messages = Invoke-ApprovedApply $w -Mode Apply
        ($messages -join "`n") | Should -Not -Match 'SucceededWithIssues'
        (Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json).Complete | Should -BeTrue
    }

    It 'finishes with issues, lists what is left and carries on after a failed resource' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes'), (Row Remove 'Marketing' 'PE_AADGroup_Removals')) @{
            '01-AADGroup-Changes|Apply' = @{ InDesiredState = @(); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-Finance'; Error = 'Insufficient privileges' }) }
            '02-AADGroup-Removals|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Marketing'); NotInDesiredState = @() } }
        $messages = Invoke-ApprovedApply $w -Mode Apply -IncludeRemovals 'True'
        ($messages -join "`n") | Should -Match 'task\.complete result=SucceededWithIssues'
        ($messages -join "`n") | Should -Match 'Insufficient privileges'
        (Get-Log $w) | Should -Contain 'lcm Apply 02-AADGroup-Removals'
        $result = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        ($result.Items | Where-Object Key -eq 'Finance').Outcome | Should -Be 'Failed'
        ($result.Items | Where-Object Key -eq 'Marketing').Outcome | Should -Be 'Applied'
        $total = $result.Totals.Applied + $result.Totals.NoActionRequired + $result.Totals.NotGenerated + $result.Totals.Failed + $result.Totals.Skipped
        $total | Should -Be $result.Totals.Items
    }

    It 'applies again what is left, and reports the finished result when the second pass completes it' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{
            '01-AADGroup-Changes|Apply'  = @{ InDesiredState = @(); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-Finance'; Error = 'not found yet' }) }
            '01-AADGroup-Changes|Apply2' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @() } }
        $messages = Invoke-ApprovedApply $w -Mode Apply
        @(Get-Log $w | Where-Object { $_ -eq 'lcm Apply 01-AADGroup-Changes' }).Count | Should -Be 2
        ($messages -join "`n") | Should -Not -Match 'SucceededWithIssues'
        (Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json).Complete | Should -BeTrue
        $md = Get-Content (Join-Path $w.Out 'plan.md') -Raw
        $md | Should -Match 'Result of applying'
        $md | Should -Match 'Done'
        $md | Should -Match 'pass 1, 0 in the desired state, 1 left'
        $md | Should -Match 'pass 2, 1 in the desired state, 0 left'
    }

    It 'does not apply again when the same resource fails for the same reason, and the report says what is left' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{
            '01-AADGroup-Changes|Apply' = @{ InDesiredState = @(); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-Finance'; Error = 'Insufficient privileges' }) } }
        $messages = Invoke-ApprovedApply $w -Mode Apply
        @(Get-Log $w | Where-Object { $_ -eq 'lcm Apply 01-AADGroup-Changes' }).Count | Should -Be 2
        ($messages -join "`n") | Should -Match 'No change since the last pass'
        ($messages -join "`n") | Should -Match 'SucceededWithIssues'
        (Get-Content (Join-Path $w.Out 'plan.md') -Raw) | Should -Match 'Not finished'
    }

    It 'stops after MaxPasses even while each pass gets further' {
        $w = New-World
        Set-Scenario $w @((Row Create 'A' 'PE_AADGroup_Changes'), (Row Create 'B' 'PE_AADGroup_Changes'), (Row Create 'C' 'PE_AADGroup_Changes')) @{
            '01-AADGroup-Changes|Apply'  = @{ InDesiredState = @(); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-A'; Error = 'e1' }, @{ ResourceId = '[AADGroup]AADGroup-B'; Error = 'e1' }, @{ ResourceId = '[AADGroup]AADGroup-C'; Error = 'e1' }) }
            '01-AADGroup-Changes|Apply2' = @{ InDesiredState = @('[AADGroup]AADGroup-A'); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-B'; Error = 'e2' }, @{ ResourceId = '[AADGroup]AADGroup-C'; Error = 'e2' }) }
            '01-AADGroup-Changes|Apply3' = @{ InDesiredState = @('[AADGroup]AADGroup-A', '[AADGroup]AADGroup-B'); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-C'; Error = 'e3' }) } }
        $null = Invoke-ApprovedApply $w -Mode Apply
        @(Get-Log $w | Where-Object { $_ -eq 'lcm Apply 01-AADGroup-Changes' }).Count | Should -Be 3
        $result = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        ($result.Items | Where-Object Key -eq 'A').Outcome | Should -Be 'Applied'
        ($result.Items | Where-Object Key -eq 'C').Outcome | Should -Be 'Failed'
    }

    It 'leaves an approved Remove Skipped, and ends with issues, when removals were not included' {
        $w = New-World
        Set-Scenario $w @((Row Remove 'Marketing' 'PE_AADGroup_Removals')) @{}
        $messages = Invoke-ApprovedApply $w -Mode Apply
        ($messages -join "`n") | Should -Match 'SucceededWithIssues'
        (Get-Log $w | Where-Object { $_ -like 'lcm Apply*' }).Count | Should -Be 0
        (Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json).Items[0].Outcome | Should -Be 'Skipped'
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 convergence and early stops' {
    It 'does not create the output folder when the build stops on a guard' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $env:PE_FAKE_BUILD_FAIL = '1'
        { Invoke-ApprovedApply $w } | Should -Throw '*not complete*'
        (Test-Path $w.Out) | Should -BeFalse
        (Get-Log $w) | Should -Not -Contain 'connect Dev expected=0123456789ABCDEF0123456789ABCDEF01234567'
        $env:PE_FAKE_BUILD_FAIL = $null
    }

    It 'runs the same list again: an item the LCM test finds already in the desired state is NoActionRequired, in Test and in Apply mode' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes'), (Row Update 'Sales' 'PE_AADGroup_Changes')) @{
            '01-AADGroup-Changes|Test' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance'); NotInDesiredState = @(@{ ResourceId = '[AADGroup]AADGroup-Sales'; Error = $null }) }
            '01-AADGroup-Changes|Apply' = @{ InDesiredState = @('[AADGroup]AADGroup-Finance', '[AADGroup]AADGroup-Sales'); NotInDesiredState = @() } }
        Invoke-ApprovedApply $w | Out-Null
        $test = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        ($test.Items | Where-Object Key -eq 'Finance').Outcome | Should -Be 'NoActionRequired'
        ($test.Items | Where-Object Key -eq 'Sales').Outcome | Should -Be 'ToApply'
        Remove-Item -LiteralPath $w.Out -Recurse -Force
        Invoke-ApprovedApply $w -Mode Apply | Out-Null
        $apply = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        ($apply.Items | Where-Object Key -eq 'Finance').Outcome | Should -Be 'NoActionRequired'
        ($apply.Items | Where-Object Key -eq 'Sales').Outcome | Should -Be 'Applied'
        $apply.Complete | Should -BeTrue
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 hardening' {
    It 'refuses the test hook parameters unless test hooks are switched on' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $env:PE_TEST_HOOKS = $null
        { Invoke-ApprovedApply $w } | Should -Throw '*test hook*'
        @(Get-Log $w).Count | Should -Be 0
        $env:PE_TEST_HOOKS = '1'
    }

    It 'says so when the LCM test returned only an overall True/False, and does not pretend to list resources' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{ '01-AADGroup-Changes|Test' = @{ Detailed = $false; Overall = $false; InDesiredState = @(); NotInDesiredState = @() } }
        $messages = Invoke-ApprovedApply $w
        ($messages -join "`n") | Should -Match 'only an overall result'
        ($messages -join "`n") | Should -Not -Match 'In desired state: 0; not in desired state: 0'
    }

    It 'still writes result.json, and then stops with the reason, when the run is aborted part way' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        Remove-Item -LiteralPath (Join-Path $w.Root 'scenario\MOF\01-AADGroup-Changes\localhost.mof') -Force
        { Invoke-ApprovedApply $w -Mode Apply } | Should -Throw '*run stopped*'
        $result = Get-Content (Join-Path $w.Out 'result.json') -Raw | ConvertFrom-Json
        $result.Aborted | Should -BeLike '*No MOF*'
        $result.Items[0].Outcome | Should -Be 'Failed'
        (Get-Log $w)[-1] | Should -Be 'disconnect dev Writer'
    }
}

Describe 'pipelines\scripts\Invoke-PipelineApprovedApply.ps1 with a Blueprint list' {
    It 'needs no source export and gives the build the Blueprint and the target''s values' {
        $w = New-World
        Set-Scenario $w @((Row Create 'Finance' 'PE_AADGroup_Changes')) @{}
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $w.Root 'exp\dev')
        Set-Content (Join-Path $w.Root 'exp\dev\export.ps1') -Value '# x'
        $null = & $script:Script -ListPath (Join-Path $w.Root 'approvals\a.json') -TargetTenant Dev -SourceTenant Blueprint -TargetExportPath (Join-Path $w.Root 'exp\dev') `
            -BlueprintPath (Join-Path $w.Root 'Blueprint.json') -OutputPath $w.Out -Mode Test -ApprovalsRoot (Join-Path $w.Root 'approvals') -ConfigPath (Join-Path $w.Root 'cfg') `
            -BuildScript (Join-Path $w.Root 'fakes\Build.ps1') -LcmScript (Join-Path $w.Root 'fakes\Lcm.ps1') -LcmHost $script:Pwsh `
            -ConnectScript (Join-Path $w.Root 'fakes\Connect.ps1') -DisconnectScript (Join-Path $w.Root 'fakes\Disconnect.ps1') 6>&1 3>$null
        $log = (Get-Log $w) -join "`n"
        $log | Should -Match 'source=blueprint'
        $log | Should -Match 'blueprint Blueprint\.json domain=contoso-dev\.onmicrosoft\.com'
        $log | Should -Match 'paths src= tgt='
    }

    It 'still needs a source export for a tenant source' {
        $w = New-World
        { & $script:Script -ListPath (Join-Path $w.Root 'approvals\a.json') -TargetTenant Dev -SourceTenant PreProd -TargetExportPath $w.Root -OutputPath $w.Out `
                -ApprovalsRoot (Join-Path $w.Root 'approvals') -ConfigPath (Join-Path $w.Root 'cfg') } | Should -Throw '*SourceExportPath*'
    }
}

