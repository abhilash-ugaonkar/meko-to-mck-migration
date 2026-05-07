# MEKO 1.26 → 1.33 Change Analysis (Braze Single-Cluster Setup)

| Field | Value |
|---|---|
| **Author** | Abhilash Ugaonkar |
| **Date** | 2026-05-06 |
| **Status** | Draft for team review |
| **Audience** | DataOps team — including K8s newcomers and the wrapper-chart author |
| **Related** | `TDR-MEKO-to-MCK-Migration-v2.md` Phase 0 · `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md` · MongoDB v1.33 [Upgrade Operator docs](https://www.mongodb.com/docs/kubernetes-operator/v1.33/tutorial/upgrade-k8s-operator/) |

---

## TL;DR

- **8 minor versions** to traverse (1.26 → 1.27 → 1.28 → 1.29 → 1.30 → 1.31 → 1.32 → 1.33). 7 step-bumps. Stepwise is enforced as a MongoDB **support-coverage** policy, not a technical one (covered separately in the supportability analysis).
- **Zero CRD breaking changes.** No fields Braze uses were removed or renamed. Same 5 CRDs (`mongodb`, `mongodbusers`, `mongodbmulti`, `mongodbmulticluster`, `opsmanagers`) at both endpoints, only `v1` served+stored, no `deprecated` flags.
- **2 K8s minimum-version bumps:** ≥ 1.29 from MEKO 1.30, ≥ 1.30 from MEKO 1.31. Test-003 is on K8s 1.33+ ✅. **Action required: verify Dev / Staging / Prod cluster versions before that step.**
- **2 new Helm values** (both safe-by-default): `operator.enablePVCResize: true` (1.28) and `operator.telemetry.*` (1.32, opt-out).
- **One opt-in deprecation that affects Braze in the future:** `spec.shardSpecificPodSpec` deprecated in 1.30 in favor of `spec.shardOverrides`. Deprecated field still works. srb-test currently uses `shardSpecificPodSpec`. **Plan a follow-up migration; not a blocker.**
- **Several positive bug fixes** Braze inherits automatically: TLS rotation stability (1.29), MongoDBUser status premature-Updated (1.32), SCRAM-SHA FCV scaling fix (1.32), OpsManager TLS custom-CA edge case (1.33), OpsManager resource cleanup on deletion (1.33).
- **Multi-cluster topology features dominate the headline release notes for 1.28–1.33.** Braze is single-cluster, so most of these features simply do not apply.

---

## 1. Braze's relevant configuration surface

What we need to compare every change against. Pulled from observed test-003 state and chart values:

| Concern | Braze setting | Source |
|---|---|---|
| Topology | `SingleCluster`, `ShardedCluster` | srb-test CR |
| Multi-cluster | **Not used** | — |
| Static containers | Not in use (default non-static) | No `mongodb.com/v1.architecture: "static"` annotations |
| FCV | `7.0` for srb-test, `6.0` for AppDB | CR specs |
| OpsManager version | 7.0.14 | mdb-opsmgr |
| Backup | Enabled | `backup.enabled: true` |
| TLS | Enabled (cluster-issued certs) | `mdb-opsmgr-cert`, etc. |
| Auth | SCRAM-SHA-256 | srb-test spec |
| StorageClass | `mongodb-gp3-xfs` (XFS on gp3) | wrapper chart |
| `maxConcurrentReconciles` | 1 (Braze default) | values |
| watchNamespace | `*` (test) / `mongodb,mongodb-<env>` (prod) | per-env values |
| `shardSpecificPodSpec` | **Used** (e.g., srb-test shard 0) | srb-test CR |
| `shardOverrides` | Not used yet | — |
| Log rotation | Default (no `spec.agent.*.logRotation`) | — |
| K8s API server version (test-003) | 1.33+ | `Endpoints v1 deprecated in v1.33+` warning |

Anything in 1.27–1.33 that isn't in the left column doesn't apply. We only need to focus on the rows that match.

---

## 2. Per-version change table

Legend for the **Affects Braze?** column:
- **NO** — feature/fix doesn't touch Braze's config surface.
- **YES (positive)** — bug fix Braze inherits automatically; no action.
- **YES (verify)** — should be quickly verified during the rollout.
- **YES (action)** — requires a values change or a CR change.
- **FUTURE** — applies to Braze but not blocking for the upgrade; plan it as a follow-up.

### Version 1.27.0

| Change | Affects Braze? | Action |
|---|---|---|
| LogRotation for mongod / monitoring / backup agents (`spec.agent.*.logRotation`) | NO | None (defaults remain in effect) |
| OpsManager `logback.xml` replacement via `spec.logging.LogBackRef` / `LogBackAccessRef` | NO | None |
| Deprecation: `spec.applicationDatabase.agent.logRotation` → `spec.applicationDatabase.agent.mongod.logRotation` | FUTURE | Only relevant if Braze later configures AppDB log rotation |
| Bug fix: agent journal corruption on resync (`MDB_CLEAN_JOURNAL`) | NO | We haven't seen this issue |
| Bug fix: external-domain support in connection strings | NO | Braze uses internal cluster.local, not external domains |
| Bug fix: short horizon config no longer panics | NO | Not used |
| Bug fix: project-name prefix collision causing CR creation failure | NO | We don't have name collisions |

**Net for Braze: nothing required.**

### Version 1.28.0

| Change | Affects Braze? | Action |
|---|---|---|
| Multi-cluster sharded clusters Public Preview | NO | — |
| **Automated PVC expansion** | YES (positive) | None on upgrade. Useful capability — gp3 supports expansion. Increase via `spec.persistence.*.storage` whenever needed |
| **FCV behavior change**: operator now sets FCV to *prior* MongoDB version on version upgrade. Override via `spec.featureCompatibilityVersion: "AlwaysMatchVersion"` to keep old behavior | YES (verify) | Braze sets FCV explicitly (`6.0` AppDB, `7.0` srb-test) so existing CRs are unaffected. **Action**: any future MongoDB version upgrade on a CR with omitted FCV would inherit the new behavior — document this in upgrade runbooks |
| ubi8 / ubi9 base image split | NO | Braze is non-static; ubi8 still used for non-static MongoDB <6.0.4 |
| OpsManager 8.0.0 support | NO | Braze on OM 7.0.14 |
| MongoDB 8.0.0 support | NO | Braze on 6.0 / 7.0 |
| Bug fix: init container security context | NO active impact | — |
| Bug fix: MongoDBMultiCluster validations | NO | — |

**Net for Braze: capability-add (PVC resize), one runbook note (FCV behavior on bare upgrades).**

### Version 1.29.0

| Change | Affects Braze? | Action |
|---|---|---|
| **AppDB easy resize** (built on 1.28's PVC expansion) | YES (positive) | None on upgrade. Useful for Braze's `mdb-opsmgr-db` (308 Gi) when growth needed |
| Bug fix: fractional storage size (`1.7Gi`) breaking reconciliation | NO active impact | Braze uses integer Gi values |
| **Bug fix: TLS rotation stability during StatefulSet reconciliation** | YES (positive) | None. Direct benefit — Braze runs TLS-enabled clusters and inherits the fix |

**Net for Braze: TLS rotation more reliable; AppDB resize available.**

### Version 1.30.0

| Change | Affects Braze? | Action |
|---|---|---|
| **`spec.shardOverrides` GA for single-cluster** | FUTURE | Will be the recommended way to override per-shard settings |
| **`spec.shardSpecificPodSpec` deprecated** (still works) | YES (FUTURE-ACTION) | srb-test uses `shardSpecificPodSpec` for shard 0 (16 Gi memory limit). Migrate to `shardOverrides` post-Phase-0 using upstream sample `samples/sharded_multicluster/shardSpecificPodSpec_migration.yaml`. **Not a blocker for the upgrade.** |
| Bug fix: external-domain placeholder rename for mongos (`mongodProcessDomain` → `mongosProcessDomain`) | YES (verify) | Quick grep across `braze-deployments` and `helm-charts` for `mongodProcessDomain` in any **mongos** annotation context. Likely none, but worth a 30-second check |
| Bug fix: validation of removed clusters in `clusterSpecList` | NO | Single-cluster |
| **K8s minimum bumps to 1.29** | YES (verify) | test-003 ✅. Verify Dev / Staging / Prod K8s clusters are ≥ 1.29 before this step (likely fine — most Braze EKS clusters are well above) |

**Net for Braze: one future migration to plan (`shardSpecificPodSpec`), one quick grep, one K8s version verification.**

### Version 1.31.0

| Change | Affects Braze? | Action |
|---|---|---|
| Bug fix: HTTP_PROXY / HTTPS_PROXY / NO_PROXY propagation to MongoDB agents (`MDB_PROPAGATE_PROXY_ENV=true`) | NO | Braze doesn't use HTTP proxies for OM connectivity |
| **K8s minimum bumps to 1.30** | YES (verify) | test-003 ✅. Verify Dev / Staging / Prod K8s clusters are ≥ 1.30 before this step |

**Net for Braze: K8s version verification only.**

### Version 1.32.0

| Change | Affects Braze? | Action |
|---|---|---|
| Multi-cluster sharded GA | NO | — |
| **Telemetry added (opt-out)** — collects anonymized cluster/deployment/operator data; sends weekly | YES (action) | Decide opt-in vs opt-out posture. New default values `operator.telemetry.*` appear in 1.33 chart. New RBAC verbs added to operator's ClusterRole. **Action**: align with security/legal; codify in `helm-charts/charts/mongodb-enterprise-operator/values.yaml` |
| **Sharded-cluster scaling validation**: cannot scale up + scale down different components in one CR change | YES (mild operational) | Future-proof: don't bundle scale-ups and scale-downs into the same `kubectl apply` to a sharded CR. Two separate applies if needed |
| **Bug fix: MongoDBUser status set to Updated prematurely** | YES (positive) | None. Direct fix for Braze's MongoDBUser CRs (`datadog-srb-test`, `braze-db-admin`, `srb-test-rw-user-srb-test`, etc.) |
| Bug fix: kubeconfig user/token ordering | YES (operational) | Helps multi-context kubectl interactions |
| Bug fix: multi-cluster external-access pod-to-pod connectivity | NO | Single-cluster |
| **Bug fix: SCRAM-SHA-1 vs SCRAM-SHA-256 with explicit FCV scaling** | YES (positive) | None. Braze uses SCRAM-SHA-256 with explicit FCV; inherits the fix |

**Net for Braze: telemetry decision required; otherwise inherits useful fixes.**

### Version 1.33.0

| Change | Affects Braze? | Action |
|---|---|---|
| Multi-cluster OpsManager + AppDB without service mesh | NO | — |
| New optional fields on `spec.applicationDatabase.externalAccess` | NO | — |
| Bug fix: static-architecture workloads downloading binaries unnecessarily | NO | Braze non-static |
| Bug fix: `spec.externalAccess` and `spec.mongos.clusterSpecList.externalAccess` ignored for multi-cluster | NO | — |
| **Bug fix: OpsManager resource cleanup on deletion** | YES (positive) | None. Relevant if Braze ever deletes the `mdb-opsmgr` CR; inherits the fix |
| Bug fix: AppDB monitoring hostnames in multi-cluster | NO | — |
| Bug fix: `spec.clusterSpecList.externalConnectivity` ignored | NO | — |
| **Bug fix: TLS-enabled OpsManager always expecting custom CA** | YES (verify) | test-003 OpsManager is healthy under 1.33, suggesting Braze's TLS posture didn't depend on the buggy behavior. No action expected |
| **Breaking change: `mongodb-enterprise-appdb-database-ubi` image references removed** | NO | Image was deprecated since 1.22.0; Braze isn't pulling it |

**Net for Braze: more positive fixes inherited.**

---

## 3. Helm chart values — defaults that changed

Diff of `enterprise-operator/values.yaml` between 1.26 and 1.33 (subchart defaults, not Braze wrapper):

| New default | What it does | Braze impact |
|---|---|---|
| `operator.enablePVCResize: true` (1.28) | Enables RBAC for PVC resize support | Safe to keep default; gains PVC-expansion capability |
| `operator.telemetry.collection.{clusters,deployments,operators}: {}` and `telemetry.send.frequency: 168h` (1.32) | Anonymized telemetry collection and send (weekly) | **Decision required** — opt-out vs accept default |
| `agent.version: 107.0.0.8502-1` → `108.0.2.8729-1` | Default mongodb-agent image version bump | Inherited automatically with the operator version bump |

**No values that the Braze wrapper sets in `helm-charts/charts/mongodb-enterprise-operator/values.yaml` were renamed or removed.**

---

## 4. Templates added/removed

`diff` of `enterprise-operator/templates/` between 1.26 and 1.33: **zero net file additions or removals.** Same template files. Template *content* changed for the operator Deployment (new env vars, telemetry, the webhook RBAC `lookup` gate documented separately) but no file-level surface change.

---

## 5. CRD diff summary

(See `MEKO-1.26-to-1.33-supportability-analysis` for the full evidence — repeated here briefly.)

- 5 CRDs in both versions: `mongodb`, `mongodbusers`, `mongodbmulti`, `mongodbmulticluster`, `opsmanagers`.
- Only `v1` served and stored at both endpoints.
- No `deprecated: true` / `deprecationWarning` flags on any version.
- 2,472 line additions, 200 deletions — additions are nested optional fields (multi-cluster topology, shard overrides, external access, PVC overrides). Deletions are formatting/whitespace shifts within the same field structures, not field removals.
- **No fields Braze uses were removed.**

---

## 6. Verdict — does any change restrict the direct upgrade?

**Technically: No.** No CRD breaking changes; no values renames or removals; no required configuration changes; no API version transitions; K8s minimum versions easily satisfied. Multi-cluster, telemetry, PVC resize, log rotation are all opt-in or have safe defaults.

**Operationally: three things to flag, all small:**

1. **`spec.shardSpecificPodSpec` deprecation in 1.30** — schedule a follow-up migration to `spec.shardOverrides`. Not a blocker.
2. **Telemetry default-on in 1.32** — make a posture decision (opt-in vs opt-out vs accept default) and codify in the wrapper values.
3. **K8s ≥ 1.30 minimum from MEKO 1.31** — verify Dev / Staging / Prod K8s versions at that step.

**Per the supportability conclusion** (separate analysis): even though the technical answer is "direct works," the production rollout still steps 1.26 → 1.27 → ... → 1.33 to maintain MongoDB Support coverage. This document supports that rollout by confirming each step is configuration-compatible and identifying which versions deliver Braze-relevant fixes.

---

## 7. Recommended actions checklist

| # | Action | Owner | Timing |
|---|---|---|---|
| 1 | Verify K8s ≥ 1.30 across Dev / Staging / Prod before MEKO 1.31 step | DataOps | Phase 0 prerequisite |
| 2 | Decide telemetry posture (default-on vs opt-out) and codify in wrapper values | DataOps + Security review | Phase 0 prerequisite |
| 3 | Quick grep across braze-deployments + helm-charts for `mongodProcessDomain` references in mongos contexts | DataOps | Quick verification before Phase 0 |
| 4 | Schedule `shardSpecificPodSpec` → `shardOverrides` migration for affected MongoDB CRs (srb-test confirmed; check others) | DataOps | Post-Phase-0 follow-up (not blocker) |
| 5 | Update TDR Open Question 6 resolution and Section 5 Risk table per the supportability finding (text drafted in supportability analysis) | DataOps | Pre-Dev rollout |

---

## 8. What this analysis does NOT cover

- **Supportability / sequential-vs-direct upgrade rationale.** Covered separately; conclusion is that prod must step.
- **Webhook ClusterRole orphan fix.** Covered separately in `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md`.
- **MCK migration analysis (Phase 1).** This is Phase 0 only; MCK-specific changes are covered in the TDR.
- **Per-environment Helm chart bump PRs.** Mechanical work for the rollout itself; not analytical.
- **K8s version verification for non-test clusters.** Action #1 above; user-initiated.

---

*Questions / corrections / additional concerns — leave inline comments or ping in #devops-data-team.*
