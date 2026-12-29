BeforeAll {
    Import-Module "$PSScriptRoot\..\src\PolicyEngine\PolicyEngine.psd1" -Force

    function New-Rec
    {
        param ([string]$Type, [string]$Key, [hashtable]$Properties = @{})
        $props = [ordered]@{ DisplayName = $Key }
        foreach ($name in $Properties.Keys) { $props[$name] = $Properties[$name] }
        [pscustomobject]@{ ResourceType = $Type; Key = $Key; Workload = 'Entra ID'; Properties = $props }
    }
    function New-St
    {
        param ([string]$Tenant, [object[]]$Records = @())
        & (Get-Module PolicyEngine) { param ($t, $r) New-PEState -Records $r -NotChecked @() -Meta @{ TenantId = $t; ExportedAt = '2026-12-18'; Source = 'test' } } $Tenant $Records
    }
    function Get-Finding
    {
        param ([object[]]$Source, [object[]]$Target, [string]$TargetTenant = 'dev.onmicrosoft.com', [switch]$NoNoise)
        $a = @{ Blueprint = (New-St 'preprod.onmicrosoft.com' $Source); Target = (New-St $TargetTenant $Target) }
        if ($NoNoise) { $a.NoNoiseRules = $true }
        @(Compare-PEState @a -WarningAction SilentlyContinue)
    }
}

Describe 'Noise rules (cross-tenant)' {
    It 'suppresses an enterprise application whose application is not an app registration of the tenant that holds it' {
        $f = Get-Finding -Source @(New-Rec AADServicePrincipal 'My Apps' @{ AppId = 'My Apps' }) -Target @(New-Rec AADServicePrincipal 'Office 365 Reports' @{ AppId = 'Office 365 Reports' })
        @($f).Count | Should -Be 2
        @($f.State | Select-Object -Unique) | Should -Be @('Suppressed')
        @($f.RuleId | Select-Object -Unique) | Should -Be @('not-tenant-owned-app')
        $f[0].Reason | Should -Not -BeNullOrEmpty
    }

    It 'keeps a service principal Open when its application is an app registration of the tenant (by display name or app id)' {
        $source = @(
            (New-Rec AADApplication 'Contoso Portal' @{ AppId = '11111111-1111-1111-1111-111111111111' })
            (New-Rec AADApplication 'Other Portal' @{ AppId = '22222222-2222-2222-2222-222222222222' })
            (New-Rec AADServicePrincipal 'Contoso Portal' @{ AppId = 'Contoso Portal' })
            (New-Rec AADServicePrincipal 'Other Portal' @{ AppId = '22222222-2222-2222-2222-222222222222' }))
        $f = Get-Finding -Source $source -Target @()
        @($f | Where-Object ResourceType -eq 'AADServicePrincipal' | ForEach-Object State | Select-Object -Unique) | Should -Be @('Open')
    }

    It 'keeps a service principal Open when its record has no AppId (nothing says whose it is)' {
        $f = Get-Finding -Source @(New-Rec AADServicePrincipal 'Mystery') -Target @()
        $f[0].State | Should -Be 'Open'
    }

    It 'suppresses a Changed difference of an enterprise application too' {
        $f = Get-Finding -Source @(New-Rec AADServicePrincipal 'Forms' @{ AppId = 'Forms'; ReplyUrls = @('a') }) -Target @(New-Rec AADServicePrincipal 'Forms' @{ AppId = 'Forms'; ReplyUrls = @('b') })
        $f[0].Kind | Should -Be 'Changed'
        $f[0].State | Should -Be 'Suppressed'
    }

    It 'suppresses the role definition that comes and goes between exports, by its exact name only' {
        $f = Get-Finding -Source @((New-Rec AADRoleDefinition 'Resource Policy Administrator'), (New-Rec AADRoleDefinition 'Resource Policy Administrator Copy')) -Target @()
        ($f | Where-Object Key -eq 'Resource Policy Administrator').State | Should -Be 'Suppressed'
        ($f | Where-Object Key -eq 'Resource Policy Administrator Copy').State | Should -Be 'Open'
    }

    It 'matches generated role group names on both sides, and leaves a custom role group Open' {
        $f = Get-Finding -Source @(
            (New-Rec EXORoleGroup 'TenantAdmins_610116055'), (New-Rec EXORoleGroup 'RIM-MailboxAdmins9a109cd44eb64fb6ab310c6ef34f9ae5'),
            (New-Rec EXORoleGroup 'Helpdesk_2026'), (New-Rec EXORoleGroup 'Sales Admins')) -Target @((New-Rec EXORoleGroup 'TenantAdmins_-115858315'))
        ($f | Where-Object Key -eq 'TenantAdmins_610116055').State | Should -Be 'Suppressed'
        ($f | Where-Object Key -eq 'TenantAdmins_-115858315').State | Should -Be 'Suppressed'
        ($f | Where-Object Key -like 'RIM-MailboxAdmins*').State | Should -Be 'Suppressed'
        ($f | Where-Object Key -eq 'Helpdesk_2026').State | Should -Be 'Open'
        ($f | Where-Object Key -eq 'Sales Admins').State | Should -Be 'Open'
    }

    It 'suppresses the policy tooling and the Entra Connect identities in their types only' {
        $f = Get-Finding -Source @(
            (New-Rec AADApplication 'M365DSC-Policy-contoso-Reader'), (New-Rec AADRoleAssignmentScheduleRequest 'M365DSC-Policy-contoso-Reader | Global Reader | /'),
            (New-Rec AADRoleAssignmentScheduleRequest 'Microsoft.Azure.SyncFabric | Directory Readers | /'), (New-Rec AADApplication 'ConnectSyncProvisioning_EC01_d906'),
            (New-Rec AADGroup 'M365DSC-Policy-Team'), (New-Rec AADApplication 'My Portal')) -Target @()
        @($f | Where-Object State -eq 'Suppressed').Count | Should -Be 4
        ($f | Where-Object Key -eq 'M365DSC-Policy-Team').State | Should -Be 'Open'
        ($f | Where-Object Key -eq 'My Portal').State | Should -Be 'Open'
    }

    It 'suppresses a tenant''s onmicrosoft.com domain, not a custom domain, and the Viva Engage groups' {
        $f = Get-Finding -Source @(
            (New-Rec AADDomain 'contoso.onmicrosoft.com'), (New-Rec EXOAcceptedDomain 'contoso.mail.onmicrosoft.com'), (New-Rec AADDomain 'contoso.com'),
            (New-Rec AADGroup 'Group for Answers in Viva Engage - DO NOT DELETE 1'), (New-Rec EXOGroupSettings 'Group for Answers in Viva Engage - DO NOT DELETE 1'),
            (New-Rec AADGroup 'Group for Sales')) -Target @()
        @($f | Where-Object State -eq 'Suppressed').Count | Should -Be 4
        ($f | Where-Object Key -eq 'contoso.com').State | Should -Be 'Open'
        ($f | Where-Object Key -eq 'Group for Sales').State | Should -Be 'Open'
    }

    It 'does nothing against the tenant the blueprint came from, or with -NoNoiseRules' {
        $source = @(New-Rec AADServicePrincipal 'My Apps' @{ AppId = 'My Apps' })
        (Get-Finding -Source $source -Target @() -TargetTenant 'preprod.onmicrosoft.com')[0].State | Should -Be 'Open'
        (Get-Finding -Source $source -Target @() -NoNoise)[0].State | Should -Be 'Open'
    }
}

Describe 'Get-PEGapCause' {
    It 'tells the causes of run 89 apart' -ForEach @(
        @{ Kind = 'Excluded'; Hint = 'mailbox-bound'; Count = 5; Id = 'ByDesign' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: export log incomplete (no completion mark before the next component started)'; Count = 0; Id = 'Empty' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: not in export log'; Count = 0; Id = 'Empty' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: export log incomplete (out-of-sequence instances)'; Count = 14; Id = 'NotRead' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: Access denied: Insufficient license to complete this operation. User workflows require an Entra ID Governance'; Count = 0; Id = 'NotLicensed' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: AADBNCN: The feature self service sign up is not enabled for the tenant ''x.onmicrosoft.com''.'; Count = 0; Id = 'NotLicensed' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: Forbidden: Authentication failed with status code 403 (Forbidden).'; Count = 0; Id = 'AccessDenied' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: accessDenied: Access is denied to the requested resource.'; Count = 0; Id = 'AccessDenied' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: Response status code does not indicate success: 401 (Unauthorized).'; Count = 0; Id = 'AccessDenied' }
        @{ Kind = 'NotChecked'; Hint = 'Not checked in the blueprint: The term ''Get-OfflineAddressBook'' is not recognized as a name of a cmdlet'; Count = 0; Id = 'DscError' }
        @{ Kind = 'NotAvailable'; Hint = 'There was an error retrieving values from the Get function in AADBNCAuthenticationMethodsPolicy.'; Count = 0; Id = 'DscError' }
    ) {
        (InModuleScope PolicyEngine -Parameters @{ K = $Kind; H = $Hint; C = $Count } { Get-PEGapCause -Kind $K -Hint $H -RecordCount $C }).Id | Should -Be $Id
    }
}
