BeforeAll {
    $script:Protect = Join-Path $PSScriptRoot '..\pipelines\scripts\Protect-LogText.ps1'
    $script:Scripts = 'Invoke-PipelineApply.ps1', 'Invoke-PipelineApprovedApply.ps1' | ForEach-Object { Join-Path $PSScriptRoot "..\pipelines\scripts\$_" }
}

Describe 'pipelines\scripts\Protect-LogText.ps1' {
    It 'breaks a logging command marker, in any case, so Azure DevOps does not run it' -ForEach @(
        @{ Text = '##vso[task.setvariable variable=x]1' }, @{ Text = '##VSO[task.complete result=Succeeded;]' },
        @{ Text = "line one`n##vso[task.logissue type=error]x" }, @{ Text = '##[error]boom' }, @{ Text = 'a ##[group]b' }) {
        $out = & $script:Protect -Text $Text
        $out | Should -Not -Match '(?i)##(vso)?\['
        $out | Should -Match '(?i)#\\#(vso)?\['
    }

    It 'cannot be given a marker by control characters that are removed (<Name>)' -ForEach @(
        @{ Name = 'bell between the hashes'; Text = "#$([char]7)#vso[task.setvariable variable=x]1" },
        @{ Name = 'nul inside vso'; Text = "##v$([char]0)so[task.complete result=Succeeded;]" },
        @{ Name = 'control between the hashes and vso'; Text = "##$([char]1)vso[task.setvariable variable=x]1" },
        @{ Name = 'lone carriage return before the marker'; Text = "x`r##vso[task.complete result=Failed;]" },
        @{ Name = 'control before the bracket'; Text = "##[$([char]1)error]x" }) {
        $out = & $script:Protect -Text $Text
        $out | Should -Not -Match '(?i)##(vso)?\['
    }

    It 'leaves ordinary text alone, including a single # and brackets' {
        & $script:Protect -Text "Resource [AADGroup]Sales #1 failed: 'x'" | Should -BeExactly "Resource [AADGroup]Sales #1 failed: 'x'"
    }

    It 'keeps line breaks, or with -SingleLine turns them into one line' {
        (& $script:Protect -Text "a`nb") | Should -BeExactly "a`nb"
        (& $script:Protect -Text "a`r`n  b`nc" -SingleLine) | Should -BeExactly 'a | b | c'
        (& $script:Protect -Text "a`rb" -SingleLine) | Should -BeExactly 'a | b'
    }

    It 'removes control characters and cuts long text' {
        (& $script:Protect -Text "a$([char]0)b$([char]7)c") | Should -BeExactly 'abc'
        $cut = & $script:Protect -Text ('x' * 50) -MaxLength 10
        $cut | Should -BeExactly ('x' * 10 + '... (cut)')
    }

    It 'gives an empty string for null or empty text' {
        & $script:Protect -Text $null | Should -BeExactly ''
        & $script:Protect -Text '' | Should -BeExactly ''
    }
}

Describe 'the apply scripts log tenant and LCM text only through Protect-LogText' {
    It 'has no raw ResourceId, Error or LCM output in a log line of <Name>' -ForEach @(
        @{ Name = 'Invoke-PipelineApply.ps1'; Index = 0 }, @{ Name = 'Invoke-PipelineApprovedApply.ps1'; Index = 1 }) {
        $text = Get-Content -LiteralPath $script:Scripts[$Index] -Raw
        $text | Should -Match 'Protect-LogText\.ps1'
        $text | Should -Not -Match '\$\(\$_\.ResourceId\)'
        $text | Should -Not -Match '\$\(\$_\.Error\)'
        $text | Should -Not -Match '\$\(\$output -join'
    }
}
