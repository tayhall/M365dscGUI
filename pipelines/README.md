# Pipelines (Azure DevOps)

Headless: no GUI, no worker. They call the PolicyEngine module and Microsoft365DSC's own commands.

| Pipeline | Does |
| --- | --- |
| `Export-PreProd.yaml`, `Export-Dev.yaml` and, when Prod is set up, `Export-Prod.yaml` (generated from the `.yaml.template` files) | Imports the tenant's Reader certificate from Key Vault, runs `tools\Export-M365DscTenant.ps1`, publishes `PreProdExport` / `DevExport`. What to export is one picker when you run it: Full or a single workload (see Configuration). |
| `Compare-PreProd-to-Dev.yaml` | One Compare pipeline with a **From** and a **To** picker (Dev, PreProd, and Prod when it is set up; see "Compare" below). Finds the exports by the names of the export pipelines, runs `tools\Invoke-PEPipelineCompare.ps1 -SplitByType` (PreProd to Dev only), publishes `DriftReport` (`drift-report.html`, `drift.csv`, `drift.json`, `Manual.json`, and one configuration per resource type and phase in apply order: `NN-<Type>-<Phase>.ps1` (`NN-<Type>-<Phase>-<part>.ps1` when a type is over the 8 MB limit of one configuration) with `MOF\NN-<Type>-<Phase>`; `summary.json` `Sets[].Parts` lists them). Apply-Dev's `types` parameter (for example `AADGroup`) applies only those types. The artifact is published even when the compare step fails (with `compare-error.txt` saying why). A configuration that cannot be generated or compiled does not stop the run: it is listed in `summary.json` `Problems`, raised as a warning, and the run ends **Succeeded with issues**. |
| `Apply-Approved-Dev.yaml`, `Apply-Approved-PreProd.yaml`, `Apply-Approved-Prod.yaml` | One pipeline per target tenant (Prod only when it is set up), all generated from `Apply-Approved.yaml.template`. Each applies exactly the items of one approved list (`approvals/*.json`, from the drift report) to its tenant, and the list must be for it. Default mode `Test`; gated by the approval of that tenant's environment (`m365-dev`, `m365-preprod`, `m365-prod`). The tenant, pool, environment and service connection are literals in the file, not run-time parameters. See "Approved apply" below. |
| `Tenant-Changes.yaml` | What changed in ONE tenant between two of its own exports. See "Tenant changes" below. |
| `Bump-Dsc-Pin.yaml` | Changes the pinned Microsoft365DSC (and optionally Microsoft.Graph.Authentication) version in `src\PolicyEngine\Data\Versions.psd1` and opens a pull request. See "Bumping the DSC pins" below. |

Each export run names itself `<Tenant>-<Workload>-v<counter>`, for example `Dev-Full-v3` or `Dev-AAD-v1`, from the `name:` line of the pipeline (Full is every default workload of `Workloads.psd1`; otherwise the workload prefix). Azure DevOps counts each distinct name on its own, so every workload is a series with its own v1, v2, v3. Tenant-Changes compares a run with the one before it in its series, and Compare's Resources section shows the name in the run picker.

**Drift report (choose what to apply, in the browser).** The compare pipeline also publishes `drift-report.html` in the `DriftReport` artifact
(`tools\New-PEDriftReport.ps1`, built from the engine's own comparison, not a second one).
The generated configuration text (one `NN-<Type>-<Phase>.ps1` per resource type and phase) is in the `Configurations\` subfolder of the artifact, so `drift-report.html`, `summary.json`, `drift.csv` and `drift.json` are the files you see first. Nothing reads that folder: the approved apply builds its own configurations from `approved.json` and the exports.
1. Download the `DriftReport` artifact and open `drift-report.html` (a double click; it is one file, needs no server and makes no network calls).
   It has three screens, and the browser's back button works between them:
   - **Overview**: totals, then one row per workload (records in each export, how many are missing, different or only in the target, cannot be
     approved, not compared, and how many you have selected). Every number is a link into Review.
     **Identical** is split in two: *Identical (yours)* and *Built-in identical* (the role definitions, role settings and role policy rules every tenant has, `Data\DriftReportGroups.psd1`), so the few hundred resources you own are not lost among thousands of built-in ones. Both are in Total. PreProd and Dev are different tenants, so properties that belong to one tenant (a service principal's `ObjectID`, an application's `AppId`, the tenant's own domain name inside a value; `TenantBound` in `Data\IgnoredProperties.psd1`) are not differences: a resource that differs only in those counts as identical. The compare, the report and the approved apply are all told the source tenant's domain (from its `pipelines\config\<Tenant>.psd1`) so they agree on this; Tenant changes compares two exports of one tenant and still compares them.
   - **Review**: workload, then resource type, then item, each level collapsible and with its own totals ("master 100 / replica 98 / 5 drifted")
     and its own select box. Filters: workload, resource type, kind and a key search. Workloads start collapsed.
   - **One resource** (Details on an item): every property of both exports side by side, with a state per property (different, same, only in one
     side, ignored because the engine does not compare it). Only drifted resources are listed; matching ones are only counted.
2. Open a resource type (for example `AADGroup`) and tick the items to create, update or remove. The type checkbox ticks everything shown; the
   filters (Create / Update / Remove / Cannot be approved / Not compared, a type list and a key search) narrow what "Select all shown" ticks. On an
   Update, open "differences" and tick "Keep ... value" for a property you do not want changed. Removals are only selectable after ticking
   "Include removals". Items that cannot be approved (a key that matches more than one object, a type PreProd does not cover, anything the engine
   refuses) show the reason and have no checkbox. What the comparison did not look at (out of scope, not in the export, export log incomplete) is
   listed apart under "Not compared": it is information, not drift, and nothing there can be approved.
3. In the bar at the bottom, type your name in "Approved by" and optionally a "File name" (for example the change record or ticket number; default `approved`) and click **Download**. The button says why it is disabled until the list is valid. The page
   remembers your ticks if you reload it.
4. Commit `approved.json` to `approvals/` in the project folder (a pull request lets someone else review the list). It names items only, never
   values; the values always come from the PreProd export at apply time.
5. The approved-apply pipeline reads that list (plan `docs/superpowers/plans/2026-11-03-approved-apply-pipeline.md`; not built yet).

Outside the pipeline (for example two local exports) run `tools\New-PEDriftReport.ps1` yourself; `-SourceLabel`, `-TargetLabel` and `-Tenant` name the two
sides in the page and the list (the defaults are PreProd, Dev and `dev`). The report needs the two export run ids; the compare pipeline passes them.
A manual run of `Invoke-PipelineCompare.ps1` without numeric `-PreProdRun` / `-DevRun` skips the report and says so.

**Approved apply (`Apply-Approved-<Target>.yaml`): apply only what was approved.** One pipeline per target tenant (the tenant the list changes: Dev, PreProd or Prod); its service connection, agent pool and approval environment are written in at generation, and the list must name the same tenant or the run stops before anything is downloaded. Parameters: `approvalFile` (a path inside `approvals/`, starting at `approvals/` and not at the project folder; prefilled with `approvals/approved.json`, editable), `includeRemovals`, `maxAgeDays` (default 7). **One run, two stages.** Stage **Test** builds the MOFs and previews them with the LCM test, writes nothing, and puts the plan (for example `Create AADGroup 'Finance'`, grouped by action and type) on the run's Summary tab and in the `ApprovedPlan` artifact (`plan.md`, `plan.json`). Stage **Apply** then waits for the approval on the target's environment, so the approver reads the plan first (rejecting the approval applies nothing). It builds again and refuses to write anything unless the items to apply are exactly the ones in the approved `plan.json`. Steps:
1. **Before anything else**: the run must be on the default branch (setting `DefaultBranch`, default `main`) and the list must be inside
   `approvals/` and pass the strict format rules. It then downloads the two export runs the list names (by run id, from the pipelines whose
   numbers are in `ExportPreProdPipelineId` / `ExportDevPipelineId`) and asks Azure DevOps to keep them, so the same list can be applied again later
   (a warning, not a failure, if the build identity may not manage retention).
2. **The build** (`tools\Invoke-PEApprovedBuild.ps1`) stops before writing anything if an export is incomplete (a failed component, a Graph
   "reported N items but only M were returned" line, or no `export.log`), if an export is not the one the list names (SHA-256), if the Dev export is
   older than `maxAgeDays`, or if the list is for another tenant than `dev`. Then it compiles one MOF per resource type and phase for the approved
   items only, and prints the counts per type and action ("Create 10 AADGroup") before the approval and again at the end.
3. **The Test stage** tests every resource (the preview of what would change; the pipeline runs `tools\Invoke-PEDscResource.ps1` in PowerShell 7 with `Invoke-DscResource`: no LCM, no Windows PowerShell 5.1, no WinRM endpoint) and writes nothing to Dev. **The Apply stage** runs every
   test first, then applies the configurations in order (all Changes, then Removals only with `includeRemovals`), and carries on after a failed
   resource: it applies what it can and reports what is left. There is no rollback (DSC has none).
4. **Every approved item ends in exactly one outcome**, listed in `result.json` (artifact `ApprovedApplyReport`): `Applied`, `NoActionRequired`
   (Dev already had the approved outcome), `NotGenerated` (the engine refused it; the reason is given), `Failed` (DSC's error) or `Skipped` (Dev
   was not in the state the approval expected, or a Remove without `includeRemovals`). The run is green only when every item is `Applied` or
   `NoActionRequired`; otherwise it finishes **with issues** and lists what is left. Running the same list again only has the rest to do: the LCM test at run time
   finds what is already in the desired state (`NoActionRequired`), because the exported Dev the list was reviewed against does not know what a
   first run already did. An item is only `Applied` when the LCM reports its resource (`[Type]Name`) in the desired state; if it does not, the item
   is `Failed` with that reason, never silently green.
Settings: optionally `DefaultBranch` in `pipeline.settings.psd1`, and `DevBranch`, `PreProdBranch` and `ProdBranch` to give each `Apply-Approved-<Target>` its own branch (the one its list must be merged to and the run must be on; left out, `DefaultBranch`). No pipeline ids are needed: a first step finds the two export pipelines by the names in the settings
(`Resolve-ExportPipelineIds.ps1`, using the build service identity's View build definition permission). In Azure DevOps, a branch policy that requires a pull request review on `approvals/` is recommended: the pipeline checks the
branch and the folder, not who reviewed the change.


**The YAML stays thin.** Each pipeline is: install modules, one script step, publish. The logic and the checks live in the scripts, not in the YAML:
- `scripts\Install-PipelineDependencies.ps1`: the pinned Microsoft365DSC and every module its own dependency manifest requires (Az.*, Microsoft.Graph.Authentication
  and the rest, at the exact versions DSC names), saved to `C:\Program Files\WindowsPowerShell\Modules` and added to the machine `PSModulePath`. Only the DSC
  version is pinned in this repo; the others follow from it. Copies of those modules that the agent image already has, at other versions, are listed in the log
  (`note ...`) and not used.
- `scripts\Invoke-PipelineExport.ps1`, `Invoke-PipelineCompare.ps1`, `Invoke-PipelineApprovedApply.ps1`: the pipeline steps. Only Export (the Reader certificate) and Apply-Approved (the Writer certificate) read a certificate; Compare and Tenant changes read two export artifacts and write files. They read the config file,
  call `Connect-PipelineTenant.ps1` (certificate from Key Vault; the thumbprint is taken from the certificate) and remove the certificate again in a
  `finally`; a last `condition: always()` step in each pipeline removes it again even if the agent process was killed (timeout, hard cancel).
- `scripts\Get-PipelineConfig.ps1`: reads and validates `config\<Environment>.psd1`.
- Apply logs which compare run (and which PreProd and Dev export runs) it is applying, so an approver can see what they are approving. It stops,
  instead of applying nothing, when `workloads` does not match the compare run's layout (Combined or PerWorkload, from the report's `summary.json`) or
  names a workload with no folder. It also refuses a report with no valid certificate thumbprint, and checks that the Writer certificate is the one the
  MOFs were compiled with. A run with no drift ends with "Nothing to apply". In Apply mode a resource still not in the desired state fails the step and
  Removals do not follow; in Test mode differences are only reported.
- When you queue Apply by hand, Azure DevOps lets you pick which compare run to use (Resources); the default is the latest, so pick a PreProd-to-Dev run if a read-only Compare (any other pair) ran after it: Apply refuses a read-only run.

## Compare: pick the two tenants

`Compare-PreProd-to-Dev.yaml` (the file keeps its old name) has two pickers, **From** (the reference) and **To**, over Dev, PreProd and
Prod, a **workload** picker (Full or one workload, as in the export pipelines) and the optional `fromVersion` / `toVersion` (`latest`, the default, = the latest successful export of that series; Azure DevOps disables Run for an empty text parameter, so the fields are never empty; or a name such as `v9`). The workload picks the export series of both tenants (`Dev-AAD`, `PreProd-AAD`, ...), so the versions are that series' numbers; with one workload only that workload counts as complete, and PreProd to Dev builds the MOFs and the approvable report for that workload alone. The same tenant on both sides stops the run before anything is looked up;
for two exports of one tenant use Tenant changes. The exports are found by the names in the settings (`ExportPreProdPipeline`, `ExportDevPipeline`, `ExportProdPipeline`), no ids. Only the export pipelines of the tenants you pick have to exist: a missing pipeline of a tenant this run does not use only warns (Compare and Tenant changes). The Apply pipelines still need both PreProd and Dev.

Any pair works, in either direction (Prod to Dev, Prod to PreProd, PreProd to Dev, Dev to PreProd, ...). **To** is the tenant that is brought in line with **From**, so its
config file (`pipelines\config\<To>.psd1`) needs `WriterAppId` and its Key Vault holds the Writer certificate (`<ShortName>-Cert-Writer` or `WriterCertSecret`); the Compare step
runs on the To tenant's service connection. Every pair builds the MOF files and an approvable `drift-report.html` (tick items, download `approved.json`). `summary.json` names
`SourceTenant`, `TargetTenant` and the two export run ids. The approval gate for writing to a tenant is an Azure DevOps environment on its apply pipeline.

**From = Blueprint** compares the To tenant with `blueprint\Blueprint.json` of the repo instead of another tenant's export (no From export is looked up). The report and `summary.json` `Compliance` give how much of the Blueprint the tenant matches, the extras in security areas (`src\PolicyEngine\Data\BlueprintAreas.psd1`) and what could not be assessed; other extras are listed as information. Compare itself writes no configurations or MOF files; applying goes through the approved list, below. `drift.json` and `drift.csv` hold the raw findings, information extras included. Tenant values in the file (`{{Name}}`) come from the `Values` table of `pipelines\config\<To>.psd1`; save a first file with `tools\New-PEBlueprintFile.ps1` and change it by pull request. Write `Values` as ordinary addresses (`bg@contoso.onmicrosoft.com`); they are matched against the export's `$OrganizationName` form. When To is the tenant named by the `BlueprintSourceTenant` setting (default `Prod`), the report also has **Edit Blueprint**: tick what it holds, **Save Blueprint.json**, replace `blueprint\Blueprint.json` with it and raise a pull request.

**Applying from the Blueprint** works like any approved list: tick items in a Blueprint report, commit `approved.json` to `approvals\`, run `Apply-Approved-<To>`. The list pins the Blueprint file and the tenant's `Values`: if either changes before the run, compare and approve again. No source export is downloaded.

- Only drift can be applied: extras are removed only in security areas the Blueprint has items of (or types it says must be empty), never built-in roles, and never a type with an item whose name this tenant cannot fill in.
- **Lockout:** Conditional Access policies are applied as the Blueprint has them, with no check on who is excluded, so there are no gaps. Keep a break-glass exclusion with a member. If a policy does lock the admins out, set it to disabled in the Blueprint (pull request) and apply again: the pipeline signs in as an app, which user policies do not stop.
- **Recovery** if a tenant is locked out anyway: the Writer app signs in with its certificate, which user Conditional Access policies do not block, so the same DSC tooling can set the policy to `disabled`.

**Applying.** There is an `Apply-Approved-<Target>` pipeline for each of Dev, PreProd and Prod, and each applies a list to its own tenant. The list records the tenant it changes (`Tenant`) and the tenant of the reference export (`SourceTenant`; a list made before this had none and is read as PreProd's), so the right two exports are downloaded by run id (`<Tenant>Export`) and pinned by hash. The target's `pipelines\config\<Target>.psd1` needs `WriterAppId` and its Key Vault the Writer certificate; the settings can name `PreProdPool` / `ProdPool` and `PreProdEnvironment` / `ProdEnvironment` (defaults: `Pool`, `m365-preprod`, `m365-prod`). The older `Apply-Dev` (the MOF path) was retired: this is the only apply.

**Prod is optional.** Set `ProdServiceConnection` (and, if the pipeline is named differently, `ExportProdPipeline`, default `M365DSC - Export Prod tenant`) in `pipeline.settings.psd1`, fill in
`pipelines\config\Prod.psd1` (a Reader app, like PreProd), generate the YAML and create the `Export-Prod` pipeline. Without `ProdServiceConnection` there is no Prod anywhere: no `Export-Prod.yaml`, and Prod is not offered in the Compare
or Tenant-changes pickers.

## Tenant changes (`Tenant-Changes.yaml`): what changed in this tenant since the last export
Queue it by hand (nothing triggers it). Parameters: `tenant` (Dev or PreProd), `exportVersion` (default `latest`: the newest successful export of the chosen workload series, or a name such as `v9`) and `previousVersion` (default `previous`: the successful export just before it, or a name such as `v7`). The defaults are words, not empty, because Azure DevOps disables Run for an empty text parameter.
It compares the tenant's **previous** export (what it should look like) with its **latest** export (what it looks like), with the same comparison as the
compare pipeline, so the report shows only the tenant's own changes, not differences between tenants.
- **Which workload.** The `workload` picker (Full by default) chooses the series: `Dev-AAD-v4` is compared with `Dev-AAD-v3`, never with a Full export. Only that workload is compared, so
  components the run never exported are not reported as unchecked. Take each workload's exports in turn (Full, AAD, EXO, Intune, Teams, SC) and the latest of each series stays
  available for its own comparison for as long as Azure DevOps keeps the artifact.
- **Which exports.** Blank means the newest successful export that still has its artifact, and the successful one just before it. A failed or cancelled run in between is
  skipped. To look further back type a name such as `v7` (the counter in the run name `Dev-export-v7`; the export pipelines now name their runs this way, each tenant
  counting on its own) or, for an old run whose name has no counter, its numeric run id. "Previous" is looked up over the Azure DevOps API, not calculated as the number minus one, because the
  counter also counts failed runs. The run renames itself to what it compared (`Dev Full changes v8 to v9`) and says so first in the log.
- **Outputs** (artifact `TenantChanges`, one folder named for the tenant, for example `Dev\`):
  - `Report.html`: the drift report (its list cannot be applied by `Apply-Approved`, the tenant in it is `dev-changes`).
  - `summary.json`: the tenant, both export names and run ids, and the counts of both directions.
  - `Revert\`: previous = expected, the layout of a compare run (`Changes.ps1`, `Removals.ps1`, `Manual.json`, `drift.*`, `summary.json`). Not compiled: nothing in this pipeline reads a certificate.
  - `Promote\`: `Changes.ps1` / `Removals.ps1`, the other direction: the configuration that takes a tenant in the previous state to the latest. It is **not compiled**: a MOF holds the identity of the tenant it will be applied to.
  Changes and Removals stay separate so that removals (`Ensure = Absent`) are a deliberate second step.
- **Revert.** There is no pipeline that applies `Revert\` any more (`Apply-Dev` was retired). Take the change you want back from the report, or make a Compare run in the direction you want, approve the items and use `Apply-Approved`.
- **Nothing changed** is a green run that says `No changes`.
- **Refusals, each with its reason:** a name that does not exist, a run that did not succeed, a run of another pipeline, an export whose artifact retention deleted, an
  "after" that is not newer than the "before", no earlier successful export (take a fresh export first), an export made with another Microsoft365DSC version, and a run name with
  characters other than letters, digits, space, dot, hyphen and round brackets.
- **Prerequisite:** the project's build service identity needs **View builds** on the export pipelines (the same identity that creates the retention leases).
- **Setting up:** no pipeline ids are needed; the pipeline finds the two export pipelines by name at run time. Create the pipeline
  from `Tenant-Changes.yaml`, named as `TenantChangesPipeline` (default `M365DSC - Tenant changes`).
- **Prod** is not offered yet: it has no config file or export pipeline. Adding it is one more value of `tenant` and one more entry of the tenant map in `Tenant-Changes.yaml.template`.

## Security check (`Security-Check.yaml`, optional): gaps in the latest export
A read-only, Maester/Checkov-style report over one tenant's **latest export**. The rules are in the separate `dscthreat` project (Rego, run with OPA); this pipeline only finds the export and runs it. Set `DscThreatRepo` (the name of the ADO repository that holds dscthreat) in `pipeline.settings.psd1` and generate the YAML; without the setting the pipeline is not written. Queue it by hand: `tenant`, `workload` (the export series, Full by default), `failOn` (default **None**: it reports gaps and never fails the run for them; set a severity to make it a gate), `exportFileName` (default `export.json`) and an optional `exceptionsFile` inside the dscthreat repo.
- **Input.** The raw `export.json` in the export artifact: every record as DSC exported it, plus `Meta.ExportedTypes` (what the run read) and `NotChecked` (what it could not). A rule whose types were not all read is *not assessed*, never a pass. An export from before this file existed has no `Meta.ExportedTypes`; the run stops and says to re-export.
- **Output.** The `SecurityReport` artifact (`report.md`, `report.html`, `findings.json`, `junit.xml`), `report.md` on the build summary and every rule in the Tests tab.
- **No sign-in.** It reads artifacts only: no service connection, no Key Vault, no certificate. It checks out two repositories, this one into `s/self` (for the scripts) and dscthreat into `s/dscthreat`, which is the layout the generated YAML assumes. dscthreat is taken from its default branch, so merge the `feat/raw-export-input` work there before the first run.

## Bumping the DSC pins
`Bump-Dsc-Pin.yaml` (`pipelines\scripts\Update-DscPin.ps1`) moves the Microsoft365DSC version pinned in `src\PolicyEngine\Data\Versions.psd1`, the one file every pipeline,
tool and the module install from. It checks the versions, edits only the value on the pin line (comments, the other pin and the line endings stay),
creates the branch `dsc-pin/<version>`, commits, pushes, and opens a pull request into the default branch. It **never pushes to `main`** (or any
default branch) and never overrides a pin at run time: the change takes effect when somebody merges the pull request.

Parameters (queue it by hand, from the default branch):
- `version` (required): the Microsoft365DSC version, four numbers such as `2.26.1104.1`.

Nothing else is pinned: Microsoft.Graph.Authentication, the Az modules and the other dependencies are the versions the new DSC requires (its
`Dependencies\Manifest.psd1`), installed by the install step and loaded by that version.

What it refuses or does on its own: a version of the wrong shape or one the PowerShell Gallery does not have stops it before anything is changed; the
version already pinned is "nothing to do" (no branch, no pull request); a branch for that version that already exists is not duplicated (it prints
the open pull request's address instead); a lower version is allowed but the log, the title and the description say `DOWNGRADE`. The parameters travel to
the script as environment variables, never inside the command text.

**Permissions.** The project's build service identity (`<Project> Build Service (<Organization>)`) needs these on the repository: **Contribute**,
**Create branch** and **Contribute to pull requests**. The step uses `persistCredentials` for git and `System.AccessToken` for the REST call, so no
secret is stored. If a branch policy on the default branch needs reviewers, they are added to the pull request in the usual way. If the project uses "Limit job authorization scope" or "Protect access to repositories in YAML pipelines", the build identity (and the repository) may need access granted explicitly.
The pipeline refuses to run from any commit other than the tip of the default branch, so queue it from the default branch.

**After merging the pull request:**
- Take fresh exports: an export made with another pin is refused.
- Run the install step (`pipelines\scripts\Install-PipelineDependencies.ps1`) on the agents so they have the pinned module versions.
- See "When the Microsoft365DSC pin changes" in `docs\handover.md`.

## Configuration: two places
**1. Tenant config files, read at run time: `pipelines\config\Dev.psd1` and `PreProd.psd1`.** Fill in the tenant domain, Key Vault name,
the environment's short name and the Reader (and, for Dev, Writer) application (client) ids; Dev also has the Exchange organization name.
Commit them to your ADO repo: they hold identifiers only, never a secret. `scripts\Get-PipelineConfig.ps1` reads them as data, allows only
those keys, checks each value (GUID, domain, name) and refuses `CHANGE-ME`, so a typo or a pasted secret stops the run. Changing a value
needs no regenerating: edit the file and run the pipeline.
Certificates are read from Key Vault (secret names can be set with `ReaderCertSecret` / `WriterCertSecret` in the config file): the secret `<ShortName>-Cert-Reader` (and `<ShortName>-Cert-Writer` for Dev) holds the certificate as a
base64 PFX without a password, read with `Get-AzKeyVaultSecret`. The thumbprint is taken from the certificate itself and is not stored.

**2. Settings for the YAML itself (once, then whenever a template or a setting changes).** Azure DevOps needs the agent pool, the service connections,
the environment and the pipeline names before any script runs, so those are tokens (`__POOL__` and so on) in the **`*.yaml.template`** files.
The templates are not YAML as far as Azure DevOps is concerned, so they never show up when you pick an existing pipeline file; only the generated
`*.yaml` do.
1. (Microsoft-hosted agents instead of your own: set `VmImage = 'windows-latest'` and leave out `Pool`, `PreProdPool` and `ProdPool`; every pipeline then uses `pool: vmImage:`. Mind the job time limit of hosted agents.)
1. Copy `pipelines\pipeline.settings.example.psd1` to `pipelines\pipeline.settings.psd1` (git-ignored) and fill in the pool (and optionally `PreProdPool` and `ProdPool`, which default to `Pool`; the export pipelines use their own tenant's pool, Compare and Tenant changes the pool of the To tenant or the tenant) and one service connection per tenant (`DevServiceConnection`, used by Export Dev, Compare and Apply, and `PreProdServiceConnection`, used by Export PreProd). An old single `ServiceConnection` line still works as the default for both.
2. Run `pwsh -NoProfile -File pipelines\scripts\New-PipelineYaml.ps1`. It writes `Export-Dev.yaml`, `Export-PreProd.yaml` (and `Export-Prod.yaml` when Prod is set up), `Compare-PreProd-to-Dev.yaml`,
   `Tenant-Changes.yaml` and `Apply-Approved-Dev.yaml` / `-PreProd.yaml` / `-Prod.yaml` (one per target, Prod only when set up) next to the templates, each with a header line saying it is generated. It stops on a missing value, an example value left in,
   or a token it does not know, and it never deletes anything. Old tenant keys in the settings file are ignored with a warning.
3. Create the four pipelines in Azure DevOps from those `*.yaml` files, named as in the settings file (the `resources:` blocks look them up by name),
   and create the `m365-dev` environment with an approval check.

**Workload picker.** The export pipelines, Tenant-Changes and Compare have one picker: `Full` (every workload whose `Default` is true in `src\PolicyEngine\Data\Workloads.psd1`, which leaves out Security and Compliance) or one workload by prefix (AAD, Intune, EXO, Teams, SC). The values are generated from that list by `New-PipelineYaml.ps1`; the choice reaches the script as the `PE_WORKLOAD` environment variable, never spliced into the script text, and `Resolve-WorkloadChoice.ps1` turns it into the list the export takes. Compare has no checkboxes any more: the picker alone decides which workloads count as complete (Full: every default workload; one workload: just that one). After a change to the workload list, run the generator again and commit the regenerated `*.yaml`.

## Where the project sits in the ADO repo
The project can live in a folder of a repo that holds other things (for example `M365dscGUI\`, with `pipelines\`, `src\`, `tools\` and the rest
beneath it). Nothing else in the repo is touched or read.
- **Do the setup inside the ADO repo.** Copy the project in (the `.template` files and `pipeline.settings.example.psd1` come with it, your own settings file
  does not), make `pipeline.settings.psd1` there, run the generator there, and commit the generated `*.yaml` together with the `config\` files.
- **`.gitignore`:** copy it into `M365dscGUI\` (it applies to that folder only). It keeps `pipelines\pipeline.settings.psd1` and `data\` out of the repo and
  also ignores the generated `pipelines\*.yaml`, which is right for the GitHub repo but not for ADO: **delete the `pipelines/*.yaml` line** (it has a
  comment above it) in the ADO copy so the generated files are committed. Do not commit the settings file.
- **`RepoFolder`** in `pipeline.settings.psd1` (default `M365dscGUI`; use forward slashes for a deeper folder, `.` for the repo root) is put in front of
  every script path in the YAML: `$(Build.SourcesDirectory)/M365dscGUI/pipelines/scripts/...`. Change it and generate again if you use another folder name.
- **The scripts need no setting.** They find `src\`, `tools\` and `config\` relative to their own location, so they work from any folder.
- **Creating each pipeline in ADO:** choose the existing YAML file at `M365dscGUI/pipelines/<name>.yaml`. The pipeline's own YAML path is the only other
  place the folder name appears.
- The checkout is the whole repo, so a large legacy repo is cloned each run; shallow fetching is available if that is slow.

## Agent needs
Windows, PowerShell 7.6+, local administrator (Program Files and the machine certificate store), internet access to the PowerShell Gallery.

## How the compare works
The PreProd export becomes a blueprint and the Dev export an uploaded snapshot, in a throwaway data folder, so the existing
`Compare-PEState` and `New-PEOfflineConfig` do the comparison and generation. Rules that come with that: Missing and Changed items
are written to `Changes`, only target-only items of a type PreProd has records of go to `Removals`, anything DSC cannot create or
remove goes to `Manual.json`, tenant-bound ids and each tenant's own domain name are not reported as drift.
