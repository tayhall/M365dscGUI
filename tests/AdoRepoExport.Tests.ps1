BeforeAll {
    $script:root = Split-Path -Parent $PSScriptRoot
    $script:tool = Join-Path $root 'tools\Export-PEAdoRepo.ps1'
    $script:manifest = Import-PowerShellDataFile (Join-Path $root 'pipelines\ado-manifest.psd1')
}

Describe 'ADO manifest' {
    It 'lists only paths that exist' {
        $bad = @(@($manifest.Include) + @($manifest.ModuleFiles) + @($manifest.Tests) | Where-Object { -not (Test-Path (Join-Path $root $_)) })
        $bad | Should -BeNullOrEmpty
    }
    It 'lists no module file twice' {
        $dupes = @($manifest.ModuleFiles | Group-Object | Where-Object Count -gt 1)
        $dupes | Should -BeNullOrEmpty
    }
}

Describe 'Export-PEAdoRepo' {
    BeforeEach { $script:dest = Join-Path ([IO.Path]::GetTempPath()) ("ado-" + [guid]::NewGuid().ToString('N')) }
    AfterEach { Remove-Item $dest -Recurse -Force -ErrorAction SilentlyContinue }

    It 'copies the manifest and leaves out the GUI and standards data' {
        & $tool -Destination $dest 6>$null
        Test-Path (Join-Path $dest 'pipelines\scripts\Invoke-PipelineExport.ps1') | Should -BeTrue
        Test-Path (Join-Path $dest 'src\PolicyEngine\PolicyEngine.psd1') | Should -BeTrue
        Test-Path (Join-Path $dest 'gui') | Should -BeFalse
        Test-Path (Join-Path $dest 'src\PolicyEngine\Data\StandardSources.psd1') | Should -BeFalse
    }
    It 'never overwrites the destination repo own config, settings or generated YAML' {
        New-Item -ItemType Directory -Force (Join-Path $dest 'pipelines\config') | Out-Null
        Set-Content (Join-Path $dest 'pipelines\config\Dev.psd1') 'mine'
        Set-Content (Join-Path $dest 'pipelines\Export-Dev.yaml') 'mine'
        & $tool -Destination $dest 6>$null
        Get-Content (Join-Path $dest 'pipelines\config\Dev.psd1') | Should -Be 'mine'
        Get-Content (Join-Path $dest 'pipelines\Export-Dev.yaml') | Should -Be 'mine'
    }
    It 'never copies the settings, the tenant config or generated YAML into a destination that has none of them' {
        & $tool -Destination $dest 6>$null
        Test-Path (Join-Path $dest 'pipelines\pipeline.settings.psd1') | Should -BeFalse
        Test-Path (Join-Path $dest 'pipelines\config') | Should -BeFalse
        @(Get-ChildItem (Join-Path $dest 'pipelines') -Filter *.yaml -ErrorAction SilentlyContinue).Count | Should -Be 0
        Test-Path (Join-Path $dest 'pipelines\pipeline.settings.example.psd1') | Should -BeTrue
    }
    It 'reports stale files and deletes them only with -RemoveStale, never .git' {
        & $tool -Destination $dest 6>$null
        New-Item -ItemType Directory -Force (Join-Path $dest 'tools'), (Join-Path $dest '.git') | Out-Null
        Set-Content (Join-Path $dest 'tools\Old.ps1') 'x'
        Set-Content (Join-Path $dest '.git\HEAD') 'x'
        & $tool -Destination $dest -WarningAction SilentlyContinue 6>$null
        Test-Path (Join-Path $dest 'tools\Old.ps1') | Should -BeTrue
        & $tool -Destination $dest -RemoveStale 6>$null
        Test-Path (Join-Path $dest 'tools\Old.ps1') | Should -BeFalse
        Test-Path (Join-Path $dest '.git\HEAD') | Should -BeTrue
    }
    It 'refuses a destination inside this repo' {
        { & $tool -Destination (Join-Path $root 'data\ado') } | Should -Throw '*inside this repo*'
    }
}

Describe 'ADO manifest completeness' {
    It 'carries every file that defines a function the carried code calls' {
        $root = Resolve-Path (Join-Path $PSScriptRoot '..')
        $manifest = Import-PowerShellDataFile (Join-Path $root 'pipelines\ado-manifest.psd1')
        $listed = @($manifest.Include) + @($manifest.ModuleFiles) | ForEach-Object { (Join-Path $root $_).TrimEnd('\') }
        $isKept = { param ($path) [bool]($listed | Where-Object { $path -eq $_ -or $path.StartsWith($_ + '\') }) }
        $all = @(Get-ChildItem (Join-Path $root 'src'), (Join-Path $root 'tools'), (Join-Path $root 'pipelines\scripts') -Recurse -Filter *.ps1 -File)
        $definedIn = @{}
        $kept = @()
        foreach ($file in $all)
        {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            foreach ($f in $ast.FindAll({ param ($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $definedIn[$f.Name] = $file.FullName }
            if (& $isKept $file.FullName) { $kept += ,@($file, $ast) }
        }
        $missing = foreach ($pair in $kept)
        {
            foreach ($c in $pair[1].FindAll({ param ($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            {
                $name = $c.GetCommandName()
                if ($name -and $definedIn.ContainsKey($name) -and -not (& $isKept $definedIn[$name])) { "$name (in $($definedIn[$name].Substring($root.Path.Length + 1))) is called by $($pair[0].Name)" }
            }
        }
        @($missing | Sort-Object -Unique) | Should -BeNullOrEmpty
    }
}
