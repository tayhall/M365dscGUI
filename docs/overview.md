# Overview: folder structure and tools

A short map of the repo. For status, decisions and open items read `handover.md`; for the principles read `CLAUDE.md`; for the pipelines read `pipelines/README.md`.

## What it does

Microsoft365DSC exports a tenant and applies a configuration to it. This repo adds the policy layer around that, run from Azure DevOps:

1. **Export** a tenant (Reader app, one pipeline per tenant).
2. **Compare** two exports (any tenant to any tenant) and build the **drift report** (`drift-report.html`), where items are picked into an approved list (`approvals/*.json`).
3. **Apply** the approved list: one run, a **Test** stage (builds the MOFs, tests every resource, writes the plan to the run's Summary tab) then an **Apply** stage behind the environment approval, which refuses to run unless its items equal the Test stage's plan.
4. **Tenant changes**: what changed in one tenant between two of its own exports, with a revert and a promote configuration.
5. **Security check** (optional): a read-only gap report over the raw `export.json` of a tenant's latest export, run by the separate `dscthreat` project (Rego rules, report-only by default). See `pipelines/README.md`.

**Blueprint.** `blueprint/Blueprint.json` (in the Azure DevOps repo only, changed by pull request) is the approved standard: a chosen set of items with tenant values written as `{{Name}}`. Compare with `from = Blueprint` shows how far a tenant is from it, the drift report of the Blueprint's source tenant can pick and save a new file, and an approved list made from a Blueprint report is applied like any other. See `pipelines/README.md`.

## Folder structure

| Path | What it holds |
| --- | --- |
| `pipelines/` | The pipeline YAML templates (`*.yaml.template`, generated into real YAML by `scripts/New-PipelineYaml.ps1`), the pipeline step scripts, and `ado-manifest.psd1` (what the ADO repo carries). |
| `src/PolicyEngine/` | The PowerShell module, our policy layer: comparison, noise and built-in rules, the config generator, the drift report data and page, the approved list. `Data/` holds small config files (`Versions.psd1` pins the DSC version). |
| `tools/` | Command-line entry points the pipelines call, and setup scripts. |
| `tests/` | Offline Pester tests (fake exports). Run with `tools/Invoke-PETests.ps1` (`-Fast` skips the slow ones). |
| `docs/` | `handover.md` (status and decisions), `upstream-issues.md`, `key-coverage.md`. |
| `Microsoft365DSC/` | Local clone of the DSC repo, the source of truth for resource schemas. Git-ignored; clone it separately. |

Secrets and certificates live outside the repo, in `~\.m365dsc-policy\` and Key Vault.

## Tools

- `Export-M365DscTenant`: exports a tenant through DSC (the Export pipelines). Next to `export.ps1` it writes `export.json`, the same export as raw JSON (`New-PERawExport`: DSC's own parse, `Meta`, `NotChecked`; nothing stripped or derived), for other tools such as dscthreat.
- `Invoke-PEPipelineCompare`: compares two exports and builds the report and the MOFs (the Compare pipeline); `Invoke-PETenantChanges`: the same for one tenant's two exports; `New-PEDriftReport`: the report page.
- `Invoke-PEApprovedBuild`: builds the MOFs for exactly the approved items, behind its guards.
- `Invoke-PEDscResource`: tests or applies a compiled MOF in PowerShell 7 with `Invoke-DscResource` (no LCM, no Windows PowerShell 5.1, no WinRM). `PEMof.ps1` reads the MOF.
- `New-PETenantApps`, `Connect-PETenant`, `PEDeviceLogin`, `PEAppPath`: create or connect the Reader and Writer app registrations (device-code sign-in; DSC's permission lists).
- `Install-M365DscDependencies`: installs the pinned DSC version on a machine; the pipelines use `pipelines/scripts/Install-PipelineDependencies.ps1`.
- `Export-PEAdoRepo`: copies what `pipelines/ado-manifest.psd1` lists into a clone of the ADO repo.
- `Invoke-PETests`, `Measure-PEKeyCoverage`, `Update-PEBuiltInRoles`: maintenance.
