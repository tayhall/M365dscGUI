# Purview and SharePoint in the Blueprint

Status: awaiting approval.

## Intent

The Blueprint is the approved standard. Purview (sensitivity labels, retention, DLP) and SharePoint/OneDrive settings are part of it:
exported, picked in the report, compared and applied like every other type.

## Decided

- The existing Reader and Writer apps and certificates, as Microsoft365DSC works (no separate SharePoint app). The Reader therefore gets
  `Sites.FullControl.All` on SharePoint, which DSC requires even to read: it can read and change every site.
- Conditional Access rule unchanged: the Blueprint is applied as written.

## Approaches

1. Add both as ordinary workloads and use DSC's export and apply (chosen): smallest, nothing per resource type.
2. A separate app for SharePoint: rejected by the user.
3. Read through Graph ourselves: a second implementation of DSC; rejected by the project principle.

## Stage 1: Purview

1. Find why the export fails. Today in ADO every `SC*` component fails on Dev and PreProd (runs 104 and 105, pin 2.26.1104.1, SC alone):
   the first connect to Security and Compliance throws a null reference. It worked from a laptop on 2026-10-25 (2.26.1021.1). If the cause
   is inside DSC or the Exchange module, stop and discuss.
2. Add whatever role the Reader still lacks, and compare a real export.
3. Test whether applying now works (issue 7563 is reported fixed). If it does, remove the `^SC` rule in `Data\RevertBlocked.psd1`; if not,
   Purview stays compare-only and we discuss.

## Stage 2: SharePoint and OneDrive

1. Add `SPO` and `OD` to `Data\Workloads.psd1`.
2. Add the SharePoint permissions to the apps (an administrator signs in once per tenant).
3. Compare a real export, then apply one setting on Dev.

## My calls (change any)

- An extra DLP policy, sensitivity label, label policy or retention policy in a tenant counts as drift.
- SharePoint: the Blueprint holds tenant settings. Individual sites can be picked but are not suggested.
- Not in scope: tenant clone, moving content or files.

## Done when

A Purview item and a SharePoint setting picked into the Blueprint show as drift on Dev after a hand change, and applying restores them.
