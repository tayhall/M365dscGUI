# Security check on the exported config (dscthreat bolt-on): design

Status: approved 2026-12-18, revised 2026-12-19 (raw export.json, no Key). Covers pieces 1 and 2 only; piece 3 (Intune rules, CA review) is a separate design.

## Intent

An export holds the whole tenant config. We want a Maester/Checkov-style gap report over it, for Conditional Access and later Intune, without touching the live tenant. Drift and tenant management stay the main job of this project; the check is a read-only bolt-on that judges an export that already exists.

The rules live in the separate `dscthreat` project (Rego/OPA, 15 starter rules, report writer, ADO template). This project only has to hand it a usable `export.json` and run it from a pipeline.

## Principle that shapes the design

`export.json` is the raw export, the same content as `export.ps1` in JSON: every record, every property as DSC wrote it. Our tools stay as thin as possible and lean on DSC's own tooling and standards, so complementary tools stay compatible when DSC changes. Nothing is stripped, normalised, renamed or derived; the file can feed other tools later (for example an anonymised copy), so it must not make decisions for them.

## Goals

- A pipeline run takes a tenant's latest export artifact, runs dscthreat on its `export.json` and publishes the report (`report.md`, `report.html`, `findings.json`, `junit.xml`).
- Report-only by default (`failOn: None`): the aim is to see gaps, not to block anything.
- A rule whose resource types were not read is "not assessed", never a pass.

## Non-goals / anti-goals

- No gate on exports, Tenant-Changes or applies. No sign-in, no service connection, no live tenant access.
- No second export, no second file, no DSC knowledge copied into this repo. The rules stay in dscthreat.
- No `Key`, no ignore list, no GUID-to-name conversion in `export.json` (those belong to drift comparison, not to the raw export).
- No real tenant data committed to either repo; tests use small invented files with the raw shape.
- Not in this design: Intune rules, new CA rules, reading the blueprint instead of an export, exceptions via the drift approved list.

## Approaches (chosen: A)

- **A. Keep dscthreat, it reads our `export.json`; the file is a raw export (chosen).**
- B. Move checks into this repo as PowerShell/Pester. Rejected: grows our own code and discards dscthreat.
- C. Write a second contract-shaped file next to `export.json`. Rejected: two formats to keep in step.

## Shape of `export.json`

```
{ "Meta":       { "TenantId", "ExportedAt", "ModuleVersion", "ExportedTypes": [ ... ] },
  "NotChecked": [ { "ResourceType", "Reason" } ],
  "Records":    [ { "ResourceType", "Properties": { <as DSC exported> } } ] }
```

- `Records` come from DSC's own parser (`ConvertTo-DSCObject`, DSCParser) on `export.ps1`; nothing applied on top. Records of components that failed are kept as they are; `ExportedTypes` and `NotChecked` say what to trust.
- `ExportedTypes`: every component `export.log` reports as Ok (including zero-instance ones). Left out when there is no log, and dscthreat then refuses the file.
- References between objects are written as DSC wrote them (almost always the other object's name). Where DSC writes an id, a reader resolves it against `Id` in the same file, which stays in the raw record.
- `ModuleVersion`: the pinned DSC version of the export. `TenantId`, `ExportedAt` as in the existing State.

## Changes in dsc226

1. A new function writes that shape; `Export-M365DscTenant.ps1` calls it for `export.json` instead of `New-PEStateFromExport`. `New-PEStateFromExport` and drift comparison are untouched. Nothing in this repo reads `export.json` today.
2. Pipeline wiring: `New-PipelineYaml.ps1` learns the `__DSCTHREAT_REPO__` token (setting `DscThreatRepo`, optional like Prod); `Security-Check.yaml` is generated from the template, which moves into `pipelines/`.
3. Docs: `docs/overview.md`, `pipelines/README.md`, `docs/handover.md`.

## Changes in dscthreat (its own repo, free to change)

- Read the shape above: tenant, time and types from `Meta`. Drop the flat Schema 1 contract and the `Key` requirement.
- A finding names its item by the record's `DisplayName`, then `Name`, then `Identity` (DSC's own convention), else `(no name)`. This is a label only, never used for matching.
- The report lists `NotChecked` types with their reason.
- Template defaults: `exportFileName` `export.json`, `failOn` `None`.

## Constraints

- Rules read raw properties, so they see what DSC exported, including ids and credential placeholders as DSC writes them. The raw export is already stored whole in the export artifact (`export.ps1`), so `export.json` adds no exposure beyond it.
- Pipelines are tested in ADO, one at a time, against Dev. No local apply.
- dscthreat's template needs a second repository checkout in ADO; folder names on the agent may need adjusting on the first run.

## Left to the builder

The function's name and file, the NotChecked section's wording in the report, and the wording of the docs.
