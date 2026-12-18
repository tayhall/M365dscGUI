@{
    # The drift report counts identical resources in two groups, so the ones that are yours are not lost among the ones every tenant has.
    # BuiltIn: resource types Microsoft supplies in every tenant for each directory role: the role definitions, the settings of each role and
    # the rules of each role's management policy (17 per role). They are compared like everything else; only the report sorts them apart.
    # A record of AADRoleDefinition that says IsBuiltIn = False is a custom role and counts as yours.
    BuiltInTypes = @(
        'AADRoleDefinition'
        'AADRoleSetting'
        'AADRoleManagementPolicyRule'
    )
}
