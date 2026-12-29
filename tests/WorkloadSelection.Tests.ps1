BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent

    function script:Clear-WorkloadEnv
    {
        foreach ($name in @([Environment]::GetEnvironmentVariables().Keys | Where-Object { $_ -like 'PE_WL_*' }))
        {
            Remove-Item -LiteralPath "Env:$name"
        }
    }
}

Describe 'Invoke-PipelineExport.ps1 workload picker' {
    BeforeEach {
        $script:savedPicker = $env:PE_WORKLOAD
        Remove-Item Env:PE_WORKLOAD -ErrorAction SilentlyContinue

        # A copy of the script in a temp tree whose connect, disconnect and export steps are stubs that write marker lines.
        $script:tree = Join-Path $TestDrive 'repo'
        $scripts = New-Item -ItemType Directory -Path (Join-Path $tree 'pipelines\scripts') -Force
        New-Item -ItemType Directory -Path (Join-Path $tree 'tools'), (Join-Path $tree 'src\PolicyEngine\Data') -Force | Out-Null
        Copy-Item (Join-Path $repoRoot 'pipelines\scripts\Invoke-PipelineExport.ps1'), (Join-Path $repoRoot 'pipelines\scripts\Resolve-WorkloadChoice.ps1') -Destination $scripts
        Copy-Item (Join-Path $repoRoot 'src\PolicyEngine\Data\Workloads.psd1') -Destination (Join-Path $tree 'src\PolicyEngine\Data')
        Set-Content (Join-Path $scripts 'Connect-PipelineTenant.ps1') 'param($Environment, $Role) "CONNECT"'
        Set-Content (Join-Path $scripts 'Disconnect-PipelineTenant.ps1') 'param($Slug, $Role) "DISCONNECT"'
        Set-Content (Join-Path $tree 'tools\Export-M365DscTenant.ps1') 'param($Role, $Tenant, $Workloads, $OutputPath, [switch]$IncludeUserData) "EXPORT:$Workloads"; "USERS:$IncludeUserData"; "PROCESS:$PID"; if ($OutputPath -like ''*fail'') { exit 1 }'
        $script:exportScript = Join-Path $scripts 'Invoke-PipelineExport.ps1'
    }
    AfterEach { if ($null -eq $script:savedPicker) { Remove-Item Env:PE_WORKLOAD -ErrorAction SilentlyContinue } else { $env:PE_WORKLOAD = $script:savedPicker } }

    # Security and Compliance cannot connect in the session the Azure PowerShell task signed in (every SC type failed there).
    It 'runs the export in a process of its own' {
        $env:PE_WORKLOAD = 'SC'
        $out = @(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))
        $out | Should -Contain 'EXPORT:SC'
        $out | Should -Not -Contain "PROCESS:$PID"
    }

    It 'leaves users and mailboxes out unless the run asks for them' {
        $env:PE_WORKLOAD = 'EXO'
        $saved = $env:PE_USER_DATA
        try
        {
            Remove-Item Env:PE_USER_DATA -ErrorAction SilentlyContinue
            (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'USERS:False'
            $env:PE_USER_DATA = 'False'
            (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'USERS:False'
            $env:PE_USER_DATA = 'True'
            (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'USERS:True'
        }
        finally { $env:PE_USER_DATA = $saved }
    }

    It 'fails the step when the export fails, and still disconnects' {
        $env:PE_WORKLOAD = 'AAD'
        $seen = [System.Collections.Generic.List[string]]::new()
        { & $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'fail') | ForEach-Object { $seen.Add([string]$_) } } | Should -Throw '*exit code 1*'
        $seen | Should -Contain 'DISCONNECT'
    }

    It 'exports the one workload the picker names' {
        $env:PE_WORKLOAD = 'AAD'
        (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'EXPORT:AAD'
    }

    It 'exports every default workload for Full, and for no picker at all' {
        $env:PE_WORKLOAD = 'Full'
        (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'EXPORT:AAD,Intune,EXO,Teams,SC,SPO,OD'
        Remove-Item Env:PE_WORKLOAD
        (@(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'EXPORT:AAD,Intune,EXO,Teams,SC,SPO,OD'
    }

    It 'stops before it connects to the tenant when the picker is not a workload' {
        $env:PE_WORKLOAD = 'Exchange'
        $out = @()
        $thrown = $null
        try { $out = @(& $exportScript -Environment Dev -OutputPath (Join-Path $TestDrive 'out')) } catch { $thrown = $_ }
        $thrown.Exception.Message | Should -Match 'Exchange.*Full, AAD'
        ($out -join ' ') | Should -Not -Match 'CONNECT|EXPORT'
    }

    It 'lets a typed -Workloads win over the picker' {
        $env:PE_WORKLOAD = 'AAD'
        (@(& $exportScript -Environment Dev -Workloads 'EXO,SC' -OutputPath (Join-Path $TestDrive 'out'))) | Should -Contain 'EXPORT:EXO,SC'
    }
}

Describe 'Invoke-PipelineCompare.ps1 workload selection' {
    BeforeEach {
        $script:saved = @{}
        foreach ($name in @([Environment]::GetEnvironmentVariables().Keys | Where-Object { $_ -like 'PE_WL_*' }))
        {
            $script:saved[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        Clear-WorkloadEnv

        # The compare script in a temp tree with stubs that echo the complete-workload list they receive.
        $script:tree = Join-Path $TestDrive 'repo'
        $scripts = New-Item -ItemType Directory -Path (Join-Path $tree 'pipelines\scripts') -Force
        New-Item -ItemType Directory -Path (Join-Path $tree 'tools'), (Join-Path $tree 'src\PolicyEngine\Data') -Force | Out-Null
        Copy-Item (Join-Path $repoRoot 'pipelines\scripts\Invoke-PipelineCompare.ps1'), (Join-Path $repoRoot 'pipelines\scripts\Resolve-WorkloadChoice.ps1') -Destination $scripts
        Copy-Item (Join-Path $repoRoot 'src\PolicyEngine\Data\Workloads.psd1') -Destination (Join-Path $tree 'src\PolicyEngine\Data')
        Set-Content (Join-Path $scripts 'Get-PipelineConfig.ps1') '[pscustomobject]@{ TenantDomain = ''d.example''; OrganizationName = ''d.example''; WriterAppId = ''x'' }'
        Set-Content (Join-Path $scripts 'Connect-PipelineTenant.ps1') 'param($Environment, $Role, [switch]$ThumbprintOnly) ''THUMB'''
        Set-Content (Join-Path $tree 'tools\Invoke-PEPipelineCompare.ps1') @'
param($SourceExportPath, $TargetExportPath, $OutputPath, $TargetTenantDomain, $CompleteWorkload, $MofLayout, [switch]$SplitByType, $ConfigurationFolder, [switch]$Compile, $ApplicationId, $CertificateThumbprint, $OrganizationName)
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
Set-Content (Join-Path $OutputPath 'complete.txt') ('[' + $CompleteWorkload + ']')
'{"OpenFindings":0,"ByKind":"","Manual":0}' | Set-Content (Join-Path $OutputPath 'summary.json')
'@
        $script:compareScript = Join-Path $scripts 'Invoke-PipelineCompare.ps1'
        $script:outDir = Join-Path $TestDrive 'cmp'
    }
    AfterEach {
        Clear-WorkloadEnv
        foreach ($name in $script:saved.Keys) { Set-Item -LiteralPath "Env:$name" -Value $script:saved[$name] }
    }

    It 'Full (and no picker at all) treats every default workload as complete' {
        & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir 3>$null 6>$null
        Get-Content (Join-Path $outDir 'complete.txt') -Raw | Should -Match '\A\[AAD,Intune,EXO,Teams,SC,SPO,OD\]'
    }

    It 'one workload from the picker is the only complete one' {
        & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir -Workload 'EXO' 3>$null 6>$null
        Get-Content (Join-Path $outDir 'complete.txt') -Raw | Should -Match '\A\[EXO\]'
    }

    It 'a workload that is not in the list stops the run, naming the choices' {
        { & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir -Workload 'Nope' 3>$null 6>$null } | Should -Throw '*not one of*'
    }

    It 'ignores leftover PE_WL_ variables: the picker alone decides' {
        $env:PE_WL_AAD = 'False'
        & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir 3>$null 6>$null
        Get-Content (Join-Path $outDir 'complete.txt') -Raw | Should -Match '\A\[AAD,Intune,EXO,Teams,SC,SPO,OD\]'
    }

    It 'lets a typed -CompleteWorkloads win over the picker' {
        & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir -Workload 'AAD' -CompleteWorkloads 'Teams' 3>$null 6>$null
        Get-Content (Join-Path $outDir 'complete.txt') -Raw | Should -Match '\A\[Teams\]'
    }

    It 'marks the run SucceededWithIssues when the compare recorded problems' {
        Set-Content (Join-Path $tree 'tools\Invoke-PEPipelineCompare.ps1') @'
param($SourceExportPath, $TargetExportPath, $OutputPath, $TargetTenantDomain, $CompleteWorkload, [switch]$SplitByType, $ConfigurationFolder)
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
'{"OpenFindings":2,"ByKind":"Missing=2","Manual":0,"Problems":[{"Set":"Combined","Stage":"Compile Changes","Message":"conflict"}]}' | Set-Content (Join-Path $OutputPath 'summary.json')
'@
        $log = & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir 3>$null 6>&1 | Out-String
        $log | Should -Match ([regex]::Escape('##vso[task.complete result=SucceededWithIssues;]'))
    }

    It 'writes compare-error.txt and exits 1 when the compare fails' {
        Set-Content (Join-Path $tree 'tools\Invoke-PEPipelineCompare.ps1') 'param($SourceExportPath, $TargetExportPath, $OutputPath, $TargetTenantDomain, $CompleteWorkload, [switch]$SplitByType, $ConfigurationFolder) throw ''export.ps1 unreadable'''
        $global:LASTEXITCODE = 0
        $log = & $compareScript -SourceExportPath a -TargetExportPath b -OutputPath $outDir 3>$null 6>&1 | Out-String
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match 'task\.logissue type=error\]The comparison failed: export\.ps1 unreadable'
        Get-Content (Join-Path $outDir 'compare-error.txt') -Raw | Should -Match 'export\.ps1 unreadable'
    }
}
