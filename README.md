# M365dsc policy layer

A small policy layer for Microsoft 365 tenants on top of [Microsoft365DSC](https://microsoft365dsc.com/) (DSC; [source on GitHub](https://github.com/Microsoft365DSC/Microsoft365DSC)), run from Azure DevOps pipelines.

> **Disclaimer.** This is an independent, community project. It is not affiliated with, endorsed by or supported by Microsoft or the Microsoft365DSC project. Microsoft 365 and related names are trademarks of their owners.

## What it is

DSC exports a tenant's configuration and applies a configuration back to it. This repo adds:

- **Export and compare pipelines:** export a tenant, compare any two exports (any tenant to any tenant) and get a drift report (`drift-report.html`).
- **An approved list:** in the report you pick the items to bring in line; the picks are committed as `approvals/*.json`.
- **Test, then apply:** one pipeline run builds the MOFs for exactly the approved items and tests them (the plan is on the run's Summary tab), then waits for an approval before applying. The apply refuses to run unless it matches the plan that was tested.
- **Tenant changes:** what changed in one tenant between two of its own exports, with a revert and a promote configuration.
- **Noise rules and tenant-bound values:** properties that always differ, and ids that belong to one tenant, are not reported as differences between tenants.

Export, permissions, compile and apply are DSC's own commands (`Export-M365DSCConfiguration`, `Invoke-M365DSCConfigurationBuild`, `Invoke-DscResource`). This repo does not copy DSC's resource lists or per-resource knowledge, so it keeps working when the module is updated. The DSC version is pinned in `src/PolicyEngine/Data/Versions.psd1`.

## Layout

See `docs/overview.md` for the folder map and tools, `pipelines/README.md` for the pipelines and their setup, and `docs/handover.md` for status and decisions.

## Tests

`pwsh -NoProfile -File tools/Invoke-PETests.ps1 -Fast` runs the offline Pester tests (about 8 minutes; without `-Fast` the slow ones run too).

## Licence

See `LICENSE`.
