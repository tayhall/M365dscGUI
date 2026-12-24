# Blueprint Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A curated, pull-request-controlled `Blueprint.json` that any tenant can be compared with and brought in line with.

**Architecture:** The Blueprint is a parsed-export State (records of `New-PEStateFromExport`) with tenant values written as tokens, so the existing comparison takes it as the source side. The drift report gains a Blueprint view (areas, compliance) and an edit mode that downloads a new file; the approved apply takes the Blueprint as its source.

**Tech Stack:** PowerShell 7, Pester 5.7.1 (`tools\Invoke-PETests.ps1`), plain JavaScript tested with `node --test`, Azure DevOps YAML templates.

**Spec:** `docs/superpowers/specs/2026-12-24-blueprint-design.md`

## Global Constraints

- Thin wrapper (`CLAUDE.md`): names and keys come from the pinned module; the only new lists are the exclusive areas and reference properties.
- File: `blueprint/Blueprint.json` in the ADO repo. No tenant data in the GitHub repo; tests use invented data (`contoso`, `fabrikam`).
- Never in the file: credential values, assigned members or owners, `TenantBound` properties of `Data\IgnoredProperties.psd1`. Dynamic membership rules stay.
- A file whose `Meta.ModuleVersion` is not the pin (`Data\Versions.psd1`) is refused.
- 100% only when every Blueprint item matches, there are no exclusive extras and nothing is unassessed.
- A type with no Blueprint items is information only unless listed in `Meta.MustBeEmpty`. No per-tenant exceptions.
- Every new module file or test goes into `pipelines\ado-manifest.psd1`; every new public function into `PolicyEngine.psd1` if it lists them.
- Baseline: 10 tests already fail on `main` (2 `PipelineYaml`, 8 `Rectify` PossibleRename). No new failures; do not fix those here.
- SC, SharePoint and clone are out of scope. Nothing may assume there are no `SC*` types.

## Review Focus

- A tenant holds two items with one name (two CA policies "Test"): they cannot be picked or applied, and show as not assessed, never as matching. (Task 2, Task 3)
- A tenant domain inside a longer name (`contoso.onmicrosoft.com` in `mycontoso.onmicrosoft.com`): not tokenised. (Task 1)
- `Blueprint.json` hand-edited in a pull request (duplicate item, unknown token, bad JSON, CRLF): refused with the reason, or for CRLF read and fingerprinted the same. (Task 2)
- A picked policy assigns a group that the export could not read: the save says so instead of writing a Blueprint with a dangling name. (Task 2)
- No Blueprint yet, or an empty one: the compare works, everything is "not in Blueprint", and compliance shows no percentage. (Task 3)

## Decisions made while planning (check these)

- `AADRoleSetting` and `AADRoleManagementPolicyRule` are **listed**, not exclusive as the spec says: every role already has them, so there is no "extra", and a changed one is still drift.
- The lockout rule applies to an `enabled` policy that excludes at least one group or user. A policy the Blueprint holds with no exclusions at all is applied as written.
- An approved list from the Blueprint keeps today's format: `SourceTenant = 'blueprint'`, `Source.Run = '0'`, `Source.Fingerprint` = hash of the file.

---

## Part 1: file, tokens and read-only compare

### Task 1: Tenant values and tokens

**Files:**
- Modify: `pipelines/scripts/Get-PipelineConfig.ps1`
- Create: `src/PolicyEngine/Public/BlueprintToken.ps1`
- Test: `tests/BlueprintToken.Tests.ps1`

**Interfaces:**
- Produces: tenant config key `Values = @{ <Name> = '<value>' }`; names match `\A[A-Za-z][A-Za-z0-9]{0,39}\z`, not `TenantDomain` or `OrganizationName`; values are 1 to 200 characters, one line. `Get-PipelineConfig.ps1` returns it as a hashtable (empty when absent).
- Produces: `Get-PETokenMap -Config <hashtable>` -> ordered `name -> value`, `TenantDomain` and `OrganizationName` included.
- Produces: `ConvertTo-PEToken -Record <record> -Map <dictionary>` and `Expand-PEToken -Record <record> -Map <dictionary>`, returning a new record (`ResourceType, Key, Workload, TenantId, Properties`); `Expand-PEToken` returns `[pscustomobject]@{ Record; Unresolved = string[] }`.

- [ ] **Step 1: Write the failing tests.**
  - `replaces a whole value with its token`: map `BreakGlassAccount1 = 'bg1@contoso.onmicrosoft.com'`; `ExcludeUsers = @('bg1@contoso.onmicrosoft.com')` becomes `@('{BreakGlassAccount1}')` (the whole-value match wins over the domain match).
  - `replaces the domain inside an address or URL only on a label boundary`: `x@contoso.onmicrosoft.com` -> `x@{TenantDomain}`; `mycontoso.onmicrosoft.com` unchanged.
  - `tokenises the Key and nested values`: a CIM-like nested hashtable in an array.
  - `expands for another tenant`: round trip with fabrikam's map gives fabrikam's values.
  - `reports a token the target has no value for`: `Unresolved` is `@('BreakGlassAccount1')` and the value stays.
  - `does not change the input record`.
  - `Get-PipelineConfig refuses a Values entry that is not a string or has a bad name`, and returns `@{}` without the key.
- [ ] **Step 2: Run** `pwsh -NoProfile -File tools\Invoke-PETests.ps1 -Path tests\BlueprintToken.Tests.ps1`. Expected: FAIL (command not found).
- [ ] **Step 3: Implement.** Whole-value match first (case-insensitive), then `TenantDomain`/`OrganizationName` where the preceding character is not a letter, digit or hyphen.
- [ ] **Step 4: Run** the same command. Expected: PASS.
- [ ] **Step 5: Commit** `feat: tenant values as tokens for the Blueprint`.

### Task 2: The Blueprint file, dependencies and a save script

**Files:**
- Create: `src/PolicyEngine/Public/BlueprintFile.ps1`, `tools/New-PEBlueprintFile.ps1`
- Modify: `src/PolicyEngine/Data/References.psd1`
- Test: `tests/BlueprintFile.Tests.ps1`, fixtures under `tests/fixtures/blueprint/`

**Interfaces:**
- Consumes: Task 1.
- Produces: `Get-PEBlueprintItemId -Record <record>` -> `'<ResourceType>|<Key>'`.
- Produces: `Get-PEBlueprintNeed -Record <record> -Candidate <record[]>` -> ids the record refers to directly, from `References.psd1`.
- Produces: `Save-PEBlueprintFile -Path <string> -Record <record[]> [-MustBeEmpty <string[]>] -SourceTenant <string> -SavedBy <string>`; records sorted by ResourceType then Key (ordinal), 2-space JSON, LF, UTF-8 without BOM. `Meta`: `Format = 1`, `TenantId = 'blueprint.invalid'`, `ModuleVersion`, `SourceTenant`, `SavedBy`, `ExportedAt` (save time, UTC), `MustBeEmpty`.
- Produces: `Read-PEBlueprintFile -Path <string>` -> State (`Records`, `NotChecked = @()`, `Meta`); a missing path gives an empty State with `Meta.Empty = $true`.
- Produces: `Get-PEBlueprintFingerprint -Path <string>` -> 64 lowercase hex of the text with CRLF normalised to LF.
- Produces: `tools\New-PEBlueprintFile.ps1 -ExportPath -ConfigPath -Tenant -Include <'Type|KeyWildcard'[]> -OutputPath`.

- [ ] **Step 1: Write the failing tests.**
  - `round-trips records, sorted, with LF and no BOM`.
  - `gives the same fingerprint for CRLF and LF`.
  - `reads a missing file as an empty blueprint`.
  - `refuses`: bad JSON; a duplicate ResourceType+Key (case-insensitive); another `ModuleVersion`; a record without `ResourceType`, `Key` or `Properties`; a `{Token}` whose name breaks the Task 1 pattern.
  - `needs the groups a Conditional Access policy includes and excludes`, `needs its named locations`, `needs the groups an Intune policy assigns` (`Assignments.groupDisplayName`).
  - Script: `adds what an included item needs, transitively`; `stops and names the item when a needed group is not in the export`; `refuses an item whose name is used twice`; `writes tokens, not tenant values`; `holds no Members`.
- [ ] **Step 2: Run** `... -Path tests\BlueprintFile.Tests.ps1`. Expected: FAIL.
- [ ] **Step 3: Implement.** In `References.psd1` add `IncludeLocations`/`ExcludeLocations` -> `AADNamedLocationPolicy`, `AuthenticationStrength` -> `AADAuthenticationStrengthPolicy`, and a `'Intune*'` entry `Assignments.groupDisplayName` -> `AADGroup`; make the lookup honour the wildcard. A reference to a built-in or keyword value (`All`, `AllTrusted`, `None`, `GuestsOrExternalUsers`) is not a need.
- [ ] **Step 4: Run** the new tests, then `... -Path tests\References.Tests.ps1`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: Blueprint.json with dependencies and a save script`.

### Task 3: Compare a tenant with the Blueprint

**Files:**
- Create: `src/PolicyEngine/Data/BlueprintAreas.psd1`, `src/PolicyEngine/Public/BlueprintCompare.ps1`
- Modify: `src/PolicyEngine/Public/Invoke-PEExportComparison.ps1`, `src/PolicyEngine/Public/Get-PEDriftReportData.ps1`, `tools/New-PEDriftReport.ps1`, `src/PolicyEngine/Data/DriftReport.js`, `DriftReport.ui.js`
- Test: `tests/BlueprintCompare.Tests.ps1`, `tests/driftreport/logic.test.mjs`

**Interfaces:**
- Consumes: Tasks 1 and 2.
- Produces: `BlueprintAreas.psd1` = `@{ Exclusive = @(<wildcards>) }`: `AADConditionalAccessPolicy, AADNamedLocationPolicy, AADAuthenticationMethodPolicy*, AADAuthenticationStrengthPolicy, AADAuthorizationPolicy, AADCrossTenantAccessPolicy*, AADRoleDefinition, EXOTransportRule, EXOHosted*, EXOAntiPhishPolicy, EXOMalwareFilterPolicy, EXOSafeLinksPolicy, EXOSafeAttachmentPolicy, IntuneDeviceCompliance*, IntuneDeviceConfiguration*, IntuneSettingCatalog*, IntuneAppProtection*, IntuneDeviceEnrollment*, IntuneWindowsAutopilot*, IntuneAntivirus*, IntuneFirewall*, IntuneDiskEncryption*, IntuneAttackSurfaceReduction*, IntuneAccountProtection*, IntuneSecurityBaseline*`.
- Produces: `Get-PEBlueprintState -Path <Blueprint.json> -Map <token map>` -> `[pscustomobject]@{ State; Unresolved = @{ Id; Token }[] }`; items with an unresolved token are left out of `State.Records` and put in `Unresolved`.
- Produces: `Invoke-PEExportComparison` accepts `-SourceState` without `-SourceExportPath`.
- Produces: `Get-PEDriftReportData -BlueprintMode -MustBeEmpty <string[]> -Unresolved <object[]>`: each item gets `Information` (bool); the result gets `Compliance = @{ Matching; BlueprintItems; Extras; NotAssessed; Percent }` (`Percent` is `$null` when `BlueprintItems` is 0, and is floored so it is 100 only when `Matching -eq BlueprintItems -and Extras -eq 0 -and NotAssessed -eq 0`).
- Produces: `New-PEDriftReport.ps1 -BlueprintPath <file> -ConfigValues <hashtable>` in place of `-SourceExportPath`/`-SourceRun`.

- [ ] **Step 1: Write the failing tests** (invented export fixtures):
  - `a matching tenant reads 100`.
  - `a changed Blueprint item is drift`; `a missing one is drift`.
  - `an extra CA policy is drift when the Blueprint holds CA policies`; `an extra group is information`.
  - `an extra of a type with no Blueprint items is information`; `...is drift when the type is in MustBeEmpty`.
  - `a built-in role definition is never an extra`; `a suppressed noise item is not an extra`.
  - `an unresolved token, an unread type and a duplicated name each count as not assessed, and the figure is below 100`.
  - `compares production with the Blueprint as cross-tenant`: a `TenantBound` property difference is not drift.
  - `an empty Blueprint gives every item as information and no percentage`.
  - JS: `Information items are not counted in Drift`; `selectAll skips Information items`.
- [ ] **Step 2: Run** `... -Path tests\BlueprintCompare.Tests.ps1` and `node --test tests\driftreport\logic.test.mjs`. Expected: FAIL.
- [ ] **Step 3: Implement.** The source state goes to `Invoke-PEExportComparison` with `-SourceTenantDomain 'blueprint.invalid'`. Information items are not approvable, reason `not in the Blueprint`. The page shows the compliance line in the overview. Until Task 6 a Blueprint report is read-only (`-ReadOnlyReason 'Applying from the Blueprint is not built yet'`).
- [ ] **Step 4: Run** both, then `... -Path tests\DriftReportData.Tests.ps1` and `tests\DriftReportHtml.Tests.ps1`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: drift of a tenant against the Blueprint, with areas and compliance`.

### Task 4: "Blueprint" in the Compare pipeline, and a first real run

**Files:**
- Modify: `pipelines/Compare-PreProd-to-Dev.yaml.template`, `pipelines/scripts/Invoke-PipelineCompare.ps1`, `pipelines/scripts/New-PipelineYaml.ps1`, `tools/Invoke-PEPipelineCompare.ps1`, `pipelines/README.md`
- Test: `tests/PipelineYaml.Tests.ps1`, `tests/BlueprintCompare.Tests.ps1`

**Interfaces:**
- Consumes: Task 3.
- Produces: `from` choices include `Blueprint`; `Invoke-PipelineCompare.ps1 -SourceTenant Blueprint` needs no `-SourceExportPath`, reads `blueprint\Blueprint.json`, and takes values from the target's config. The From steps (find and download) are skipped with `${{ if ne(parameters.from, 'Blueprint') }}`.
- Produces: `summary.json` gains `Compliance`.

- [ ] **Step 1: Write the failing tests**: `Blueprint is a From choice and never a To choice`; `the From lookup and download are conditional`; `Invoke-PipelineCompare with Blueprint writes drift-report.html and summary.json Compliance` (test hooks).
- [ ] **Step 2: Run** `... -Path tests\PipelineYaml.Tests.ps1`. Expected: the new tests FAIL (the 2 pool tests fail before and after).
- [ ] **Step 3: Implement.** A Blueprint compare writes no configurations or MOF text; only the findings files, summary and report.
- [ ] **Step 4: Run the whole suite.** Expected: only the 10 baseline failures.
- [ ] **Step 5: Commit, push, publish to ADO** (`tools\Export-PEAdoRepo.ps1`, `New-PipelineYaml.ps1`). Add `Values` to the ADO tenant configs.
- [ ] **Step 6: Run in ADO**: make a small Blueprint from the Dev export with the save script (a few CA policies and `Global*` groups), commit it to the ADO repo, run Compare from Blueprint to Dev (expect 100 apart from real extras), then to PreProd. Read the report; fix what is wrong with a failing test first. Record the result in `docs/handover.md`.

## Part 2: edit the Blueprint in the report

### Task 5: Edit mode and Save Blueprint

**Files:**
- Modify: `tools/New-PEDriftReport.ps1`, `src/PolicyEngine/Public/New-PEDriftReportHtml.ps1`, `src/PolicyEngine/Public/BlueprintCompare.ps1`, `src/PolicyEngine/Data/DriftReport.template.html`, `DriftReport.js`, `DriftReport.ui.js`, `pipelines/pipeline.settings.example.psd1`, `pipelines/scripts/New-PipelineYaml.ps1`
- Test: `tests/BlueprintCompare.Tests.ps1`, `tests/driftreport/blueprint.test.mjs` (add to `tests/DriftReportJs.Tests.ps1`), `tests/driftreport/emit-blueprint.mjs`

**Interfaces:**
- Consumes: Tasks 2 and 3.
- Produces: setting `BlueprintSourceTenant` (`Dev|PreProd|Prod`, default `Prod`). The report offers edit mode only when the To tenant is that one.
- Produces: `Get-PEBlueprintCandidate -Blueprint <State> -Target <State> -Map <map>` -> `@{ Id; InBlueprint; Changed; Needs = string[]; Record; TargetRecord }[]`, records tokenised, excluded types and built-ins left out, duplicated names marked `Blocked`.
- Produces: page data block `report-blueprint` (gzip + base64, like `report-identical`): `{ Meta, Candidates }`.
- Produces (JS): `R.blueprintClosure(candidates, chosenIds) -> { ids, addedBy: {id: id} }`; `R.buildBlueprint(data, choice, savedBy, now) -> object`, `choice = { keep: {id: 'blueprint'|'tenant'}, mustBeEmpty: [type] }`; the object is what `Read-PEBlueprintFile` reads.

- [ ] **Step 1: Write the failing tests.**
  - PowerShell: `candidates hold tokens, not tenant values`; `a duplicated name is Blocked`; `a Blueprint item the tenant no longer has is still a candidate`.
  - JS: `ticking a policy adds its groups, transitively, and says which item needs them`; `a needed item cannot be dropped while its user is kept`; `keeping 'blueprint' keeps the old record, 'tenant' takes the new one`; `unticking removes it`; `a blocked item cannot be chosen`; `mustBeEmpty is refused for a type that has a chosen item`; `output is sorted as Save-PEBlueprintFile sorts`.
  - `a file built by the page is accepted by Read-PEBlueprintFile` (via `emit-blueprint.mjs`).
- [ ] **Step 2: Run** `node --test tests\driftreport\blueprint.test.mjs` and `... -Path tests\BlueprintCompare.Tests.ps1`. Expected: FAIL.
- [ ] **Step 3: Implement.** Edit mode is a tab beside review, reusing the workload, type and text filters and the select-all boxes. Blueprint items start ticked. "Must be empty" is a tick on a type with nothing chosen. The button downloads `Blueprint.json`.
- [ ] **Step 4: Check the page in a browser** with a report built from a full test export: opens in under 10 seconds, filter `Global-`, select all shown, save, and the file reads back.
- [ ] **Step 5: Run the whole suite, commit** `feat: pick and update the Blueprint in the drift report`.
- [ ] **Step 6: Publish to ADO** and run with `BlueprintSourceTenant = 'Dev'`; save a Blueprint from the page, merge it by pull request, run the compare again. Record in the handover.

## Part 3: apply from the Blueprint

### Task 6: Approved list and build from the Blueprint

**Files:**
- Modify: `src/PolicyEngine/Public/New-PEApprovedConfig.ps1`, `tools/Invoke-PEApprovedBuild.ps1`, `tools/New-PEDriftReport.ps1`
- Test: `tests/ApprovedConfig.Tests.ps1`, `tests/ApprovedBuild.Tests.ps1`

**Interfaces:**
- Consumes: Tasks 2 and 3. Removes Task 3's read-only reason from Blueprint reports.
- Produces: `New-PEApprovedConfig -BlueprintPath <file> -TokenMap <map>` in place of `-SourceExportPath`; `Invoke-PEApprovedBuild.ps1` the same.
- Produces: a list from a Blueprint report has `SourceTenant = 'blueprint'`, `Source = @{ Run = '0'; ExportedAt = Meta.ExportedAt; Fingerprint = Get-PEBlueprintFingerprint }`.

- [ ] **Step 1: Write the failing tests**: `creates and updates with the Blueprint's values and the target's tokens`; `refuses a list whose Blueprint fingerprint no longer matches`; `removes an exclusive extra`; `removes the only item of a MustBeEmpty type`; `skips a Remove of an information item`; `skips an item with an unresolved token and says which`; `creates a group before the policy that uses it`.
- [ ] **Step 2: Run** `... -Path tests\ApprovedConfig.Tests.ps1`, then `... -Path tests\ApprovedBuild.Tests.ps1` (one path per run). Expected: FAIL.
- [ ] **Step 3: Implement.** `managedTypes` for Remove = exclusive types with Blueprint items, plus `MustBeEmpty`. All other guards (G1, G7 for the target, G8) stay.
- [ ] **Step 4: Run** both. Expected: PASS.
- [ ] **Step 5: Commit** `feat: build approved configurations from the Blueprint`.

### Task 7: Lockout rule for Conditional Access

**Files:**
- Create: `src/PolicyEngine/Private/LockoutRule.ps1`
- Modify: `src/PolicyEngine/Public/New-PEApprovedConfig.ps1`
- Test: `tests/LockoutRule.Tests.ps1`

**Interfaces:**
- Consumes: `New-PERawExport -Path <target export>` (its `AADGroup.Members` and `AADUser.UserPrincipalName`; the normalised state has no members).
- Produces: `Test-PEPolicyExclusionPresent -Policy <record> -RawRecord <object[]>` -> bool. True when it excludes nothing, or any excluded user exists (or `AADUser` was not exported) or any excluded group has a member.
- Produces: the row of a policy that fails it gets `Reason = 'created as report-only: nobody is excluded in this tenant yet'`, and its `State` is `enabledForReportingButNotEnforced` in the generated text.

- [ ] **Step 1: Write the failing tests**: empty excluded group -> report-only; missing group -> report-only; group with a member -> `enabled`; existing excluded user -> `enabled`; no exclusions -> `enabled`; a `disabled` policy stays `disabled`; the plan line shows the reason.
- [ ] **Step 2: Run** `... -Path tests\LockoutRule.Tests.ps1`. Expected: FAIL.
- [ ] **Step 3: Implement.** Apply the rule to a copy of the record before `ConvertTo-PEDscConfigSafe`, for Create and Update, whatever the source.
- [ ] **Step 4: Run** the new tests and `tests\ApprovedConfig.Tests.ps1`. Expected: PASS.
- [ ] **Step 5: Commit** `feat: Conditional Access goes in as report-only when nobody is excluded`.

### Task 8: Apply pipeline, docs and a live run

**Files:**
- Modify: `pipelines/scripts/Read-ApprovedList.ps1`, `pipelines/scripts/Invoke-PipelineApprovedApply.ps1`, `pipelines/Apply-Approved.yaml.template`, `pipelines/README.md`, `docs/overview.md`, `docs/handover.md`
- Test: `tests/PipelineApprovalHelpers.Tests.ps1`, `tests/PipelineApprovedApply.Tests.ps1`, `tests/PipelineYaml.Tests.ps1`

**Interfaces:**
- Consumes: Tasks 6 and 7.
- Produces: `SOURCE_TENANT = Blueprint`; the source download step is skipped for it; `Invoke-PipelineApprovedApply.ps1 -SourceTenant Blueprint` reads `blueprint\Blueprint.json` on the default branch.

- [ ] **Step 1: Write the failing tests**: `a blueprint list sets SOURCE_TENANT Blueprint and no source run`; `apply with Blueprint needs no source export`; `the source download is conditional`; `stops when the file changed after approval`.
- [ ] **Step 2: Run** each test file. Expected: FAIL.
- [ ] **Step 3: Implement**, and write the docs: what the Blueprint is, how to create and change it, the areas, the lockout rule, recovery (disable the policy with the same DSC tooling).
- [ ] **Step 4: Run the whole suite.** Expected: only the 10 baseline failures.
- [ ] **Step 5: Commit, push, publish to ADO.**
- [ ] **Step 6: Live run against Dev, Test mode first.** Change one Blueprint item in Dev by hand, compare, approve, `Apply-Approved` in Test, then ask the user before Apply. Include a CA policy with an empty excluded group and confirm it arrives as report-only. Record in the handover.
