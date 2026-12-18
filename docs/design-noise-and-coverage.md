# Design: noise rules by pattern, and drift versus gaps

Status: proposed 2026-12-18, not built. Evidence: compare run 89 (PreProd to Dev), exports of runs 87 and 88.

## Problem

1. **Noise.** Of the 69 approvable items in run 89, 53 are not drift: they are objects every tenant has its own version of
   (enterprise apps, our own tooling, generated names, tenant domains, sync identities). Only 16 are real differences.
2. **Noise rules are not in use.** `noise/noise-rules.json` exists in the ADO repo, but the compare pipeline does not read it
   (only Tenant changes does). The rules came from the unmerged branch `feat/noise-rules` and are exact names per tenant, so they
   went stale when the tenants changed (Dev's role group suffixes and tooling app names are different now).
3. **Drift and gaps are mixed.** 43 of the 133 findings are "NotChecked": the comparison could not look. They sit in the same
   list as drift, so "no drift" cannot be told from "could not check". 19 of the 43 are types that are almost certainly empty
   (DSC prints nothing for zero objects) but read as unreadable.

## Principle

A finding is exactly one of: **Drift** (a real difference, approvable), **Suppressed** (a difference we know is expected, with the
rule and reason), or a **Gap** (we could not compare, never approvable). Every number shown carries its coverage.
Rules match patterns and classes derived from the export, not names of single objects. Nothing is hidden silently.

## 1. Noise rules (patterns, in the repo, reviewed)

A data file `src/PolicyEngine/Data/NoiseRules.psd1` (shipped, reviewed in a pull request), applied after the comparison and before the
report. A suppressed finding keeps all its data and gets `State = 'Suppressed'`, `RuleId`, `Reason`. Rules are anchored to a
ResourceType and a key pattern; there are no bare name fragments.

| Rule | Matches | Derived from |
| --- | --- | --- |
| `not-tenant-owned-app` | `AADServicePrincipal` (Missing, TargetOnly, Changed) whose `AppId` has no `AADApplication` with the same `AppId` in the export of the tenant that holds it | the export itself; no list of Microsoft apps. DSC's export has no owner-organisation field, `AppId` is there |
| `generated-suffix` | the key of `EXORoleGroup` ends in `_-?\d+` or a 32-char hex id: the suffix is stripped before keys are matched, so the same role group pairs up across tenants (then it is compared like any item) | pattern |
| `policy-tooling` | `M365DSC-Policy-*` apps, service principals and their role assignments (`AADApplication`, `AADServicePrincipal`, `AADRoleAssignmentScheduleRequest`) | our own naming (`New-PETenantApps.ps1`) |
| `tenant-mail-domain` | `AADDomain`, `EXOAcceptedDomain`, `EXODnssecForVerifiedDomain` with a key ending `.onmicrosoft.com` | pattern |
| `viva-engage-groups` | `AADGroup`, `EXOGroupSettings` named `Group for Answers in Viva Engage*` | pattern |
| `entra-connect` | `ConnectSyncProvisioning_*`, `Microsoft.Azure.SyncFabric` and their role assignments | pattern |

Rules apply to both sides (a Missing and a TargetOnly pair of the same class are both suppressed). Local additions stay possible
through the existing `noise/noise-rules.json` (reviewed, per tenant), now read by compare and the report as well. Only the shipped
file holds patterns; the local file is for exceptions. `feat/noise-rules` is not merged.

Acceptance: run 89 with these rules gives 16 Drift items (11 Missing, 5 Changed), 53 Suppressed.

## 2. Gaps (what we could not compare)

Every NotChecked type gets one cause, from the reason text and the export:

| Cause | Meaning | Reading it |
| --- | --- | --- |
| `Empty (unconfirmed)` | log has no mark, the export holds zero instances in this tenant, DSC reported no error | no objects, probably |
| `Not licensed` | licence or feature message (Governance, B2C) | not applicable here |
| `Access denied` | Forbidden / accessDenied / Unauthorized | Reader app lacks a permission or the feature is absent |
| `DSC or module error` | cmdlet not recognised, DSC error text | needs a DSC or session fix |
| `Not read` | export log incomplete with instances present | a real gap: the type has data we did not read |
| `By design` | the existing `ExcludedTypes.psd1` (mailbox-bound types) | out of scope |

`Empty (unconfirmed)` needs the instance count of the type in the export (available from `export.json` / the parsed state), checked
per tenant. It is only used when the log is silent; a type with an error line stays Failed. The log parser itself is not loosened.

## 3. The report

- **Top line (coverage):** "Compared N of M types in both tenants. Not compared: a empty (unconfirmed), b not licensed, c access denied,
  d DSC error, e not read, f by design." "No drift" is only shown together with this line.
- **Drift:** the approvable list (Missing, Changed, TargetOnly after noise). Only this section feeds the approved list.
- **Suppressed:** collapsed, one line per rule with its count; expands to the items, each with the rule and its reason.
- **Gaps:** one row per type with its cause. No checkboxes.

`drift.json` gets `Section` (Drift, Suppressed, Gap) and the cause fields; `drift.csv` and `summary.json` get the new counts.
`Get-PEDriftReportData` and the page read the same data, so the approved list cannot take a Suppressed or Gap row.

## Where it goes in the code (thin: our layer only)

- `Data/NoiseRules.psd1` plus one function applied in `Invoke-PEExportComparison` after `Compare-PEState` (the rules are our layer; nothing is copied from DSC).
- Key normalisation for `generated-suffix` where keys are built (`Private/Normalize.ps1` or the key map), so pairs match before comparing.
- Gap cause in `Get-PEDriftReportData`, from `NotChecked` reasons and the state's counts.
- `Compare-PEState` itself is unchanged, apart from a new `State`.

## Tests

Fixtures from run 89 (a trimmed `drift.json` and export counts): the 69 items give 16 / 53; each rule has a positive case and a
near-miss that must stay Drift (a service principal whose `AppId` has an app registration, an `EXORoleGroup` with a custom name,
`M365DSC-Policy` lookalikes in another type). A gap cause per row of the table above. The approved list refuses a Suppressed or Gap row.

## Open decisions

1. Suppressed items stay visible (collapsed) rather than vanish. Recommended: visible.
2. A `TargetOnly` service principal of a non-owned app is suppressed too (same rule, both sides). Recommended: yes.
3. `Empty (unconfirmed)` counts as compared in the coverage line, or as not compared. Recommended: not compared, shown as its own category.
4. Rules apply to every tenant pair, no per-tenant scope in the shipped file. Recommended: yes; exceptions go in the local file.
