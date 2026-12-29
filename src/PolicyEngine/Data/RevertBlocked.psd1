@{
    # Resource types a Revert (create, update or remove) is refused for, with the reason. The type is still exported, checked and compared,
    # and Promote and Exclude still work: only applying it to a tenant is blocked. No type is blocked today (Security and Compliance was,
    # until an apply worked on 2026-12-29). Each rule is @{ Pattern = '<regex on the resource type name>'; Reason = '...'; Issue = '...' }.
    Rules = @()
}
