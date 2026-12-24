BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force

    function New-Raw ([string]$Type, [hashtable]$Properties) { [pscustomobject]@{ ResourceType = $Type; Properties = $Properties } }
    function Test-Excluded ([hashtable]$Policy, [object[]]$Raw)
    {
        InModuleScope PolicyEngine -Parameters @{ P = $Policy; R = $Raw } {
            param ($P, $R)
            Test-PEPolicyExclusionPresent -Policy ([pscustomobject]@{ ResourceType = 'AADConditionalAccessPolicy'; Key = 'P'; Properties = $P }) -RawRecord $R
        }
    }
    $script:Users = New-Raw 'AADUser' @{ UserPrincipalName = 'bg@fabrikam.onmicrosoft.com' }
}

Describe 'Test-PEPolicyExclusionPresent' {
    It 'is false for an empty excluded group' {
        Test-Excluded @{ ExcludeGroups = @('Exempt') } @((New-Raw 'AADGroup' @{ DisplayName = 'Exempt' }), $Users) | Should -BeFalse
    }
    It 'is false for a missing excluded group' {
        Test-Excluded @{ ExcludeGroups = @('Exempt') } @($Users) | Should -BeFalse
    }
    It 'is true for an excluded group with a member' {
        Test-Excluded @{ ExcludeGroups = @('Exempt') } @((New-Raw 'AADGroup' @{ DisplayName = 'Exempt'; Members = @('a@fabrikam.onmicrosoft.com') }), $Users) | Should -BeTrue
    }
    It 'is true for an excluded user the tenant has, and false for one it does not' {
        Test-Excluded @{ ExcludeUsers = @('BG@fabrikam.onmicrosoft.com') } @($Users) | Should -BeTrue
        Test-Excluded @{ ExcludeUsers = @('gone@fabrikam.onmicrosoft.com') } @($Users) | Should -BeFalse
    }
    It 'takes an excluded user on trust when users were not exported' {
        Test-Excluded @{ ExcludeUsers = @('bg@fabrikam.onmicrosoft.com') } @((New-Raw 'AADGroup' @{ DisplayName = 'G' })) | Should -BeTrue
    }
    It 'does not take a user on trust when the export failed to read users' {
        InModuleScope PolicyEngine {
            Test-PEPolicyExclusionPresent -Policy ([pscustomobject]@{ Properties = @{ ExcludeUsers = @('bg@fabrikam.onmicrosoft.com') } }) -RawRecord @() -UsersUnread | Should -BeFalse
        }
    }
    It 'counts a nested group that has a member, and not an empty one' {
        $outer = New-Raw 'AADGroup' @{ DisplayName = 'Outer'; GroupAsMembers = @('Inner') }
        Test-Excluded @{ ExcludeGroups = @('Outer') } @($outer, (New-Raw 'AADGroup' @{ DisplayName = 'Inner'; Members = @('a@$OrganizationName') })) | Should -BeTrue
        Test-Excluded @{ ExcludeGroups = @('Outer') } @($outer, (New-Raw 'AADGroup' @{ DisplayName = 'Inner' })) | Should -BeFalse
    }
    It 'is true when nothing is excluded' {
        Test-Excluded @{ State = 'enabled'; ExcludeUsers = @() } @($Users) | Should -BeTrue
    }
    It 'does not treat <_> as an excluded identity' -ForEach 'ExcludeLocations', 'ExcludePlatforms', 'ExcludeServicePrincipals', 'ExcludeApplications' {
        Test-Excluded @{ $_ = @('something') } @($Users) | Should -BeTrue
    }
    It 'does not count a keyword or a role as somebody who can still sign in' {
        Test-Excluded @{ ExcludeUsers = @('GuestsOrExternalUsers') } @($Users) | Should -BeFalse
        Test-Excluded @{ ExcludeRoles = @('Global Administrator') } @($Users) | Should -BeFalse
    }
}
