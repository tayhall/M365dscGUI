# Design: the Blueprint, and drift of a tenant against it

Status: approved (2026-12-24). Plan: `docs/superpowers/plans/2026-12-24-blueprint.md`. The builder check's three questions are decided (see Decisions).

## Intent

A customer keeps a curated standard, the **Blueprint**, taken from production. It holds approved values, not only a list of items.
Every tenant (production included) is measured against it. Two tenants may differ from each other and both be 100% compliant.
The Blueprint changes only through a pull request.

A later, separate project (**clone**) builds a near-complete copy of a tenant (DR, new Dev, carve-out) on top of this one, with
playbooks for what cannot be automated.

## Goals

1. Pick Blueprint items in the drift report from a production export, by filtering (for example `Global-`) and multi-selecting,
   and save `Blueprint.json`.
2. Items a picked item needs (the groups a Conditional Access or Intune policy assigns) are added automatically, and shown.
3. Compare any tenant's latest export with the Blueprint: drift, items only shown for information, gaps, and a compliance figure.
4. Apply approved Blueprint drift to a tenant through the existing approved-apply pipeline and its safety rules.
5. Update the Blueprint from the same page: accept a changed value, add an item, remove an item. Always by pull request.

## Non-goals

- Clone, DR, carve-out (next project). Application SSO.
- Users, mailboxes, licences, data, role holders, entitlement assignments, group membership.
- SharePoint. Security and Compliance (labels, retention, DLP): it belongs in the Blueprint, but it is not in a `Full` export and
  applying it is blocked (`Data\RevertBlocked.psd1`). It is a follow-up: test SC export and apply first. Nothing here may assume
  the Blueprint never holds `SC*` types.
- Automatic selection rules. A new production policy in an exclusive area shows as an extra, which is enough.
- A GUI or a laptop apply.

## Anti-goals

- A tenant reading 100% while something in an exclusive area was added, or while types could not be read.
- A change to the standard without a pull request.
- A second comparison engine.

## Approaches considered

- **A. Pick in the drift report (chosen).** Compare production with the Blueprint (empty the first time); everything not in it is
  listed; filter, multi-select, save. One page for first creation and later updates. Cost: the first pass lists hundreds of items.
- **B. A separate selector page.** Cleaner first run, but a second page to maintain, and the report is still needed for changes.
- **C. A hand-written rules file.** Least work, but no ticking in the report, which was asked for.

## Design

### The file

`blueprint/Blueprint.json` in the repo the pipelines run from (the Azure DevOps repo; it holds real tenant configuration and never
goes to the public-facing source repo). It has the shape the engine already compares: the records of a parsed export
(`New-PEStateFromExport`), plus `Meta` (DSC version, source export run, saved by and when). Sorted and pretty-printed so a pull
request diff reads item by item. Groups are copied, dynamic membership rules included. No credential values, no assigned members or owners, no tenant-bound ids
(`Data\IgnoredProperties.psd1`, `TenantBound`). A file from another DSC version is refused, as exports are today.

### Tenant values

Values that differ by design are written as tokens, for example `{TenantDomain}` or `{BreakGlassAccount1}`. Each tenant's
`pipelines/config/<Tenant>.psd1` gets a `Values` table (token name to value). `Get-PipelineConfig.ps1` accepts it and validates
each entry (strings only; names and lengths restricted; never a secret). Saving the Blueprint replaces the source tenant's values
with tokens (whole values, and the domain inside URLs and addresses). Comparing and applying fill them in for the target. A token
the target has no value for is a **gap** for that item, never a silent match and never applied.

### Areas

A data file lists which resource types are **exclusive**: an item of that type in the tenant and not in the Blueprint is drift.
Every other type is **listed**: only Blueprint items are checked, extras are shown for information. Proposed exclusive:
Conditional Access policies and named locations, authentication method and strength policies, authorisation, consent and
cross-tenant access settings, custom role definitions and PIM role settings, Exchange transport rules, anti-spam, anti-phishing,
malware, Safe Links and Safe Attachments policies, Intune compliance, configuration, app protection and enrolment policies.
Listed: groups, entitlement management, Teams policies, everything else. The existing excluded types, built-in rules and noise
rules still apply first, so Microsoft's own objects are not counted as extras.

### Comparing

The existing comparison (`Invoke-PEExportComparison` / `Compare-PEState`) takes the Blueprint, with tokens filled in, as the
source state, always as a cross-tenant comparison (also against production). `Compare` gets `Blueprint` as a **From** choice.
The report shows:

- **Drift:** Blueprint item missing or different; extra in an exclusive area.
- **Information:** extra in a listed area.
- **Gaps:** could not be compared (unreadable type, missing token value). Shown with the existing gap causes.
- **Compliance:** matching Blueprint items out of all Blueprint items, the number of exclusive extras, and the number of
  Blueprint items not assessed. 100% is only shown when all match, there are no exclusive extras and nothing is unassessed.

Items are matched by name, as today: a renamed item is one missing and one extra.

### Picking and updating

In a Blueprint comparison the report has a second mode, **Edit Blueprint**, next to approving drift. It lists what is in the
Blueprint (ticked), changed values (tick to accept the tenant's value) and items not in it (tick to add; unticking a listed item
removes it). The existing filters and select-all apply. Ticking an item also ticks what it needs (`Data\References.psd1`,
extended to Intune assignments and any other group reference), labelled with the item that needs it; such an item cannot be
unticked while its user is ticked. **Save Blueprint** downloads the whole new `Blueprint.json`. The user commits it and raises a
pull request. Only an export of the tenant named as the Blueprint source (a setting, default `Prod`, `Dev` while testing) may
save one.

### Applying

The approved list works as today, with `Blueprint` as its source: instead of a source export run it records the Blueprint's
fingerprint, and Apply refuses if the file on the default branch no longer matches. Create and update use the Blueprint's values
with the target's tokens filled in. Removing an exclusive extra is an explicit `Remove` item under today's rules. Group creation
comes before the policies that use them.

### Tenant against tenant

Unchanged. `Tenant changes` (a tenant against its own earlier export) is unchanged.

## Decisions

- **Lockout.** When every group and user a Conditional Access policy excludes is empty or missing in the target tenant, Apply creates or
  updates it as report-only, and it stays drift until someone is added and it is applied again. If a tenant is locked out anyway, the
  same DSC tooling (app sign-in with a certificate, which user Conditional Access policies do not block) can disable the policy.
- **Exclusive types with no Blueprint items** are information only, unless marked **must be empty** when saving. Only then are
  extras drift and may be removed (today's rule skips a Remove when the source has no records of the type; the mark lifts it).
- **No per-tenant exceptions.** A tenant that cannot meet an item shows drift until the Blueprint is changed through a pull request.
  Members of assigned groups are added by hand in each tenant.

## Delivery order

Each step ends in a pipeline run against a test tenant.

1. Blueprint file, tokens and tenant `Values`; save from a script (no UI yet); read-only compare with areas and compliance figure.
2. Edit Blueprint mode in the report, with dependencies.
3. Approved apply from the Blueprint.

## Left to the builder

File formats beyond the above, how the page holds the values it needs to write the file (it must stay a self-contained page and
open quickly on a full export), how PIM role settings and role management policy rules are grouped, names of parameters.

## Constraints

Thin wrapper over Microsoft365DSC (`CLAUDE.md`): names, keys and schemas come from the pinned module; the only new lists are the
exclusive areas and the reference properties. No tenant data in the GitHub repo; tests use invented data.
