# Purview and SharePoint in the Blueprint: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Each code change is test-first.

**Goal:** Purview and SharePoint/OneDrive settings are exported, picked into the Blueprint, compared and applied like other types.

**Architecture:** DSC's own export and apply; this repo only chooses workloads, permissions and which types treat extras as drift.

**Spec:** `docs/superpowers/specs/2026-12-24-purview-sharepoint-design.md`

## Global Constraints

- Thin wrapper: no resource lists or per-resource reading of our own; if DSC cannot do it, stop and discuss.
- Same Reader and Writer apps and certificates.
- Ask before anything that writes to a tenant or changes app permissions.

## Stage 1: Purview

- [x] **1. Reading in ADO.** `Invoke-PipelineExport.ps1` starts the export as a new process (tests in `WorkloadSelection.Tests.ps1`).
- [x] **2. Verify on Dev and PreProd.** Run pipelines 3 and 4 with `workload=SC`. Expected: labels, label policies, DLP and retention read on both.
- [x] **3. Extras that are drift.** `Data\BlueprintAreas.psd1`: add `SCDLPCompliancePolicy`, `SCDLPComplianceRule`, `SCSensitivityLabel`,
  `SCLabelPolicy`, `SCAutoSensitivityLabel*`, `SCRetentionCompliance*`, `SCAppRetentionCompliance*`. Test: "exclusive areas" in
  `BlueprintCompare.Tests.ps1`.
- [x] **4. Compare.** Blueprint against Dev with `SC`, holding a few picked labels, DLP and retention items. Expected: 100% on the tenant they
  were picked from; review what differs on the other for values that are tenant ids (add to `TenantBound` only those).
- [ ] **5. Apply.** Change one retention description by hand on Dev (ask first), approve, Apply-Approved in Test mode, then for real. If SC
  applies: remove the `^SC` rule in `Data\RevertBlocked.psd1`, with its tests. If not: stop and discuss.

## Stage 2: SharePoint and OneDrive

- [ ] **6. Workloads.** `Data\Workloads.psd1`: add `SPO` and `OD`, `Default = $false`; the pickers and YAML follow (`New-PipelineYaml.ps1`).
  Test: `WorkloadSelection.Tests.ps1`.
- [ ] **7. Permissions.** `tools\New-PETenantApps.ps1` takes them from DSC's list; remove the SharePoint skip. The user signs in once per tenant.
- [ ] **8. Verify.** Export, compare and apply one tenant setting on Dev, as steps 4 and 5.

## Review Focus

- A Full export plus SC in one run would pass the hosted job's 60 minutes: SC stays outside Full.
- A type the Reader cannot read must show as not assessed, never as missing.
- A label policy picked without its labels must say the labels are needed.
