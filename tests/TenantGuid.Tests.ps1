BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force
}

Describe 'the tenant GUID the export writes into values' {
    It 'is rendered as the $TenantGuid variable, a separate operand like $OrganizationName' {
        InModuleScope PolicyEngine {
            ConvertTo-PEDscStringLiteral -Value 'Ids$($ConfigurationData.NonNodeData.TenantGuid)_x' | Should -BeExactly '(-join @(''Ids'', $TenantGuid, ''_x''))'
            ConvertTo-PEDscStringLiteral -Value '$($ConfigurationData.NonNodeData.TenantGuid)' | Should -BeExactly '(-join @($TenantGuid))'
            ConvertTo-PEDscStringLiteral -Value 'a@$OrganizationName/$($ConfigurationData.NonNodeData.TenantGuid)' | Should -BeExactly '(-join @(''a@'', $OrganizationName, ''/'', $TenantGuid))'
            ConvertTo-PEDscStringLiteral -Value 'plain' | Should -BeExactly '''plain'''
        }
    }
}
