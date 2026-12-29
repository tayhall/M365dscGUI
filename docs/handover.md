# Handover

What this project is now: a thin policy layer over Microsoft365DSC that runs in Azure DevOps. Tenants are exported by pipeline, compared by pipeline,
the drift report (`drift-report.html`) is where items are picked into an approved list (`approvals/*.json`), and the Apply pipeline tests and then applies
exactly that list after an approval. See `docs/overview.md` for the folder map and `pipelines/README.md` for the pipelines.

On 2026-12-18 the local web GUI, the laptop engine (check, rectify, apply, scopes, schedules, standards import) and the blueprint editing commands were removed
(the old text of this file is in git history: tag `pre-strip-2026-12-18`). The sections below are what still holds.
The next piece of work is the blueprint: a committed file of selected export items (chosen in the drift report, by item or by name pattern such as
`AADGroup` `GRP-Global*`), compared with other tenants. It replaces the old blueprint/tenant store (`Blueprint.ps1`, `Store.ps1`, `Tenants.ps1`).

Run the tests: `pwsh -NoProfile -File tools/Invoke-PETests.ps1 -Fast` (about 8 minutes; without `-Fast` the slow tests that parse full DSC configs run too). All tests are offline.
Known failing tests on 2026-12-18 (before and after the strip): the eight `New-PERectifyPlan.PossibleRename` tests and two `New-PipelineYaml.ps1 per-tenant pools` tests.

## Conventions

- PowerShell 7.6+, LF line endings (`.gitattributes`), no C#. Function bodies use Allman braces, 4-space indent. Pester blocks keep the opening brace on the same line.
- Public commands live in `src/PolicyEngine/Public/*.ps1` and every top-level function there is exported. Everything in `Private/` is tested with `InModuleScope PolicyEngine`.
- Import Microsoft365DSC with an explicit version. The versions are pinned in `src/PolicyEngine/Data/Versions.psd1`.
- Secrets, certificates, exports and tenant data never go in the repo. `~\.m365dsc-policy\` holds the Reader and Writer app JSON files; the private keys are in `Cert:\CurrentUser\My`. `data\` is git-ignored.
- Checks, scans and delta exports use the Reader app only. The Writer app is for apply only.

## Decisions that differ from or extend the plan

- **Keys.** `KeyMap.psd1` has overrides, composite keys (parts joined with ` | `, separators escaped inside a part) and a `Singletons` list. No record is unkeyed on the test tenant.
- **Comparison.** Pure PowerShell. Strings compare case-sensitively; keys match case-insensitively; arrays compare as sets (so two elements differing only in an ignored nested member read equal).
- **Finding kinds:** Missing, Changed, TargetOnly, Ambiguous, NotChecked, NotAvailable, Unkeyed, Unreadable, Excluded. (`PossibleRename` is no longer produced; checks stored before 2026-12-02 can still hold it and it is still never applied automatically.)
- **No rename detection (removed 2026-12-02).** The key (for most types the display name) is the identity, so a renamed item is one Missing and one TargetOnly finding, both with no hint and both approvable. The old check compared every Missing with every TargetOnly record of a type and, above 20,000 pairs (for example 6,000 groups only in Prod against a few only in Dev), was skipped with the hint "Rename check skipped: too many candidates", which made every such item "Cannot be approved". `Compare-PEState -RenameThreshold` is gone with it.
- **Excluded types** (`Data/ExcludedTypes.psd1`): user and mailbox-bound types (design: users out of scope), and the built-in role entries of Exchange; entries of custom roles stay compared. Admin-role types are compared on purpose (a new admin must stay visible); the reasons are in `docs/key-coverage.md`. `Compare-PEState -IncludeTypes` overrides the exclusion for one call.
- **Nested ignores** (`Data/IgnoredProperties.psd1`): dotted paths such as `ScheduleInfo.startDateTime`, applied only when the value is at or before the record's export time (DSC does the same). Arrays keep their length.
- **Unmanaged** applies to TargetOnly findings only. **Decisions** are stored in `decisions.json`; `Get-PEDecision` returns normal output, so callers wrap it in `@()`.
- **Blueprints** are immutable versions with a change record each, written crash-safely under a per-blueprint lock. Accepting a blueprint change takes records from the fresh master state only.
- **Export log.** `Invoke-PELoggedCommand` flattens control characters; the parser (`Private/ExportLog.ps1`) gives each exported type Ok, Failed or Incomplete. Failed and Incomplete become NotChecked, never Missing. Several types stay Incomplete on purpose (they print nothing on zero objects, or DSC prints their mark too early); see the D1 section of `docs/acceptance-v1.md`.
- **Apply.** The Apply pipeline compiles one MOF per resource type and phase for exactly the approved items, then `tools/Invoke-PEDscResource.ps1` runs them in PowerShell 7 with `Invoke-DscResource` (no LCM, no Windows PowerShell 5.1, no WinRM): Test per resource in the Test stage, then Set and Test again in the Apply stage after the environment approval. The Apply stage refuses to write unless its items equal the Test stage's `plan.json`. A configuration that is not fully done is applied again (up to 3 passes, 45 s apart, only what is left; it stops early when a pass changes nothing), and the Summary tab gets a finished result report either way. The executor also tries a failed Set twice.
- **Status.** Records of NotChecked and Excluded types never count as aligned.

## Connecting a tenant, and what DSC's own app command can and cannot do

Decision: lean on DSC. `tools\New-PETenantApps.ps1` creates the Reader and Writer apps with a device-code sign-in, using DSC's own permission lists (`Get-M365DSCCompiledPermissionList`) and `Update-M365DSCAzureAdApplication` where it can do the job, and covers the steps DSC's command does not do (admin consent, directory roles).

Limits found in `Update-M365DSCAzureAdApplication` (2.26.1015.1), which is why the automatic route is our own code (decision: use DSC where it makes sense, build where it does not):
1. It signs in with a username and password, an existing app or a managed identity. No interactive, device-code or MFA sign-in, so it cannot start on a tenant that has no app.
2. Admin consent only works with `-Credential` (it calls an internal Azure portal endpoint), not with app authentication.
3. It does not create the service principal and does not assign directory roles (Global Reader, and so on); it prints a note to do that by hand.
4. It returns nothing (host output only), and its API-name lookup (`Get-M365DSCApiServicePrincipal`) is internal to a nested module, so it cannot be called.

**The automatic route** is `tools\New-PETenantApps.ps1` (it replaces `New-M365DscAppRegistration.ps1` and `Set-M365DscAppRoles.ps1`, which are gone) and the **Connect a tenant > Create the apps for me** tab of the GUI. From DSC it takes the resource list (`Get-M365DSCAllResources`) and the permission lists (`Get-M365DSCCompiledPermissionList`, exactly as given, no narrowing). The administrator signs in with a device code (MFA works) and, with that token, the script creates the app and certificate, the service principal, the admin consent and the directory roles, then `Connect-PETenant` proves the Reader can sign in and registers the tenant. Reader gets Global Reader; the Writer gets no directory role unless the form asks for Exchange Administrator and Teams Administrator (narrower than the Global Administrator the old script used). The worker runs it in a child process and shows the sign-in code in the job (Activity and the Tenants page) while it waits; a 20 minute limit applies. It needs an administrator who can consent. **Found on the first real try:** the Graph PowerShell SDK's own device sign-in (`Connect-MgGraph -UseDeviceAuthentication`, SDK 2.41) printed a second code after the administrator had signed in with the first and gave up after 120 seconds, and Microsoft's current device address is `https://login.microsoft.com/device` (not `.../devicelogin`). The device flow is therefore ours (`tools\PEDeviceLogin.ps1`, about 30 lines against Microsoft's `devicecode` and `token` endpoints, client `14d82eec-...` = Microsoft Graph Command Line Tools, 15 minutes to use the code) and `Connect-MgGraph -AccessToken` is given the token; the sign-in is also done first so the code appears within seconds. The sign-in was verified live against a second tenant (token for the right tenant and administrator with the four scopes needed); the app creation itself has not been run there yet. Test by running `pwsh -NoProfile -File tools\New-PETenantApps.ps1 -Slug <name> -TenantId <domain>` or from the GUI, then a check for that tenant.

**Safety of the automatic route (from two security reviews).** Only an application this tool recorded creating is ever reused: its object id is written to `~\.m365dsc-policy\created-apps-<slug>.json` the moment it is created, and an application that merely has the same name is refused (anyone who can register an application could have pre-created it and would otherwise receive consent and directory roles). Neither a certificate identifier (the caller who adds a key picks it) nor the name is trusted. A recorded application is also refused if it has gained a client secret, has other than exactly one key, has a federated credential or has an owner other than the signing-in administrator (`Test-PEAppOwnership`); an existing service principal of a reused application is refused if it has credentials or foreign owners (`Test-PEServicePrincipalOwnership`). The Reader gets DSC's read list, narrowed by `Convert-PEPermissionToRead` (reversal of the earlier "exactly DSC's list" decision, after seeing 56 of 81 were ReadWrite because DSC's own per-resource Read lists name them): ReadWrite becomes Read where Graph offers a Read permission (47 of 56); the other nine (Application.ReadWrite.OwnedBy, several Policy.ReadWrite.*, two Verifiable Credentials) stay, and the script and job result list them. The Writer keeps DSC's update list as is.

SharePoint is deliberately not in the app permissions (DSC lists the same write-capable set for reading it; decided to skip).

## When the Microsoft365DSC pin changes


### Moving to 2.26.1104.1 (2026-11-10)

- **Why.** Issue 7563 (SC resources fail through the LCM) was closed by PR 7571 and released in 2.26.1028.1 (its release note: `M365DSC.Mgx` updated to 2.1.10, "FIXES #7563"). Issue 7581, still open, says SC exports break when workloads share a process; the engine already avoids that by exporting `OwnProcess` workloads separately. 2.26.1104.1 is the latest release. The pin moved from 2.26.1021.1 in `Data\Versions.psd1`; tests and fixtures follow it. Text that records what 2.26.1021.1 did (`tests\ExportLog.Tests.ps1`, the header of `tests\fixtures\export-log-filtered-single.txt`) is history and stays.
- **What the release notes of 2.26.1028.1 and 2.26.1104.1 change in data this engine reads or keys** (from `gh release view`; only what touches exported values, keys, compare, export or the commands we call). No rename, removal or key change of a property was found in either release. Exported values that can differ from a 1021.1 read, and so show as Changed or Missing in the first check after the move:
  - `AADDomain`: `SupportedServices` was missing from the current values and is now read (#7570).
  - `EXOOrganizationConfig`: the export now retrieves the EWS operation access policy; `EwsAllowedAppIDs` used to export as an empty list.
  - `SPOAccessControlSettings`: `EnableRestrictedAccessControl` was read from the wrong tenant property and was left out of the export; it is now read.
  - `TeamsUpdateManagementPolicy`: `UpdateTimeOfDay` no longer reports drift on every run unless written as `h:mm tt` (#7565).
  - `AADServicePrincipal`: more claims transformation types and properties (`input2`, `output`, `separator`, `type`, `value`, `value2`, `index`, `length`; `trimTransformation` in 1104.1) (#7561, #7578).
  - Compare and export behaviour: members are resolved case-insensitively (`M365DSCResourceBase`); in 1104.1 empty collections are treated as unset on properties with `ValidateNotNullOrEmpty` and a `ScalarAsArray` compare rule and `ReportPostProcessing` were added (a possible change in what a delta report calls drift); exports and `Split-M365DSCConfiguration` files are now written as UTF-8 with a byte order mark (#7562; the export reader copes, covered by the test "reads the same records from a BOM copy as from a BOM-less copy" in `tests\Parse.Tests.ps1`); `DependsOn` lines no longer land inside multiline strings; `-WithStatistics` now also returns failed resources with their messages.
  - `Get-M365DSCCompiledPermissionList` (1104.1) used to return the application update permissions and roles whatever `PermissionType` and `AccessType` were given (#7589); it now honours them, so the permission lists we derive from it may be smaller than before.
  - Export fixes that only turn a failing export into a working one: `EXOCalendarProcessing` (#7590), `EXODynamicDistributionGroup` (#7586), `IntuneAppConfigurationDevicePolicy` (#7582), `TeamsOnlineVoicemailUserSettings` (#7591). Types that were reported as not exported before may now appear.
  - SC, the LCM: nothing beyond the `M365DSC.Mgx` update above. Nothing was found about key, `ResourcePermissions.json` or `SchemaDefinition.json` format changes.
- **Follow-up steps, not done by this change:**
  1. Copy the module and its dependencies into `C:\Program Files\WindowsPowerShell\Modules` for the LCM (`pipelines\scripts\Install-PipelineDependencies.ps1` does it on an agent). Install for pwsh first (`tools\Install-M365DscDependencies.ps1`; its default version follows the pin in `Data\Versions.psd1`, and it stops with a clear message if that file or its `Microsoft365DSC` entry is missing; `-ModuleVersion` overrides).
  2. Take fresh exports: an export made with another pin is refused.
  3. Re-baseline with `-AcceptModuleChange` (see above), review the drift the list above predicts, Promote what is expected, then `Set-PEBlueprintModule`.
  4. **Pending experiment:** SC through the LCM. Only if it works: remove the `^SC` rule in `Data\RevertBlocked.psd1` and add SC to the export and compare defaults.

### Snapshots, baselines and restore (2026-10-27)

- **Words:** snapshot (a stored reading, `Kind = 'Full'`), refresh (partial re-read, `PatchedFrom`), compare (snapshot against a blueprint). See `docs\overview.md`, "Words used in the GUI".
- **After a Promote** only the promoted items are compared with the new blueprint version again, with no tenant read (`Update-PECheckForItems`, a new check with `Meta.PatchedFrom`).
- **`New-PETenantBaseline`** (checkbox "use as blueprint" on New snapshot of a replica): the replica's own blueprint gets a new version matching its latest snapshot, built from `Get-PEBlueprintChange` and `Approve-PEBlueprintChange`. A baseline snapshot reads every default workload, not only the blueprint's types, so types new in DSC are included. Left out: items marked Unmanaged for the tenant, renames and duplicate keys (need a decision), types the snapshot could not read. The master tenant has no checkbox.
- **`Restore-PEBlueprintVersion`** (the Restore buttons on the master blueprint's versions): a new version that is a copy of an older one, or of one item of it; history is kept (`changes\vNNNN.json` has `RestoredFrom`). Tenant blueprints have a page (tabs, versions, compare) but no Restore button yet: the request does not name a blueprint.
- **Not done:** the engine command names still say check (`Invoke-PEFullCheck`, `Invoke-PEScopeCheck`); only the GUI words changed.
- **New resources.** A resource added by the new module is a scope and can be added with `Add-PEBlueprintType` straight away. Its key now comes from the DSC schema: when there is no override in `KeyMap.psd1` and none of DisplayName, Name or Identity is present, the key is the resource's own `[Key]` properties (sorted, joined with ` | `; never `Id`, which is the tenant's GUID and is stripped). Types that already have a key keep it. Of the 541 resources in 2.26.1015.1: 348 have a DisplayName, Name or Identity key, 79 are singletons, 35 have an override, and 79 declare other or composite keys (for example `AADGroup` declares DisplayName + MailNickname, and we key on DisplayName alone, so duplicate names read as Ambiguous). Still manual: noise rules for new volatile properties, and Revert for Id-keyed types.
## Tenant changes pipeline (2026-11-12)

What it is: `pipelines/Tenant-Changes.yaml.template`, the report, revert and promote configurations of one tenant's own changes between two of its exports; how to use it is in `pipelines/README.md`.
Design: `docs/superpowers/specs/2026-11-12-tenant-changes-pipeline-design.md`; plan: `docs/superpowers/plans/2026-11-12-tenant-changes-pipeline.md`.
Deliberate gaps and things to know:
- The promote configuration (`<Tenant>Changes.ps1`) is not compiled to MOF: a MOF holds the destination tenant's identity. The later promote pipeline compiles it for PreProd or Prod.
- Object ids that differ between tenants (a policy assigned to a group id) are not translated when a change is promoted; what the engine cannot generate is in `Manual.json`.
- Prod is not offered: no config file and no export pipeline yet. Dev and PreProd only; a tenant with no Writer app (PreProd) gets the report and configuration text, no MOFs.
- Old export runs have no `vN` in their name; they can be used by run id. The first run after a DSC pin change has no usable previous export and says so.
- The compare treats the two exports as the same tenant: the tenant's own domain is not drift (harmless when both sides share it). Offline tests prove identical exports, exports differing only in order, comments and blank lines, and exports differing by one group give nothing, nothing and exactly that group.
- **Not verified (needs Azure DevOps):** the YAML run, the REST calls against a real organization (the fake in `tests\ResolveTenantExports.Tests.ps1` stands in), the `DownloadPipelineArtifact@2` with a runtime `definition`/`pipelineId`, the build identity's View builds permission, `##vso[build.updatebuildnumber]` and the compile-time `${{ if }}` choice of service connection. The live acceptance (export, create one group, export, expect only the group) is the last task of the plan.
- The whole fast test suite has 6 failures that also fail on `main` (`GuiStandardRequest`: the standards fixtures need Microsoft365DSC 1.24.717.1, not installed on this machine).

### Per-workload series and the live acceptance (2026-11-13)

- **Series.** The export pipelines have one `workload` picker (Full, or one of AAD, Intune, EXO, Teams, SC) instead of one checkbox per workload; the run is named `<Tenant>-<Workload>-v<counter>` (for example `Dev-AAD-v5`), and ADO counts each distinct name on its own. Tenant-Changes has the same picker and compares the newest successful run of that workload with the successful one before it, only that workload (`Resolve-WorkloadChoice.ps1`, `Resolve-TenantExports.ps1 -Workload`). A run of another workload is refused by run id; an old run with no series name (`M365DSC - Export Dev tenant`, `Dev-export-vN`) can still be used by run id. The compare pipeline keeps its checkboxes. The checkbox work of `feat/workload-checkboxes` was merged into this branch; its run rename (`Dev FULL AAD+...`) is gone because the resolver needs the `vN` name.
- **Live result (Dev, Entra ID).** Two exports of the unchanged tenant gave nothing but the `not compared` list and, once, three `AADRoleDefinition` entries; Intune gave `No changes`. After one group was created in Dev, the next Entra export compared with the one before it gave exactly one change, `AADGroup: PE tenant-changes test group`: `DevChanges.ps1` creates it, `Revert\Removals.ps1` removes it, `RevertDevRemovals.mof` is compiled. The group (id 58d2a2e0-0371-480b-94f3-4e1be752e8f3) is still in Dev as the test object for the revert.
- **Fixed from the live run (our tooling).** Items an export could not read (403, incomplete log) and out-of-scope items (`NotChecked`, `Excluded`) were counted as changes. They are now counted apart as `NotCompared` in `summary.json` and in the log; a run with no changes raises no warning.
- **Open, not ours.** Microsoft's role list returns three Azure roles (Resource Policy Administrator, Evaluator, Reader) on some exports and not on others, so their `AADRoleDefinition` and 17 policy rules each (51 `AADRoleManagementPolicyRule`) come and go (seen in 2 of 4 Entra pairs). Left visible; decision pending whether a narrow noise rule for those three roles is wanted (earlier decision: Microsoft-owned objects stay visible as drift).
- **Open, export in ADO.** Exchange: the hosted agent cannot connect (`Module could not be correctly formed. Please run Connect-ExchangeOnline again`), every component is skipped, and the export still ends green with an empty `export.ps1` (Tenant-Changes refuses it: `export.ps1 holds no resources`). Teams, and some other runs of any workload, stall in the export step for an hour or more with no log (the full export stalled three times; Entra and Intune alone took 3 to 4 minutes). The ADO copy of the Dev export pipeline carries a 10 minute step timeout as a diagnostic (not in this repo's template) so a hung step keeps its log.
- **ADO copy.** The ADO repo is not a plain copy of `main` (it also holds `feat/noise-rules`); changes are applied as patches or file copies, then `New-PipelineYaml.ps1` and the hosted-pool edit.

## A smaller repo for Azure DevOps (2026-11-10)

The ADO repo does not need the GUI, the standards workflow, Windows scheduling or the local `data\` folder. `pipelines\ado-manifest.psd1` lists what it does need (module files come from a call graph of the pipeline scripts and tools). `tools\Export-PEAdoRepo.ps1 -Destination <clone> [-RemoveStale] [-RunTests]` copies exactly that into a clone of the ADO repo; it never overwrites `pipelines\config`, `pipeline.settings.psd1` or generated YAML there, and never touches `.git`. A trial copy passes all its tests (588). Six test files stay behind because they test code the ADO repo does not carry (Delta, ModuleGuard, PropertyExclusion, RevertBlocked, StateFromExport, UserReferences). When a pipeline script starts calling another module function, add its file to `ModuleFiles`; the run with `-RunTests` fails if one is missing. Open: `CLAUDE.md` and `docs\handover.md` copied to ADO still describe the GUI; the older `Apply-Dev` pipeline is kept until it is decided whether it can go.
## Same-tenant and cross-tenant comparison (tenant-bound properties)

A blueprint remembers the tenant it was taken from (`Meta.TenantId`). `Compare-PEState` treats a target as **cross-tenant** when its `Meta.TenantId` is known and differs from the blueprint's (`-CrossTenant Auto|Yes|No`, `Test-PECrossTenant`). Against the tenant the blueprint came from everything is compared, so a deleted and recreated app, a changed domain or a new key shows as drift. Against another tenant (a dev tenant checked against the production blueprint) the `TenantBound` section of `Data\IgnoredProperties.psd1` is left out of each matched pair: ids generated per tenant (service principal `ObjectID`, application `AppId`/`ObjectId`/scope ids, team and group ids, mailbox plan identities, retention ids) and values naming the tenant's own objects (tab configuration, group addresses, distribution group OU). Those entries are not removed from stored states or blueprints, and the Revert plan for a different tenant strips them from the blueprint record so the source tenant's ids are never rendered into the target. Anything that grants or changes access (role group members, application credentials, pre-authorised applications, Intune assignments) is deliberately not tenant-bound. Check documents carry `BlueprintTenantId` and `CrossTenant`; the GUI shows the blueprint's source tenant and, per tenant, which mode applied. Not done: a generic substitution of the tenant's own domain inside strings (for example `*.sharepoint.com` URLs); only the properties listed are handled, and objects that exist in one tenant only (Missing/TargetOnly) remain per-object decisions.

## Revert of dependent items (entitlement management and similar)

- **Selection.** The Drift and type pages keep their ticked rows while you move between pages; **Revert selected** opens one dialog and one job for everything ticked (for each tenant). The selection is cleared when a job is submitted.
- **Order.** DSC's own export is alphabetical with no `DependsOn` (access packages before catalogs), and the apply tool refuses `DependsOn`, so the order of the blocks is the only ordering there is. `Data\References.psd1` says which property points at which parent type; a Revert puts Create first, then Update, then Remove; within Create/Update parents first (depth in that graph), within Remove children first. The apply tool runs in that order and stops at the first failure (the rest are "Not run"; the job result lists what was applied and what failed).
- **A parent that is not picked** (a package whose catalog is missing too) is not added for you. If the apply fails on it, re-check and Revert again: DSC reports what exists as already correct and creates the rest.
- **No Test after Set.** The apply tool Tests each resource, Sets it when needed and reports Applied if the Set did not throw. It does not Test again, as `Start-DscConfiguration` does not: an access package can never pass its own Test after a Set (DSC compares the role-scope pair ids Graph generates), and the engine's drift re-check of the tenant is what confirms the result.
- **Keys.** `AADEntitlementManagementAccessPackageAssignmentPolicy` is keyed `<access package> | <name>` (every package has an "Initial Policy"), `KeyMap.psd1`; the demo blueprint was re-keyed (v6). Microsoft365DSC keys it by `DisplayName` alone, so one configuration cannot hold two policies of the same name (DSC refuses to compile it). The generator (`ConvertTo-PEDscConfigSafe`) keeps the first of any items DSC cannot tell apart and sends the rest to Manual; they are generated by the next compare once the first is applied.
- **Names, not ids.** DSC resolves display names for the catalog (`CatalogId`) of a package and catalog resource and for `AccessPackageId` of a policy, so the blueprint works in another tenant. One gap in DSC: its *export* writes the catalog's **GUID** into `AADEntitlementManagementAccessPackageCatalogResource.CatalogId` (the other types write names). `ResolveGuid` in `References.psd1` swaps it for the catalog's name using the Id in the same export (`Read-PEExport`, carried to a delta export through a reference-only export of the parent type in `Export-PEDelta`); this is deliberate and small, and would go if DSC's export is fixed. `Url`, `AddedOn` and `AddedBy` of a catalog resource and the role-scope `Id` of a package are generated per tenant and are tenant-bound.
- **Approvers by object id (deliberate deviation, agreed 2026-10-23).** DSC exports the users of an assignment policy (approvers, requestors, reviewers) as user principal names and should turn them back into object ids when it applies the policy. In 2.26.1015.1 that did not happen for a policy created from a Revert (J-22: Mgx `ArgumentException: ObjectId`; the same configuration worked once the id was supplied). `Data\IdentityReferences.psd1` lists the user sets; when a Revert renders such a record, `Resolve-PEUserReference` looks each `singleUser` up in the target tenant with its Reader app (`New-PEUserIdResolver`, one match on the part before the `@`, as DSC's own lookup does) and renders the object id. A user that is not found keeps its name, so DSC fails on it as before. The blueprint, the stored records and the drift comparison are untouched (UPNs compare equal across tenants). Remove the entry when DSC resolves the name itself; worth reporting upstream.- **Not covered.** A group a catalog resource refers to must exist in the target tenant. Two access packages with the same display name in one catalog would make DSC's name lookup ambiguous. Other dependency chains (Intune assignments to groups, Conditional Access to groups) are not in `References.psd1`.

## Ids that a Revert to another tenant has to get right

The blueprint keeps **names**. Where a GUID is needed to apply an object, the rule is: **if DSC accepts the name, send the name and look nothing up; look an id up only for the types we know need it, once per Revert, with DSC's own export.**

- **DSC takes the name (no lookup).** Intune assignments carry `groupDisplayName` beside `groupId` and DSC falls back to the name when the id is not found in the tenant (`M365DSCIntuneUtil.psm1`), so `Assignments.groupId` is ignored across tenants (`TenantBound`, global) and the name is compared and sent. Teams channels, tabs and teams carry `TeamName` (their group and team ids are tenant-bound). Catalog, package and policy references go by name (see the dependent-items section).
- **Stable global ids (nothing to do).** Application ids of Microsoft apps, role template ids, sensitive information type ids, permission grant ids: the same in every tenant.
- **The object's own Id is its DSC key (look up).** `OwnIds` in `Data\IdentityReferences.psd1`: `AADPermissionGrantPolicy` (readable ids such as `microsoft-user-default-legacy`) and `IntuneDeviceEnrollmentPlatformRestriction` (a tenant GUID). Their `Id` is kept in the record (blueprint v10). When a Revert goes to a tenant other than the blueprint's, `New-PEOwnIdResolver` exports the type from the target with the Reader app (once per type, DSC's own export) and `Resolve-PEOwnId` swaps in the Id of the object with the same key; when the target has none, the blueprint's Id is sent as it is (a create). The Id of the Intune type is tenant-bound for comparison.
- **Not covered yet.** A property that holds the GUID of another object and has no name beside it would need the same lookup (the group ids in authentication method policy targets are the likely first case; they are all-zero GUIDs in the demo data). Add the type to `OwnIds`-style data when one appears.
- **Still unrenderable:** `IntuneCustomizationBrandingProfile` (DSC's export omits the mandatory `DisplayName` of the default profile).

## Review against Microsoft365DSC (2026-10-24): what we use, what we deliberately do not

A review of our code against the pinned module (2.26.1015.1, class-based) for the thin-wrapper principle. Done: workload prefixes in one place (`Data\Workloads.psd1`, `Private\Workloads.ps1`; was five copies, `SC` was missing from some), one `Get-PEDscModuleFile` for the pinned module's data files. Deliberate gaps, so nobody re-investigates them:

- **`New-M365DSCDeltaReport` is not used.** It compares two config files per instance (HTML/JSON) and has no multi-tenant matching, rename detection, decisions or noise rules. `Compare-PEState` is that layer. DSC's per-property comparer (`Compare-M365DSCResourceState`, C# `ResourceComparer`) works on one desired and one current instance with a global drift list; a spike for the property diff of matched pairs is possible but our array-as-set and case-sensitive rules differ.
- **`CompareRules` (such as `IgnoreWhenPast`) are not readable offline.** `SchemaDefinition.json` carries only `ExcludedProperties` (78 resources) and `IncludedProperties` (12); the rules live in the resource class (`GetCompareParameters()`), so our one conditional ignore (`AADRoleAssignmentScheduleRequest`) stays in `Data\IgnoredProperties.psd1`. Open question for the owner: DSC's `ExcludedProperties` are properties its own Test ignores, so a Revert cannot fix a difference in them. Adopting them as ignore rules would reduce noise but also hide real settings (for example admin unit `Visibility`) and some are key properties (`SCUnifiedAuditLogRetentionPolicy` `Name`), so it is not done automatically.
- **DSC's relation templates are not an apply order.** `Modules\M365DSCRelationTemplates.json` (169 relations, which property names which resource) is broad and cyclic (a group "depends on" users, roles and service principals); ordering from it gave wrong depths (tried and reverted). `Data\References.psd1` stays the small explicit list a Revert needs.
- **Keys.** DSC declares keys as `[Key]` properties (`SchemaDefinition.json`). Of the 541 resources: 190 `DisplayName`, 94 `Identity`, 79 singletons, 64 `Name`, 20 `Id`, 41 other single keys, 53 composite. Of our 41 `KeyMap` overrides, 40 equal DSC's key (they exist because `Default` tries `DisplayName`, `Name`, `Identity` before the schema). Of the 439 types without an override or singleton flag, 364 already agree with DSC's key (or fall back to the schema) and 55 differ, mostly because our key is one part of DSC's composite (`AADGroup` is `DisplayName` here, `DisplayName` + `MailNickname` in DSC; `EXODistributionGroup` is `DisplayName`, DSC's key is `Identity`). Making resolution schema-first would change stored keys and so existing blueprints; not done.
- **Delta export filters (`Private\Delta.ps1`) stay.** They use DSC's own `Filter` lever (`Test-M365DSCResourceProperty` checks support); only the property that holds our key for `AADGroup` is ours.
- **`ExportLog.ps1` stays.** DSC tracks `ResourceStatus` per resource internally (`M365DSCReverse.psm1`) but exposes only counts (`-WithStatistics`), so per-component success is read from the console output. An upstream request to expose it would remove the parser.
- **FastHost compile engine is not used for apply.** Compile 9 s against 0.5 s, identical MOF for a valid config, but it silently drops a misspelt property (3.1.10); `-Engine Standard` validates names.

Decided after the review (2026-10-24):

- **Quick scan removed** (see "Known limits"), 460 lines.
- **Built-in roles.** Intune needs no list any more: a role flagged `IsBuiltIn = True` (set by the service, exported by DSC) is recognised by `RequireProperties` alone, which also covers roles Microsoft adds later. The Entra list (`AADRoleDefinition` template ids) stays: DSC exports no built-in flag for Entra roles, and a stale list only shows a little more noise, never hides drift. `tools\Update-PEBuiltInRoles.ps1` refreshes the Entra list only.
- **The plan registry and snapshots in `Private\Rectify.ps1` stay** (about 400 lines: frozen copies, fingerprints, the bounded configuration registry). They are our own safety rule, not DSC logic: what the user approved is exactly what is rendered, audited and applied once. The renderer and the AST check of the generated text are a real injection boundary, because the compile executes the generated file and its strings come from tenant data. If the size matters later, the first thing to try is keeping the snapshot as an immutable JSON string and hashing that; do it only with the tests of `Rectify.Tests.ps1` and `InvokeRectify.Tests.ps1` as the net.
- **DSC `ExcludedProperties` are not adopted as ignore rules** (see the section above): no noise from them has been seen in the live runs (147 of 171 types Reliable), so adopting them would hide settings without a proven benefit.

## Cross-tenant noise (2026-10-25)

Comparing a replica with the master blueprint (Rob's tenant, 49 differences) showed which differences exist only because the tenants are different.

- **Tenant's own domain in a value.** `Compare-PEState`, for a different tenant, compares a differing property again with the target tenant's short name (first label of `Meta.TenantId`; replaced only as the tenant's own label of a `*.sharepoint.com` / `*.onmicrosoft.com` host, never in custom domains, paths or free text; both tenants must name a domain) replaced by the blueprint tenant's (`Convert-PETenantName`). Reply URLs and site addresses no longer show. A remaining difference is reported with the target's original value. GUID tenant ids are not used. Limit: a Revert of another property of the same item still renders the source tenant's value of such a property.
- **TenantBound additions** (`Data\IgnoredProperties.psd1`): `EXOMailContact.OrganizationalUnit` and `EXOIRMConfiguration.LicensingLocation` (Exchange server and a per-tenant GUID and region).
- **Deliberately still compared:** application credentials (`KeyCredentials`) and role group members, per the existing rule that anything that grants or changes access is real in every tenant.
- **Per-tenant decisions for `contoso`** (Unmanaged, in `data/decisions.json`, not in git): 12 per-tenant generated names (role groups with a random suffix, the Viva Engage group with a per-tenant number), 3 of the engine's own Reader/Writer items, 7 Microsoft-managed service principals. Left to decide: the retention policy and its 5 tags, `EXORemoteDomain` auto-forward/auto-reply, role group members, 11 `EXOManagementRoleEntry` extras in Rob's tenant (master has no entries for those roles; not worked out whether master's export missed them), and the Teams `Notes` tab.
- Result on Rob's tenant against `demo` v10: 49 to 23.

## Role group members are not compared (2026-10-25)

`EXORoleGroup.Members` and `SCRoleGroupMember.Members` are in the ByType ignore list of `Data\IgnoredProperties.psd1`, in every tenant: a member list is users, not configuration (same as `AADGroup.Members`). This reverses the earlier rule that kept them as drift. The roles of a group (`Roles`) are still compared, as a set, so their order never matters (arrays compare as sets).

- `Get-PEIgnoredPath` now returns plain ByType names as paths too, so a blueprint or check stored before a name was listed no longer reports it as Changed at compare time; no re-export or new blueprint version is needed. Plain Global names are unchanged (dropped only when a record is normalised).
- Other member-style properties in the data: none left (checked the master blueprint for Members, Owners, Users, Assignee). Anything that assigns a role to a principal (`AADRoleAssignmentScheduleRequest`, `EXOManagementRoleAssignment`) is still compared.
- Rob's tenant against `demo` v10: 23 to 20.

## App certificate keys are tenant-bound (2026-10-25)

`AADApplication.KeyCredentials` is in the TenantBound list of `Data\IgnoredProperties.psd1`: an app's certificate keys are made in each tenant, so another tenant can never match them (`ExchangeOnlineApp-...` showed as drift in every replica). They are left out only for a different tenant than the blueprint's; against the tenant the blueprint came from a changed or added key is still drift. Trade-off: a key added to an app in a replica is no longer shown as drift against the master blueprint (it still is against the replica's own blueprint, whose layer was taken from that tenant). The same paths are left out of the records rendered into a Revert configuration for another tenant, so master's keys are never written to a replica's app.

## Why Security and Compliance reads fail in a full check (2026-10-25)

In a full check or Re-check every `SC*` type comes back NotChecked ("Connection to SecurityComplianceCenter failed earlier in this session: Object reference not set to an instance of an object"), in both tenants, although the same Reader app reads them when they are exported alone (10-23, and again 10-25). Not a permission or app problem.

- **Cause.** One `Export-M365DSCConfiguration` call runs every component in one process, in alphabetical order (AAD, EXO, Intune, SC, Teams; the order passed in is ignored). In that one process:
  - an Entra or Intune component (Graph) exported before SC makes the first SC connect fail inside the Exchange module (`ExoPowershellSnapin.NewEXOModule.ProcessRecord()`, null reference);
  - SC exported before Teams makes the Teams component fail ("`Connect-MicrosoftTeams` was found in the module `MicrosoftTeams`, but the module could not be loaded");
  - Exchange before SC is fine; SC alone is fine; Teams after a failed SC is fine.
  So one of SC and Teams (plus Graph before SC) cannot be read in the same process; DSC puts SC between them.
- **Reproduced** in 22 s with four components (`AADAccessReviewPolicy, EXOAcceptedDomain, IntuneWindowsHelloForBusinessGlobalPolicy, SCRoleGroup`) and with two (`AADAccessReviewPolicy, SCRoleGroup`).
- **Not the cause (each tried alone before a plain `Connect-IPPSSession`):** Graph connect, a Graph request, DSC's own `New-M365DSCConnection` for Graph then SC, the Graph shim, `M365DSC.mgx`, ReverseDSC, PSResourceGet, the export's global variables, `$ProgressPreference`. Only a real `Export-M365DSCConfiguration` of a Graph component leaves the process in a state where the connect fails; the exact mechanism is not identified.
- **Same family as** the LCM failure (issue 7563): both end in the Exchange module's connection code, so the LCM failure may be this conflict, not an LCM problem. Not tested.
- **Options, not done** (ours to discuss before any code, per the thin-wrapper rule): export SC in its own process (a second call of DSC's export, merged into one state; Teams could then follow in the main process), or leave SC check-only through a scope check, which runs it alone. A scope check of an `SC*` type already works for that reason (not run for this note).

### Fixed: Security and Compliance is exported in its own process (2026-10-25)

`tools/Export-M365DscTenant.ps1` splits the components (`Split-PEExportComponent`; the workloads flagged `OwnProcess` in `Data\Workloads.psd1`, today Security and Compliance) and exports them with a second run of itself, into `<output>\part-own-process`. `Merge-PEExportPart` then puts the resource blocks into the Node block of the main `export.ps1` and appends the part's `export.log`, so every reader of an export folder (full check, scope check, delta, blueprint add) is unchanged. The merge needs the layout Microsoft365DSC writes and checks that the merged file holds exactly the resource blocks of both files; otherwise it throws and changes nothing. A call with only SC components (a scope check of an SC type) is not split.

- Verified live with the Reader app: `AADAccessReviewPolicy, EXOAcceptedDomain, IntuneWindowsHelloForBusinessGlobalPolicy, SCRoleGroup, TeamsMeetingPolicy` in one tool call, all five Ok, 95 records through `New-PEStateFromExport`. Before: SC failed in the same call.
- Cleanup never fails an export: after the merge the part folder is deleted by `Remove-PEExportPart`, which retries for about ten seconds and then only warns. A first real run (Rob's tenant, 10 minute SC export, 17 SC types read) failed at this step because the freshly written `export.ps1` was still held by another process (probably antivirus or the indexer), although the merge had worked; the job reported "Export failed with exit code 1".
- Cost: one more process start and sign-in per export (about 20 s). A full check was not re-run for this change; Re-check a tenant to see the SC types read again.
- Retry (2026-10-26): one run lost 11 of 18 SC types because a reconnect threw "A task was canceled" and Microsoft365DSC then skips the rest of the workload (`M365DSCConnectionFailures`, "failed earlier in this session"). A clean re-run exported all of them, so it was transient. The tool now exports the SC part once more from scratch when its `export.log` reports `Failed exports` above 0 (`Test-PEExportPartFailed`) and merges the second result, failed or not.
- Deliberate gap: the Revert failure through the LCM (issue 7563) is not touched; it may be the same conflict and is untested.

### Security and Compliance in ADO (2026-12-24)

Every `SC*` type failed in the export pipelines (null reference on connect) while the same app and certificate read them on a laptop. The export
ran inside the Azure PowerShell task's signed-in session; in a process of its own it reads (run 106, PreProd: 30 of 40 types, 604 items).
`Invoke-PipelineExport.ps1` now always starts the export as a new process. Seen in that run:

- 10 types fail with "term is not recognized" (compliance cases and searches, insider risk, audit, security filter): the Reader holds no role
  group that exposes those cmdlets. Labels, label policies, DLP and retention read.
- A Security and Compliance export took 6, 25 and 40 minutes on different runs. A hosted job stops at 60, so it stays a workload of its own, outside Full.
- Compare tried on 42 labels, label policies, DLP and retention items picked from Dev: Dev 42 of 42; PreProd 21 of 42 (mostly `Priority`, which
  moves when a label or policy is missing, one missing label, one extra label policy). Applying was blocked at the time; see below.

### Applying Security and Compliance (2026-12-29)

One retention policy comment was applied to Dev from the Blueprint (run 111), so the `^SC` rule is gone from `RevertBlocked.psd1`.
The Writer needs a directory role: without one the apply fails with "`New-RetentionCompliancePolicy` is not recognized" and writes
nothing. Exchange Administrator was enough; `New-PETenantApps.ps1` now gives the Writer that role. Existing tenants need it added by hand.
Not tested: applying DLP, labels or label policies, and creating or removing any Security and Compliance item. Retention rules
(`SCRetentionComplianceRule`) could not be read on Dev in run 109.

### SharePoint and OneDrive (2026-12-29)

`SPO` and `OD` are workloads of their own, outside Full. `New-PETenantApps.ps1` adds the permissions from DSC's list
(`Sites.FullControl.All` for both apps, the Reader included). On Dev the exports read (runs 112, 113) and one OneDrive setting was
applied from the Blueprint (run 114). Open: `SPOApp` (null-value error inside DSC) and `SPOHubSite` (unauthorized) do not read;
`SPOPropertyBag` (hundreds of internal entries) is excluded from comparisons; no SharePoint (`SPO*`) item has been applied. PreProd apps
have the permissions too and both exports read there (runs 115, 116). The setup script reports already granted permissions and roles as failures (Bad Request) and retries them.

## HTML drift report (2026-11-03)

What it is: `drift-report.html`, built by the Compare pipeline (`tools\New-PEDriftReport.ps1`, called from `pipelines\scripts\Invoke-PipelineCompare.ps1`
when both export run ids are numeric). One self-contained file (inline CSS and JavaScript, no network, works from `file://`). A reviewer ticks
individual items (Create / Update / Remove) and downloads `approved.json`, the approved list of `docs/superpowers/specs/2026-11-03-approved-drift-apply-design.md`.
It is the ADO-only alternative to the GUI's review; the GUI is unchanged.

Pieces (all in `src\PolicyEngine`): `Invoke-PEExportComparison` (the comparison, shared with `tools\Invoke-PEPipelineCompare.ps1`),
`Get-PEDriftReportData` (findings to items; `Approvable` comes from `New-PERectifyPlan`, so the report never offers what the engine refuses),
`New-PEDriftReportHtml` (embeds the data with the characters `<`, `>`, `&` and the line separators U+2028 and U+2029 escaped), `Data\DriftReport.js`
(selection logic, tested in Node), `Data\DriftReport.ui.js` (the page), `Data\DriftReport.template.html`. Also new: `ExportIntegrity.ps1`
(`Get-PEExportFingerprint`, `Test-PEExportComplete`) and `ApprovedList.ps1` (`New-/Save-/Read-PEApprovedList`, the strict list format), taken from the apply plan.

Things to know:
- Screens (redesign, same day): Overview (totals and one row per workload), Review (workload > type > item, each level collapsible, selectable and
  with its own totals, workload / type / kind / key filters) and One resource (every property of both exports side by side). The screen is the
  address after `#`, so the back button works. The data carries `Props` (every property of the record(s) behind a drifted finding, with a state:
  different, excluded, same, ignored, only-source, only-target), `Types` (record counts per type on both sides, plus identical) and `Meta.WorkloadOrder`.
    Identical resources are in the report too (`Identical`, each with the same `Props`): they are written as JSON, gzip-compressed and base64 encoded
    in a second script block (`report-identical`) that the page opens only when you filter on Identical or open an identical resource
    (`DecompressionStream`, so a current browser is needed for that part). The overview counts resources and adds up:
    Total = Identical + Missing + Different + Only in Dev + Other drift (Ambiguous / PossibleRename); "cannot be approved" is shown as part of those, not as a
    bucket of its own. Property counts appear only on a resource's page. A 20,000-record comparison with 988 drifted items was a 0.7 MB page before identical resources.
  Findings that say something was not compared are kept apart ("Not compared"); the wording is `Missing in <target>`, `Different`, `Only in <target>`.
- Tenant text is only ever set with `textContent`; `tests\DriftReportPage.Tests.ps1` forbids innerHTML, eval and network calls in the page source.
- The page builds the list in the browser; `tests\DriftReportJs.Tests.ps1` proves `Read-PEApprovedList` accepts it (including a Unicode key).
  The order of `Counts` rows is not part of the format (a browser and PowerShell sort differently).
- A 20,000-row report opens in about 100 ms: sections are collapsed and rows are rendered 200 at a time. Identical resources are decompressed on demand.
- The page remembers ticks in `localStorage` per report (the key is a hash of both export fingerprints); it works without storage.
- `ExportedAt` of an export comes from the export file's modification time. After an artifact download that is the download time, so a
  "Dev export not older than N days" guard (apply design G8) must use the export run's finish time instead.
- The report tool runs the comparison a second time (the compare tool already ran one): the two stay thin, at the cost of compare time.
- Not verified yet: running it in Azure DevOps, and the approved-apply pipeline that consumes `approved.json` (plan
  `2026-11-03-approved-apply-pipeline.md`, Tasks 4 to 8).

## Approved apply (2026-11-03)

What it is: `pipelines/Apply-Approved.yaml.template`, generated to one file per target: `Apply-Approved-Dev.yaml`, `Apply-Approved-PreProd.yaml` and (when Prod is set up) `Apply-Approved-Prod.yaml` (since 2026-12-16; between 2026-12-02 and then it was one `Apply-Approved.yaml` with a `target` picker and a job template). It applies exactly the items of one approved list
(`approvals/*.json`, made in `drift-report.html` and committed to the default branch) to the target tenant (Dev, PreProd or Prod) the list is for. Design: `docs/superpowers/specs/2026-11-03-approved-drift-apply-design.md`;
plan: `docs/superpowers/plans/2026-11-03-approved-apply-pipeline.md` (tasks 1 to 8; the GUI half, `...-approved-apply-gui.md`, is still unbuilt).

Pieces: `Get-PEExportFingerprint` / `Test-PEExportComplete` (`ExportIntegrity.ps1`), `New-/Save-/Read-PEApprovedList` (strict format; the order of `Counts` rows is not part
of it), `Invoke-PEExportComparison`, `New-PERectifyPlanSafe` and `ConvertTo-PEDscConfigSafe` (`Private\`: ask the engine in groups and split a refused group until the
refused item is alone, because every `New-PERectifyPlan` call indexes all records), `New-PEApprovedConfig` (the five outcomes), `tools\Invoke-PEApprovedBuild.ps1` (the
run-level guards, then MOFs), and in `pipelines\scripts`: `Test-ApprovalLocation.ps1` (G9), `Read-ApprovedList.ps1`, `New-ExportRetentionLease.ps1`, `Get-ApplyResult.ps1`
and `Invoke-PipelineApprovedApply.ps1`. The report tool (`tools\New-PEDriftReport.ps1`) and the list use the same comparison, so the report offers what Apply can build.

Things to know:
- The guards: G1 complete exports (no failed component, no "Graph reported N items but only M were returned" line, an export.log), G7 the exports are the ones the list names
  (SHA-256) and are kept by retention leases, G8 the Dev export is not older than `maxAgeDays`, G9 default branch and a path inside `approvals/`, and the list's tenant must be `dev`.
  G6: an approved Remove is only applied with `includeRemovals`. The build stops before writing anything; item-level problems never stop the other items.
- Test first (the counts per type and action and the LCM preview, nothing written), then Apply behind the environment approval. Apply carries on after a failed resource and ends
  "with issues" while any item is not Applied or NoActionRequired; the same list run again only has the rest to do. No rollback.
- Convergence: the build compares with the exported Dev the list pins (G7), so after a partial apply the done items still look ToApply there. What makes a re-run converge is the
  LCM test at run time: a ToApply item whose resource the test finds already in the desired state becomes NoActionRequired. An item is Applied only when the LCM reports its
  resource id (`[AADGroup]AADGroup-Finance`, worked out from the generated block) in the desired state; one failed resource does not fail the others in its configuration.
  The id is the one Microsoft365DSC writes as `ResourceID = "[AADGroup]AADGroup-Finance";` in the compiled MOF (checked on a real compile), and the build now cross-checks every
  expected id against the compiled MOF (`Get-PEMofResourceId`, `Test-PEResourceIdInMof`) and stops before Dev is touched if one is missing. What is still unchecked is that the live
  LCM reports the same string; if it does not, items show Failed ('the LCM did not report this resource') and the fix is in `New-PEApprovedConfig`.
  in which case the preview says so and what is already done is judged after the apply (the apply path returns per-resource lists).
- `ExportedAt` of the Dev export in the list comes from the export file's modification time, which after an artifact download may be the download time: the age guard (G8)
  may then be too lenient. Use the export run's finish time if that proves true in Azure DevOps.
- The apply script takes test hooks (`-BuildScript`, `-LcmScript`, `-LcmHost`, `-ConnectScript`, `-DisconnectScript`, `-ApprovalsRoot`, `-ConfigPath`) with the real scripts as defaults;
  the pipeline never sets them, and the script refuses them unless the environment variable `PE_TEST_HOOKS` is `1` (as does `Test-ApprovalLocation.ps1` for another approvals folder).
  If the run stops part way, `result.json` is still written (with `Aborted`; items not reached are Failed) and the step then fails. `Invoke-PipelineApprovedApply.ps1` accepts an export folder directly or one level down (a folder named after the artifact).
- Verified locally: all tests, and a real compile of an approved list into one MOF per type and phase (`tools\Invoke-PEApprovedBuild.ps1` without `-NoCompile`).
- Known and left alone: the retention lease is created only in Apply mode but again on every Apply (duplicates expire after 60 days); one compile error on a type stops the whole build
  (nothing is applied); the location guard is lexical (a committed symlink inside `approvals/` would pass); the LCM result is the last output line that starts with `{` (the wrapper prints one JSON line).
- NOT verified (needs Azure DevOps and the Dev tenant): the YAML run itself (the `DownloadPipelineArtifact@2` input names were checked against Microsoft's page, the folder the
  artifact lands in was not), the retention lease permission, the Key Vault certificate import, the LCM apply on the agent, and the `SucceededWithIssues` result.

## Compare picker and Prod (2026-11-17)

One Compare pipeline with From and To pickers over Dev, PreProd and Prod; design `docs/superpowers/specs/2026-11-17-compare-picker-design.md`, plan `docs/superpowers/plans/2026-11-17-compare-picker.md`.
- Superseded: every pair now builds MOFs and an approvable report, with the To tenant's Writer app (see "Any tenant to any tenant" below). `New-PEDriftReport.ps1 -ReadOnlyReason` still exists but the pipeline no longer uses it.
- The Compare pipeline finds the exports at run time (`Resolve-ExportPipelineIds.ps1`, `Resolve-TenantExports.ps1 -NoPrevious -VariablePrefix`), no pipeline resources and no ids in settings. It keeps its old
  name (`Compare-PreProd-to-Dev.yaml`, `M365DSC - Compare PreProd to Dev and build MOFs`) because `Apply-Dev` reads its `DriftReport` by that name; renaming both is a small separate change.
- Prod is optional (`ProdServiceConnection` in the settings), read-only like PreProd, with `pipelines\config\Prod.psd1` and an `Export-Prod` pipeline.
- NOT verified: a run in Azure DevOps (the template syntax, the `elseif` service-connection branch and the `DownloadPipelineArtifact@2` folder were checked only by the generator tests).
- Compare also has the workload picker (Full or one workload): both exports come from that series, versions are that series' numbers, and a single workload is the only complete one. The old per-workload checkboxes of Compare (`PE_WL_*`) and `Get-WorkloadSelection.ps1` are gone: the dropdown alone decides. `summary.json` records `Workload`.

## Any tenant to any tenant (2026-12-01)

- Compare: From is the reference, To is the tenant brought in line. Every pair gives an approvable `drift-report.html` (since 2026-12-02 without MOFs or a Writer app, see the last section); the To tenant's `pipelines\config\<To>.psd1` needs `WriterAppId` (the Exchange organization name defaults to its tenant domain) and its Key Vault the Writer certificate. `summary.json` has `SourceTenant`, `TargetTenant`, `SourceExportRun`, `TargetExportRun` (and the old `PreProdExportRun` / `DevExportRun` for `Apply-Dev`).
- Approved list: new optional `SourceTenant` slug beside `Tenant` (the target). Absent = `preprod`, so old lists still read. The report embeds it (`Meta.SourceTenant`) and the page writes it. Same tenant on both sides is refused.
- Superseded: each `Apply-Approved-<Target>.yaml` has its target fixed; pool, service connection and approval environment are literals written by `New-PipelineYaml.ps1` (settings `PreProdPool`, `ProdPool`, `PreProdEnvironment`, `ProdEnvironment`). `Read-ApprovedList.ps1 -TargetTenant` refuses a list for another tenant; the export pipelines and artifacts come from the list's tenants.
- Superseded by the last section: `Apply-Dev` is retired. Blueprint as a source or target is not built.
- Not yet run in Azure DevOps. First runs: Compare Prod to Dev and PreProd to Dev, approve a few items, `Apply-Approved` target Dev in Test mode.

- Pool and approval environment are never run-time parameters (a person queuing a run could change them and skip the Prod approval). Each `Apply-Approved-<Target>.yaml` carries its own pool and environment as literals; Compare and Tenant changes set the pool through a compile-time `variables: poolName` block. Azure DevOps refuses `${{ if }}` blocks inside `pool:` itself. Not yet run in ADO.

## Read-only Compare, Apply-Dev retired (2026-12-02)

- Compare and Tenant changes are read-only. They read two export artifacts and write files: no service connection, no Azure task, no Key Vault read, no certificate, no compile (`Invoke-PipelineCompare.ps1` has no `-MofLayout` or `-ConnectScript`; the tool is called without `-Compile`). The report does not need MOF files.
- Only Export (the Reader certificate) and `Apply-Approved` (the Writer certificate, read from Key Vault and used to build its own MOF files) touch a certificate. The approval of the target's environment is the gate on every write.
- `Apply-Dev` (`Apply-Dev.yaml.template`, `Invoke-PipelineApply.ps1`) is removed. Deliberate gap: the Tenant changes revert (`Revert\`) can no longer be applied, because it was applied by `Apply-Dev`; use a Compare in the direction you want and `Apply-Approved`. Delete the `Apply-Dev` pipeline in ADO.
- Possible next step: a Reader-only service connection for Export, and the Writer secret readable only by the `Apply-Approved` connection (Key Vault RBAC scoped per secret).

## Security check on the export (2026-12-19)

- **`export.json` is a raw export now.** `tools/Export-M365DscTenant.ps1` writes it with `New-PERawExport` (`src/PolicyEngine/Private/RawExport.ps1`): DSC's own parser (`ConvertTo-DSCObject`) on `export.ps1`, as `{ Meta, NotChecked, Records[{ ResourceType, Properties }] }`. Nothing is stripped (ids and credential placeholders stay), no `Key` is derived, no reference is converted, and records of failed components are kept. `Meta` holds `TenantId`, `ExportedAt`, `ModuleVersion` and `ExportedTypes` (every component `export.log` reports Ok, zero-instance ones included; absent without a log). `NotChecked` is the Failed/Incomplete components with the reason. It used to be the normalised State; nothing in this repo reads `export.json`, so drift comparison is unchanged (`New-PEStateFromExport` still builds the State from `export.ps1`).
- **Deliberate.** The raw file keeps our tools thin and leans on DSC's parser, so other tools (an anonymised copy, the security check) stay compatible when DSC changes. References stay as DSC wrote them (almost always the other object's name; one GUID, `CatalogId` on `AADEntitlementManagementAccessPackageCatalogResource`, which `Read-PEExport` swaps for a Key); a reader resolves an id against `Id` in the same file.
- **Security check.** `Security-Check.yaml` (settings: `DscThreatRepo`, optional) runs the separate dscthreat project on the latest export of a tenant: read-only, report-only by default (`failOn: None`). The check reads the latest export, not the blueprint. Design and plan: `docs/superpowers/specs/2026-12-18-security-check-design.md`, `docs/superpowers/plans/2026-12-19-security-check.md`. dscthreat labels a finding by `DisplayName`, else `Name`, else `Identity`; two records with one name give one finding.
- **Run in ADO (2026-12-24).** `M365DSC - Security check` (pipeline 11); dscthreat is its own repo in project `DSCGui`. Dev `Full` (export 96, check 97): 7 pass, 6 fail, 2 not assessed. The `s/self` and `s/dscthreat` checkout paths work. The 2 not assessed are the SharePoint rules (`SPOSharingSettings`): SPO is not a workload of this engine (`Data\Workloads.psd1`), so they are never assessed. **To check:** DT-CA-002 fails although an enabled Microsoft-managed policy requires MFA for `IncludeUsers = All`; the rule only counts policies that name Global Administrator in `IncludeRoles`. Either the rule should count All-users policies, or the export leaves out a restriction on that policy (look at it in the Entra portal). 10 tests fail on this machine on `main` before and after this work: 2 in `PipelineYaml.Tests.ps1` (per-tenant pools), 8 in `Rectify.Tests.ps1` (PossibleRename). Intune rules and a review of the Conditional Access rules are the next piece (not started).


## Blueprint: the approved standard (2026-12-24)

Compare has `Blueprint` as a **From** choice: the To tenant against `blueprint\Blueprint.json` of the Azure DevOps repo (never this repo: it
holds tenant configuration). Design: `docs\superpowers\specs\2026-12-24-blueprint-design.md`.

First live runs (100 Blueprint to Dev, 101 Blueprint to PreProd): a 19 item test Blueprint saved from the Dev export (4 Conditional Access
policies, 4 named locations, `sg-*` and `PE-DEMO-*` groups) read 100% on both; PreProd holds the same demo set. Drift detection was checked on
the real PreProd export with an altered copy of the file (one changed state, one missing group): 17 of 19, 89%.

The compliance figure fails closed: a type the export log does not show as read is not assessed, a "must be empty" type needs an Ok line, a noise
rule never hides an item the Blueprint lists, and any drift keeps the figure under 100.

The report's Edit Blueprint screen was checked in a browser on the full Dev export (opens in about 8 s; 153 types): ticking all `Global` matches and saving
gave a 135 item file that reads back, with the 19 earlier records unchanged. It is offered only when To is `BlueprintSourceTenant` (ADO: `Dev` while
testing). Not yet done: a real Blueprint change saved from the page and merged by pull request.

Applying: a Blueprint report makes an approved list (`SourceTenant` `blueprint`, run 0) that `Apply-Approved-<To>` builds from the file on the
default branch. The list's fingerprint covers the tenant's `Values` as well as the file, so a config change needs a new approval.

Conditional Access is applied as the Blueprint has it: no lockout check, no report-only downgrade, no skipped update (user decision,
2026-12-24, replacing the design's "Lockout" rule: a control in the Blueprint must not leave a gap). An empty exclusion group therefore
means the policy applies to everyone. If the admins are locked out, the way back is the pipeline's app sign-in: disable the policy in the
Blueprint and apply. Nothing checks that an inclusion group has members either.

Exports write the tenant's own domain as `$OrganizationName`; `Values` are written in the config as normal addresses and matched in that
form, and SharePoint and `mail.onmicrosoft.com` hosts become `{{TenantName}}`. The figure never reads 100 with a Graph shortfall or a missing
export.log (the report says why), and a type with no records and no Ok line in the log counts as not read.

Known gaps (small, not fixed):

- Intune's own `{{...}}` text (for example `{{DeviceName}}`) reads as a missing token, so such an item is not assessed.
- A new DSC version pin refuses the file; there is no command that only bumps its version.
- A custom authentication strength the export lacks is not warned about when saving (groups and named locations are).
- The page matches what an item needs by exact case.

Open:

- **Compare two real exports whose break-glass names differ** before relying on the figure: the first live runs had identical demo sets.
- **Tenant-to-tenant compare ignores export.log** (older than the Blueprint, not changed): the upload check reads only export.ps1, so a type
  the target failed to export can show as Missing with a Create offered. The Blueprint comparison reads the log itself.
- The tenant configs have no `Values` yet; the domain and organisation name become tokens without them. Break-glass accounts need names there.

## Export boxes and partial Full runs (2026-12-29)

- A Full export is every workload. Users and mailboxes are left out unless "Also export users and mailboxes" is ticked. Built-in information
  types and case/search types are never exported (`Data\ExcludedTypes.psd1`).
- Each export pipeline has one box per workload, all ticked. One box ticked names the run after that workload; anything else names it `Full`.
  Runs are tagged `workload-<prefix>`.
- A comparison only compares what both exports hold; the rest is "not checked", never missing or extra.
- With one workload picked, Tenant changes and Compare also use `Full` runs tagged as holding it. A run made before the tags is used only when
  named (`Full-v9`, or its run id).
- Open: the Dev daily schedule in `Export-Dev.yaml` names the `develop` branch, which the Azure DevOps repo does not have, so it never runs.
- Noise rules: since 2026-12-18 they are the patterns of `Data\NoiseRules.psd1`, applied between two tenants;
  `noise\noise-rules.json` in that repo is no longer read (its one rule the patterns missed was added to them). Tenant changes no longer passes it on (that made every run fail).
