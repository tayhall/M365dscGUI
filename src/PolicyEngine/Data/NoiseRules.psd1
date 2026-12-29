@{
    # Differences between two TENANTS that are not drift: objects every tenant has its own version of. They apply only when the
    # blueprint and the target are different tenants (Compare-PEState, cross-tenant). A matching finding (Missing, Changed or TargetOnly)
    # keeps all its data and gets State 'Suppressed', RuleId and Reason: it is listed in the drift report, never counted as drift and
    # never put into an approved list. Rules match a type and a key pattern (or a named test), not single object names.
    # Docs: docs\design-noise-and-coverage.md.
    #
    #   Id        short name, shown in the report
    #   Types     resource types the rule applies to
    #   KeyRegex  matched (case-insensitive) against the finding's key; omitted = every key of the types
    #   Test      a named test instead of / besides KeyRegex: NotOwnedApp = a service principal whose application has no app registration
    #             (AADApplication) in the export of the tenant that holds it, so it is a gallery or Microsoft application
    #   Reason    one line for the report
    Rules = @(
        @{
            Id = 'not-tenant-owned-app'
            Types = @('AADServicePrincipal')
            Test = 'NotOwnedApp'
            Reason = 'Enterprise application of another publisher (Microsoft or a gallery app): the tenant has no app registration for it, so it comes from use, not from tenant configuration'
        }
        @{
            Id = 'generated-name-role-group'
            Types = @('EXORoleGroup')
            KeyRegex = '^(?:[A-Za-z]+_-?\d{8,}|RIM-MailboxAdmins[0-9a-f]{32})$'
            Reason = 'Built-in Exchange role group: its name carries a suffix generated for each tenant'
        }
        @{
            Id = 'policy-tooling'
            Types = @('AADApplication', 'AADServicePrincipal', 'AADRoleAssignmentScheduleRequest')
            KeyRegex = '^M365DSC-Policy-'
            Reason = 'The policy engine''s own Reader or Writer app of a tenant (each tenant has its own)'
        }
        @{
            Id = 'entra-connect'
            Types = @('AADApplication', 'AADServicePrincipal', 'AADRoleAssignmentScheduleRequest')
            KeyRegex = '^(?:ConnectSyncProvisioning_|Microsoft\.Azure\.SyncFabric)'
            Reason = 'Created by Microsoft Entra Connect sync for this tenant'
        }
        @{
            Id = 'tenant-mail-domain'
            Types = @('AADDomain', 'EXOAcceptedDomain', 'EXODnssecForVerifiedDomain')
            KeyRegex = '\.onmicrosoft\.com$'
            Reason = 'The tenant''s own onmicrosoft.com domain, different in every tenant'
        }
        @{
            Id = 'viva-engage-groups'
            Types = @('AADGroup', 'EXOGroupSettings')
            KeyRegex = '^Group for Answers in Viva Engage'
            Reason = 'Viva Engage system group: the name ends in an id that is different in every tenant'
        }
        @{
            Id = 'flickering-role-definition'
            Types = @('AADRoleDefinition')
            KeyRegex = '^Resource Policy Administrator$'
            Reason = 'It comes and goes between exports: shown in one and missing from the next'
        }
    )
}
