BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
    $script:Dir = Join-Path $PSScriptRoot '..\pipelines\scripts'

    function New-Approvals
    {
        param ([string]$Tenant = 'dev', [string]$SourceTenant = 'preprod')
        $env:PE_TEST_HOOKS = '1'
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('pe-ah-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'approvals') -Force | Out-Null
        $side = { param ($run) @{ Run = $run; ExportedAt = '2026-11-03T10:00:00Z'; Fingerprint = ('a' * 64) } }
        $list = New-PEApprovedList -Tenant $Tenant -SourceTenant $SourceTenant -ApprovedBy 'andrew' -Source (& $side $(if ($SourceTenant -eq 'blueprint') { '0' } else { '4711' })) -Target (& $side '4712') -ModuleVersion '2.26.1104.1' `
            -Item @(@{ Action = 'Create'; ResourceType = 'AADGroup'; Key = 'Finance'; ExcludedProperties = @() })
        $path = Join-Path $root 'approvals\a.json'
        Save-PEApprovedList -List $list -Path $path
        [pscustomobject]@{ Root = $root; Approvals = (Join-Path $root 'approvals'); List = $path }
    }
}

Describe 'pipelines\scripts\Test-ApprovalLocation.ps1' {
    It 'returns the full path of a list inside the approvals folder on the default branch' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        (& (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath $a.List -ApprovalsRoot $a.Approvals) | Should -Be ([System.IO.Path]::GetFullPath($a.List))
    }

    It 'refuses another branch, naming the branch' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/feature/x'
        { & (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath $a.List -ApprovalsRoot $a.Approvals } | Should -Throw '*default branch*feature/x*'
    }

    It 'refuses a list outside the approvals folder, including one that only starts with the same name' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $sibling = Join-Path $a.Root 'approvals-evil'
        New-Item -ItemType Directory -Path $sibling | Out-Null
        Copy-Item $a.List (Join-Path $sibling 'a.json')
        { & (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath (Join-Path $sibling 'a.json') -ApprovalsRoot $a.Approvals } | Should -Throw '*approvals folder*'
        { & (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath (Join-Path $a.Approvals '..\x.json') -ApprovalsRoot $a.Approvals } | Should -Throw '*approvals folder*'
    }

    It 'refuses a list that does not exist' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        { & (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath (Join-Path $a.Approvals 'nope.json') -ApprovalsRoot $a.Approvals } | Should -Throw '*No approved list*'
    }
}

Describe 'pipelines\scripts\Read-ApprovedList.ps1' {
    It 'prints the two export run ids as pipeline variables and a one-line summary' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $out = @(& (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals 6>&1 | ForEach-Object { "$_" })
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_RUN]4711'
        $out | Should -Contain '##vso[task.setvariable variable=TARGET_RUN]4712'
        ($out -join "`n") | Should -Match 'Create 1 AADGroup'
    }

    It 'names the tenants of a list: the source (default PreProd for an old list) and the target, with their artifacts' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $out = @(& (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals 6>&1 | ForEach-Object { "$_" })
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_TENANT]PreProd'
        $out | Should -Contain '##vso[task.setvariable variable=TARGET_TENANT]Dev'
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_ARTIFACT]PreProdExport'
        $out | Should -Contain '##vso[task.setvariable variable=TARGET_ARTIFACT]DevExport'
    }

    It 'reads a Prod-to-PreProd list for the PreProd target' {
        $a = New-Approvals -Tenant 'preprod' -SourceTenant 'prod'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $out = @(& (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant PreProd -ApprovalsRoot $a.Approvals 6>&1 | ForEach-Object { "$_" })
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_TENANT]Prod'
        $out | Should -Contain '##vso[task.setvariable variable=TARGET_TENANT]PreProd'
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_ARTIFACT]ProdExport'
    }

    It 'a Blueprint list sets SOURCE_TENANT Blueprint and no source run' {
        $a = New-Approvals -SourceTenant 'blueprint'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $out = @(& (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals 6>&1 | ForEach-Object { "$_" })
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_TENANT]Blueprint'
        $out | Should -Contain '##vso[task.setvariable variable=SOURCE_RUN]0'
        $out | Should -Contain '##vso[task.setvariable variable=TARGET_RUN]4712'
    }

    It 'refuses a list that is for another tenant than the pipeline run applies to, before anything is downloaded' {
        $a = New-Approvals -Tenant 'preprod' -SourceTenant 'prod'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        { & (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals } | Should -Throw "*for tenant 'preprod'*applies to Dev*"
    }

    It 'refuses a list that is for a tenant the pipelines do not know' {
        $a = New-Approvals -Tenant 'contoso'
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        { & (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals } | Should -Throw "*'contoso'*not one of*"
    }

    It 'refuses a list that does not pass the format rules' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $json = (Get-Content $a.List -Raw | ConvertFrom-Json -DateKind String)
        $json.Items[0] | Add-Member -NotePropertyName Value -NotePropertyValue 'x'
        $bad = Join-Path $a.Approvals 'bad.json'
        [System.IO.File]::WriteAllText($bad, ($json | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
        { & (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $bad -TargetTenant Dev -ApprovalsRoot $a.Approvals } | Should -Throw 'Approved list*'
    }

    It 'refuses another branch before reading the list' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/other'
        { & (Join-Path $script:Dir 'Read-ApprovedList.ps1') -ListPath $a.List -TargetTenant Dev -ApprovalsRoot $a.Approvals } | Should -Throw '*default branch*'
    }
}

Describe 'pipelines\scripts\New-ExportRetentionLease.ps1' {
    It 'asks Azure DevOps to keep both export runs, with the pipeline definition of each' {
        $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'
        $env:SYSTEM_TEAMPROJECT = 'Platform'
        $env:SYSTEM_ACCESSTOKEN = 'token-not-logged'
        $global:PERetentionCalls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestMethod { $global:PERetentionCalls.Add(@{ Uri = $Uri; Body = $Body; Headers = $Headers }) }
        & (Join-Path $script:Dir 'New-ExportRetentionLease.ps1') -SourceRun 4711 -TargetRun 4712 -SourceDefinitionId 21 -TargetDefinitionId 22 -DaysValid 60 6>&1 | Out-Null
        $global:PERetentionCalls.Count | Should -Be 1
        $global:PERetentionCalls[0].Uri | Should -BeLike 'https://dev.azure.com/contoso/Platform/_apis/build/retention/leases?api-version=7.1'
        $body = $global:PERetentionCalls[0].Body | ConvertFrom-Json
        @($body).Count | Should -Be 2
        @($body.runId | Sort-Object) | Should -Be @(4711, 4712)
        @($body | Where-Object runId -EQ 4711).definitionId | Should -Be 21
        @($body | Where-Object runId -EQ 4712).definitionId | Should -Be 22
        $body[0].daysValid | Should -Be 60
        $body[0].protectPipeline | Should -BeFalse
        Remove-Variable -Name PERetentionCalls -Scope Global
    }

    It 'keeps only the target run when the source is the Blueprint (run 0)' {
        $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'; $env:SYSTEM_TEAMPROJECT = 'Platform'; $env:SYSTEM_ACCESSTOKEN = 'token-not-logged'
        $global:PERetentionCalls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestMethod { $global:PERetentionCalls.Add($Body) }
        & (Join-Path $script:Dir 'New-ExportRetentionLease.ps1') -SourceRun 0 -TargetRun 4712 -SourceDefinitionId 0 -TargetDefinitionId 22 6>&1 | Out-Null
        @(($global:PERetentionCalls[0] | ConvertFrom-Json).runId) | Should -Be @(4712)
        Remove-Variable -Name PERetentionCalls -Scope Global
    }

    It 'warns and carries on when Azure DevOps refuses (the build identity may lack the permission)' {
        $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/contoso/'
        $env:SYSTEM_TEAMPROJECT = 'Platform'
        $env:SYSTEM_ACCESSTOKEN = 'token-not-logged'
        Mock Invoke-RestMethod { throw 'TF400813: not authorized' }
        $out = @(& (Join-Path $script:Dir 'New-ExportRetentionLease.ps1') -SourceRun 1 -TargetRun 2 -SourceDefinitionId 21 -TargetDefinitionId 22 6>&1 | ForEach-Object { "$_" })
        ($out -join "`n") | Should -Match 'task\.logissue type=warning'
        ($out -join "`n") | Should -Not -Match 'token-not-logged'
    }

    It 'refuses a run id or a definition id that is not digits' {
        { & (Join-Path $script:Dir 'New-ExportRetentionLease.ps1') -SourceRun '12a' -TargetRun 2 -SourceDefinitionId 21 -TargetDefinitionId 22 } | Should -Throw
        { & (Join-Path $script:Dir 'New-ExportRetentionLease.ps1') -SourceRun 1 -TargetRun 2 -SourceDefinitionId 'x' -TargetDefinitionId 22 } | Should -Throw
    }
}

Describe 'pipelines\scripts\Test-ApprovalLocation.ps1 test hook' {
    It 'refuses another approvals folder unless test hooks are switched on' {
        $a = New-Approvals
        $env:BUILD_SOURCEBRANCH = 'refs/heads/main'
        $env:PE_TEST_HOOKS = $null
        { & (Join-Path $script:Dir 'Test-ApprovalLocation.ps1') -ListPath $a.List -ApprovalsRoot $a.Approvals } | Should -Throw '*test hook*'
        $env:PE_TEST_HOOKS = '1'
    }
}

Describe 'pipelines\scripts\Resolve-ExportPipelineIds.ps1' {
    BeforeAll {
        $script:Script = Join-Path $PSScriptRoot '..\pipelines\scripts\Resolve-ExportPipelineIds.ps1'
        $env:SYSTEM_COLLECTIONURI = 'https://dev.azure.com/org/'; $env:SYSTEM_TEAMPROJECT = 'My Project'; $env:SYSTEM_ACCESSTOKEN = 'tok'
    }
    AfterAll { Remove-Item Env:SYSTEM_COLLECTIONURI, Env:SYSTEM_TEAMPROJECT, Env:SYSTEM_ACCESSTOKEN -ErrorAction SilentlyContinue }

    It 'looks both pipelines up by exact name and sets the two variables' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }, [pscustomobject]@{ id = 9; name = 'Pre extra' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev') -join "`n"
        $out | Should -Match 'variable=EXPORT_PREPROD_ID\]4'
        $out | Should -Match 'variable=EXPORT_DEV_ID\]3'
        $out | Should -Not -Match 'tok'
    }

    It 'with -SourceTenant and -TargetTenant also sets SOURCE_EXPORT_ID and TARGET_EXPORT_ID to the ids of those two tenants'' pipelines' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 7; name = 'Prod' }) } } -ParameterFilter { $Uri -match 'name=Prod&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod' -Require 'Prod,PreProd' -SourceTenant Prod -TargetTenant PreProd) -join "`n"
        $out | Should -Match 'variable=SOURCE_EXPORT_ID\]7'
        $out | Should -Match 'variable=TARGET_EXPORT_ID\]4'
    }

    It 'sets EXPORT_PROD_ID when -ProdName is given' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 7; name = 'Prod' }) } } -ParameterFilter { $Uri -match 'name=Prod&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod') -join "`n"
        $out | Should -Match 'variable=EXPORT_PROD_ID\]7'
    }

    It 'a Prod pipeline that does not exist yet only warns, naming it, so PreProd and Dev still work' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Prod&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod' 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $out | Should -Match "task\.logissue type=warning\].*'Prod'"
        $out | Should -Match 'variable=EXPORT_DEV_ID\]3'
        $out | Should -Not -Match 'EXPORT_PROD_ID'
    }

    It 'only the required tenants must exist: a missing PreProd pipeline only warns when just Dev is required, and the map holds just Dev' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -Require 'Dev' 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $out | Should -Match "task\.logissue type=warning\].*'Pre'"
        $out | Should -Match '(?m)variable=EXPORT_TENANT_MAP\]Dev=3\s*$'
        $out | Should -Not -Match 'EXPORT_PREPROD_ID'
    }

    It 'accepts Blueprint in -Require: it is not a tenant, so only the other one must exist' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -Require 'Blueprint,Dev' 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $out | Should -Match 'EXPORT_TENANT_MAP\]Dev=3'
    }

    It 'gives a Blueprint source the export id 0' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -Require 'Blueprint,Dev' -SourceTenant Blueprint -TargetTenant Dev 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $out | Should -Match 'variable=SOURCE_EXPORT_ID\]0'
        $out | Should -Match 'variable=TARGET_EXPORT_ID\]3'
    }

    It 'a required tenant whose pipeline is missing stops, naming the pipeline' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        { & $script:Script -PreProdName 'Pre' -DevName 'Dev' -Require 'PreProd' } | Should -Throw "*'Pre'*"
    }

    It 'a required Prod pipeline that is missing stops' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } } -ParameterFilter { $Uri -match 'name=Prod&' }
        { & $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod' -Require 'Prod' } | Should -Throw "*'Prod'*"
    }

    It 'EXPORT_TENANT_MAP holds every tenant found' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 7; name = 'Prod' }) } } -ParameterFilter { $Uri -match 'name=Prod&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }) } } -ParameterFilter { $Uri -match 'name=Pre&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=Dev&' }
        $out = @(& $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod' 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $out | Should -Match 'variable=EXPORT_TENANT_MAP\]Dev=3;PreProd=4;Prod=7'
    }

    It 'refuses a Require list that is not tenant names' {
        { & $script:Script -PreProdName 'Pre' -DevName 'Dev' -Require 'Dev; x' } | Should -Throw
    }

    It 'still stops when two pipelines are named like the Prod pipeline' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 4; name = 'Pre' }, [pscustomobject]@{ id = 3; name = 'Dev' }) } } -ParameterFilter { $Uri -match 'name=(Pre|Dev)&' }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @([pscustomobject]@{ id = 7; name = 'Prod' }, [pscustomobject]@{ id = 8; name = 'Prod' }) } } -ParameterFilter { $Uri -match 'name=Prod&' }
        { & $script:Script -PreProdName 'Pre' -DevName 'Dev' -ProdName 'Prod' } | Should -Throw "*More than one*'Prod'*"
    }

    It 'stops, naming the pipeline, when none has that name' {
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } }
        { & $script:Script -PreProdName 'Pre' -DevName 'Dev' } | Should -Throw "*'Pre'*"
    }
}
