@{
    # The drift report counts identical resources in two groups, so the ones that are yours are not lost among the ones every tenant has.
    # BuiltIn: resource types Microsoft supplies in every tenant and a tenant does not set: the directory role definitions. They are compared
    # like everything else; only the report sorts them apart. A record of AADRoleDefinition that says IsBuiltIn = False is a custom role and
    # counts as yours. The settings of each role (AADRoleSetting: activation length, MFA, approval) and the rules of its management policy
    # (AADRoleManagementPolicyRule) are NOT here: a tenant configures them, so an identical one is a policy that matches, not a default.
    BuiltInTypes = @(
        'AADRoleDefinition'
    )
}
