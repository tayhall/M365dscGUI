# Copy to pipeline.settings.psd1 (git-ignored) and fill in. Then run:
#   pwsh -NoProfile -File pipelines\scripts\New-PipelineYaml.ps1
# Only what Azure DevOps must know before any script runs is here: the agent pool, the service connections, the environment and the
# pipeline names. The tenant identifiers (domain, Key Vault, short name, app ids) are in pipelines\config\Dev.psd1 and PreProd.psd1,
# which the pipelines read at run time. Every value that still says CHANGE-ME is refused by the script.
@{
    # Required
    Pool                     = 'CHANGE-ME agent pool'              # Windows, pwsh 7.6+, local admin
    # Or, instead of Pool: a Microsoft-hosted image (no agent of your own). Remove the Pool line and use  VmImage = 'windows-latest'.
    # Hosted agents limit a job's time (60 minutes on the free tier of a private project, 6 hours with paid parallel jobs) and may carry an older pwsh than 7.6.
    # Optional: a pool of its own for PreProd and for Prod (left out, Pool is used): PreProdPool = 'name', ProdPool = 'name'
    # One service connection per tenant, each able to read the secrets in that tenant's Key Vault.
    DevServiceConnection     = 'CHANGE-ME dev service connection'      # Export Dev, Compare (Dev's certificate thumbprint) and Apply
    PreProdServiceConnection = 'CHANGE-ME preprod service connection'  # Export PreProd

    # Optional (these are the defaults). The pipeline names must match the names you give the pipelines in Azure DevOps.
    RepoFolder            = 'M365dscGUI'                    # folder of this project inside the ADO repo ('.' if it is at the repo root)
    DevEnvironment        = 'm365-dev'                      # ADO environment with an approval check
    # PreProdEnvironment  = 'm365-preprod'                  # the approval environment of the PreProd / Prod target of the approved apply
    # ProdEnvironment     = 'm365-prod'
    ExportPreProdPipeline = 'M365DSC - Export PreProd tenant'
    ExportDevPipeline     = 'M365DSC - Export Dev tenant'
    ComparePipeline       = 'M365DSC - Compare PreProd to Dev and build MOFs'

    # The branch the approved lists must be merged to (default main). No pipeline ids are needed: the pipelines find the two export
    # pipelines by the names above at run time.
    # Optional: pin the Azure PowerShell (Az) version the AzurePowerShell task uses, for example '15.2.0' (the Az module set, as in the folder
    # name az_15.2.0 in a working run's log). Left out, the task uses the newest on the agent, which can differ between agents.
    # AzurePowerShellVersion = '15.2.0'
    DefaultBranch           = 'main'
    # Optional: a branch of its own for each approved apply (Apply-Approved-<Target>.yaml), where its list must be merged and from where it
    # must be run. Left out, DefaultBranch. The exports and the pin bump always use DefaultBranch.
    # DevBranch     = 'develop'
    # PreProdBranch = 'preprod'
    # ProdBranch    = 'main'
    # Optional: the Azure DevOps repository that holds dscthreat (a read-only security check of the latest export). Setting it writes
    # Security-Check.yaml, which needs no service connection. Left out, that pipeline is not generated.
    # DscThreatRepo = 'dscthreat'
    # The tenant the Blueprint is taken from (Dev, PreProd or Prod): its Blueprint comparison can save a new Blueprint.json. Left out: Prod.
    # BlueprintSourceTenant = 'Prod'
}
