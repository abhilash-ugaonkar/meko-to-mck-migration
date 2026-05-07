# TDR: Migration from MongoDB Enterprise Kubernetes Operator (MEKO) to MongoDB Controllers for Kubernetes (MCK)

| Field | Value |
|---|---|
| **Author** | Abhilash Ugaonkar |
| **Team** | Data Platforms / DataOps |
| **Date** | 2026-04-07 |
| **Status** | Test-003 Pilot Complete — Development pending |
| **Slack Channel** | #devops-data-team |
| **PagerDuty** | DataOps |

---

## Revision History

| Version | Date | Author | Changes |
|---|---|---|---|
| v1 | 2026-04-07 | Abhilash Ugaonkar | Initial TDR — test-003 pilot complete |
| v2 | 2026-04-17 | Abhilash Ugaonkar | Kamaji review response: explicit Phase 0 gate in procedure and rollout (Issue 1); replaced remote `kubectl apply` CRD step with declarative Helm `crds/` approach (Issue 2); clarified per-environment `watchNamespace` scoping — chart default `*` is overridden in braze-deployments per environment (Issue 3); added behavioral compatibility matrix backed by test-003 evidence (Issue 4); expanded rollback to cover control-plane resource state (Issue 5); added post-cutover control-plane validation commands and active reconcile proof (Issue 6); resolved Open Question 6 |

---

## Executive Summary

Braze currently runs MongoDB Enterprise Kubernetes Operator (MEKO) v1.26.0 to manage MongoDB clusters on Kubernetes. MongoDB has announced end-of-support for the MEKO product line, replacing it with the unified **MongoDB Controllers for Kubernetes (MCK)** operator. This TDR outlines the rationale, technical approach, and phased rollout plan for migrating Braze's MongoDB operator infrastructure from MEKO v1.26.0 to MCK v1.8.0.

**The migration is a two-phase process:**

- **Phase 0 (Prerequisite):** Upgrade the existing MEKO operator from v1.26.0 to v1.33.0. MongoDB's official migration guide requires MEKO v1.33 as the mandatory starting point before transitioning to MCK. This intermediate upgrade must be completed and validated across all environments before Phase 1 begins.
- **Phase 1 (Migration):** Deploy MCK v1.8.0 as a new, isolated Helm release (`mongodb-k8s-controller`) alongside — not replacing — the existing chart. MEKO is scaled to zero, MCK takes ownership of all existing CRDs, and MEKO is decommissioned after validation.

The migration is low-risk at the CRD level: MCK uses the same `mongodb.com` API group and schemas as MEKO, meaning no changes to MongoDB cluster definitions (`MongoDB`, `OpsManager`, `MongoDBUser`) are required. However, the `mongodb-opsmanager` chart required a NetworkPolicy fix (already implemented) — its ingress rule had hardcoded MEKO operator pod labels that would have blocked MCK operator ↔ OpsManager communication. This has been resolved by making the operator labels values-driven.

The rollout follows Braze's standard progressive deployment model (Test → Dev → Staging → Production) with defined validation gates at each phase.

---

## Table of Contents

1. [Background — Current State](#1-background--current-state)
2. [Why — Problem Statement & Motivation](#2-why--problem-statement--motivation)
3. [How — Technical Migration Plan](#3-how--technical-migration-plan)
4. [Rollout Strategy](#4-rollout-strategy)
5. [Risk Assessment](#5-risk-assessment)
6. [Rollback Plan](#6-rollback-plan)
7. [Success Criteria & Validation](#7-success-criteria--validation)
8. [Open Questions](#8-open-questions)
9. [References](#9-references)

---

## 1. Background — Current State

### 1.1 MongoDB on Kubernetes at Braze

Braze's MongoDB infrastructure on Kubernetes is managed through three interconnected Helm charts, maintained in the internal `helm-charts` repository:

| Chart | Braze Version | Upstream | Purpose |
|---|---|---|---|
| `mongodb-enterprise-operator` | 0.2.1 | `enterprise-operator:1.26.0` | Kubernetes operator that reconciles MongoDB CRDs (MEKO — being replaced) |
| `mongodb-opsmanager` | 0.9.3 | OpsManager 7.0.14 | Ops Manager instance for automation, monitoring, and backup |
| `mongodb-platform-clusters` | 0.24.1 | MongoDB 6.0.20-ent | Platform-managed MongoDB replica sets and sharded clusters |
| `mongodb-k8s-controller` *(new)* | 0.1.0 | `mongodb-kubernetes:1.8.0` | MCK operator — new isolated chart, replaces `mongodb-enterprise-operator` |

#### Dependency Chain

```
Jenkins Pipeline
    └── Helm Deploy (via Masthead)
            ├── mongodb-enterprise-operator (MEKO v1.26.0)  ← being decommissioned
            │     Watches namespaces per environment
            │     Reconciles: MongoDB, OpsManager, MongoDBUser CRDs
            │
            ├── mongodb-k8s-controller (MCK v1.8.0)  ← new
            │     Replaces MEKO, same CRD ownership
            │     Reconciles: MongoDB, OpsManager, MongoDBUser CRDs
            │
            ├── mongodb-opsmanager (OpsManager 7.0.14)
            │     OpsManager app database: MongoDB 6.0.20-ent (3 members)
            │     Manages automation agents on MongoDB clusters
            │     NetworkPolicy updated to accept traffic from MCK operator pod labels
            │
            └── mongodb-platform-clusters (MongoDB 6.0.20-ent)
                  Sharded clusters and replica sets
                  Managed by OpsManager automation agents
                  No changes required — no direct coupling to operator pod
```

### 1.2 Current Helm Chart Configuration

**`mongodb-enterprise-operator/Chart.yaml`** (current — MEKO):
```yaml
appVersion: "1.26.0"
dependencies:
  - name: enterprise-operator
    version: "1.26.0"
    repository: https://mongodb.github.io/helm-charts
```

**`mongodb-k8s-controller/Chart.yaml`** (new — MCK):
```yaml
appVersion: "1.8.0"
dependencies:
  - name: mongodb-kubernetes
    version: "1.8.0"
    repository: https://mongodb.github.io/helm-charts
```

### 1.3 Impact Analysis: Other Charts

A critical finding from implementation analysis — not all three charts are equally impacted:

#### `mongodb-opsmanager` — Required Fix (Already Implemented)

The `mongodb-opsmanager` NetworkPolicy contained a hardcoded ingress rule allowing port 8080 traffic only from pods with MEKO-specific labels:

```yaml
# BEFORE — hardcoded MEKO operator labels (migration blocker)
podSelector:
  matchLabels:
    app.kubernetes.io/component: controller
    app.kubernetes.io/instance: mongodb-enterprise-operator
    app.kubernetes.io/name: mongodb-enterprise-operator
```

MCK operator pods use different labels (`mongodb-kubernetes-operator`). Without this fix, OpsManager would silently block all reconciliation traffic from the MCK operator, causing the operator to be unable to manage MongoDB resources.

**Fix implemented (chart v0.9.3):** The operator pod selector labels are now values-driven:

```yaml
# AFTER — values-driven, configurable per operator version
podSelector:
  matchLabels:
    app.kubernetes.io/component: controller
    app.kubernetes.io/instance: {{ .Values.operatorLabels.instance }}
    app.kubernetes.io/name: {{ .Values.operatorLabels.name }}
```

```yaml
# values.yaml default — set to MCK labels
operatorLabels:
  name: mongodb-kubernetes-operator
  instance: mongodb-kubernetes-operator
```

To roll back to MEKO, change both values to `mongodb-enterprise-operator`.

#### `mongodb-platform-clusters` — No Changes Required

This chart only creates `mongodb.com/v1` CRDs (`MongoDB`, `MongoDBUser`) — the same API group and schema used by both MEKO and MCK. Its NetworkPolicy rules target the OpsManager service (`mdb-opsmgr-svc`) directly, not the operator pod. MCK will automatically take over management of these resources after the operator swap with zero changes to this chart.

### 1.4 Why Braze Has Been on MEKO v1.26.0

MEKO v1.26.0 was deployed when Braze's Kubernetes clusters were running an older version that fell within MongoDB's support matrix at that time. Subsequent MEKO versions required newer Kubernetes cluster versions that Braze's infrastructure had not yet adopted. **The underlying Kubernetes clusters have now been upgraded to a version that is within the support matrix for MCK v1.8.0**, removing the blocker that kept Braze on v1.26.0.

### 1.5 MongoDB Operator History

MongoDB has historically maintained two separate Kubernetes operators:

- **MEKO (MongoDB Enterprise Kubernetes Operator)** — proprietary, enterprise-only, manages OpsManager-backed MongoDB deployments.
- **MCO (MongoDB Community Operator)** — open-source (Apache 2.0), community MongoDB deployments only.

In 2024, MongoDB merged both operators into a single product:

- **MCK (MongoDB Controllers for Kubernetes)** — unified open-source (Apache 2.0) operator supporting both Community and Enterprise MongoDB, including full OpsManager integration.

---

## 2. Why — Problem Statement & Motivation

### 2.1 MEKO End-of-Support

MongoDB has announced end-of-support for the MEKO product line. With MEKO reaching end-of-life in the coming months, remaining on the current version exposes Braze to the following risks:

| Risk | Impact |
|---|---|
| No security patches for MEKO | Unpatched CVEs in the operator binary could compromise cluster management |
| No bug fixes | Operator reconciliation failures with no vendor path to resolution |
| No MongoDB support | Incidents involving the operator cannot be escalated to MongoDB support |
| Incompatibility drift | Future Kubernetes API deprecations will not be addressed in MEKO |

### 2.2 MCK as the Designated Successor

MCK is the official, supported path forward designated by MongoDB:

- **Same API group**: `mongodb.com` — existing MongoDB, OpsManager, and MongoDBUser custom resources require no changes.
- **Open-source**: Apache 2.0 license — community contributions, public issue tracker, and transparent development.
- **Actively maintained**: MongoDB is investing in MCK as the single operator going forward.
- **Unified support**: One operator manages both Community and Enterprise MongoDB, simplifying the operational model.

### 2.3 New Capabilities in MCK v1.8.0

Beyond remediation of the EOL risk, MCK v1.8.0 unlocks capabilities unavailable in MEKO v1.26.0:

| Feature | MEKO v1.26.0 | MCK v1.8.0 |
|---|---|---|
| OIDC Authentication | No | Yes (v1.2.0+) |
| ClusterMongoDBRole CRD | No | Yes (v1.2.0+) — reusable roles across namespaces |
| MongoDB Search | No | Yes (v1.1.0+) |
| PVC Auto-Resize | No | Yes |
| Multi-cluster management | Limited | Yes (MongoDBMultiCluster CRD) |
| Open Source (Apache 2.0) | No | Yes |
| Community MongoDB support | No | Yes |

### 2.4 Kubernetes Version Alignment

Braze's Kubernetes clusters have been upgraded, and the current cluster versions are within the support matrix for MCK v1.8.0 (which requires `>=1.16`). This is the same K8s version requirement that was blocking previous MEKO upgrades — that blocker is now resolved.

---

## 3. How — Technical Migration Plan

### 3.1 CRD Compatibility Analysis

MCK uses the **same API group and CRD schemas** as MEKO for all Enterprise resources Braze uses:

| CRD Kind | API Group | MEKO v1.26.0 | MCK v1.8.0 | Action Required |
|---|---|---|---|---|
| `MongoDB` | `mongodb.com` | Yes | Yes | None — same schema |
| `OpsManager` | `mongodb.com` | Yes | Yes | None — same schema |
| `MongoDBUser` | `mongodb.com` | Yes | Yes | None — same schema |
| `MongoDBMultiCluster` | `mongodb.com` | No | Yes | New CRD (additive, not used by Braze today) |
| `ClusterMongoDBRole` | `mongodb.com` | No | Yes | New CRD (additive) |
| `MongoDBSearch` | `mongodb.com` | No | Yes | New CRD (additive) |
| `MongoDBCommunity` | `mongodbcommunity.mongodb.com` | No | Yes | New CRD (additive) |

**Key takeaway**: All existing custom resources (`MongoDB`, `OpsManager`, `MongoDBUser`) survive the upgrade without modification. MCK adds new CRDs; it does not remove or break existing ones.

#### Behavioral Compatibility — Evidence from test-003 Pilot

Schema-level compatibility alone is not sufficient to declare low risk for a controller migration. The following table documents the behavioral aspects verified during the test-003 pilot (2026-04-10):

| Aspect | Evidence |
|---|---|
| Webhook validation/defaulting | MCK registers a `ValidatingWebhookConfiguration` for the same `mongodb.com` API groups. In test-003: MCK's webhook replaced MEKO's cleanly after MEKO was scaled to 0. No rejected CR updates or admission failures were observed post-cutover. |
| Finalizers | No operator-set finalizers are present on Braze's MongoDB CRs. Resources are deleted by removing the CR directly. No behavioral change between MEKO and MCK in this area. |
| Status semantics (`phase: Running`) | Identical between MEKO and MCK. test-003: all 6 clusters (`geetha-test1`, `hanz-test`, `mdb-upgrade-test`, `platform`, `srb-test`, `srbaltl-test`) reached `Running` phase under MCK with zero spec changes required. |
| Reconciliation / agent images | MCK uses the same OpsManager automation agent model as MEKO. On first MCK reconcile, agent sidecar images are updated from `mongodb-enterprise-*` to `mongodb-kubernetes-*` prefix — an expected, non-disruptive rolling update. |
| OpsManager compatibility | OpsManager 7.0.14 is within the MCK v1.8.0 support matrix. test-003: all automation agents reconnected and showed as Active in the OpsManager UI after handoff to MCK. |
| CR fields used by Braze | `MongoDB`: `spec.members`, `spec.version`, `spec.shardCount`, `spec.mongosCount`, `spec.maxIncomingConnections` — all reconciled correctly. `MongoDBUser`: `spec.roles` field works correctly; pre-existing OpsManager role gaps surfaced as errors but were not caused by the migration. `OpsManager`: backup daemon StatefulSet spec issue is pre-existing and unrelated to MCK. |
| Active reconciliation proof | MCK applied `mongosCount` 2→3 within 49 seconds and `maxIncomingConnections` 3000→2500 via OpsManager automation in test-003 — confirming MCK has active ownership, not just pod-level health. |

> See also Open Question 2 (Resolved): "No MEKO-specific features found. All CRs reconcile cleanly under MCK v1.8.0."

### 3.2 New Chart Approach — Isolated Deployment

Rather than updating the existing `mongodb-enterprise-operator` chart in place (which would risk Helm resource name collisions and make rollback harder), a **new separate chart and app** have been created:

| | MEKO (existing) | MCK (new) |
|---|---|---|
| Helm chart | `helm-charts/charts/mongodb-enterprise-operator/` | `helm-charts/charts/mongodb-k8s-controller/` |
| Braze app | `braze-deployments/apps/mongodb-enterprise-operator/` | `braze-deployments/apps/mongodb-k8s-controller/` |
| Helm release name | `mongodb-enterprise-operator` | `mongodb-k8s-controller` |
| Upstream dependency | `enterprise-operator:1.26.0` | `mongodb-kubernetes:1.8.0` |
| Sub-chart values key | `enterprise-operator:` | `mongodb-kubernetes:` |

This isolates MEKO and MCK into separate Helm releases with no shared resource ownership, enabling clean parallel-run capability and independent rollback.

### 3.3 Phase 0: Mandatory Prerequisite — Upgrade MEKO 1.26.0 → 1.33.0

> ⚠️ **This is a hard requirement from MongoDB's official migration guide.** MCK migration is only supported from MEKO v1.33. Skipping this step and jumping directly from v1.26.0 to MCK is not a supported upgrade path.

**What this involves for Braze:**

1. Update `helm-charts/charts/mongodb-enterprise-operator/Chart.yaml`:
   - Dependency: `enterprise-operator: "1.26.0"` → `"1.33.0"`
   - `appVersion`: `"1.26.0"` → `"1.33.0"`, bump chart `version`
2. Update `braze-deployments/apps/mongodb-enterprise-operator/values/cdv.yaml` with v1.33 image names and agent version
3. Update `braze-deployments/apps/mongodb-enterprise-operator/config/config.yaml` chart version
4. Deploy progressively via Jenkins → Masthead: **test → development → staging → production**
5. Validate all `MongoDB`, `OpsManager`, `MongoDBUser` CRs reach `Running` phase at v1.33 before proceeding to Phase 1

> **Note on upgrade path (Open Question 6 — Resolved):** MEKO 1.26→1.33 is an operator-only upgrade with no CRD changes across that version range. A direct jump from 1.26 to 1.33 is supported and was validated during the test-003 pilot preparation. No intermediate version stops are required.

### 3.4 Phase 1: MCK Migration — Per-Environment Procedure

The following steps are performed once per environment, in order. **Phase 0 must be fully complete and validated across all environments before beginning Phase 1 on any environment.**

---

#### Pre-Flight Gate: Confirm Phase 0 Complete

Before executing any Phase 1 step on a given environment, verify MEKO is at v1.33.0:

```bash
kubectl get deployment mongodb-enterprise-operator -n mongodb \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
# Expected output must contain: 1.33.0
```

Also confirm all CRs are healthy before starting:

```bash
kubectl get mongodb,opsmanagers,mongodbusers -A
# All resources must be in Running/OK phase before proceeding
```

---

#### Step 1 — Pre-flight snapshot

Before any changes, capture the current state of all MongoDB resources:

```bash
kubectl get mongodb,opsmanagers,mongodbusers -A -o yaml \
  > pre-migration-snapshot-$(date +%Y%m%d)-<env>.yaml
```

Store this file as the rollback reference for the cluster state.

Additional pre-flight checks:
- [ ] **Phase 0 gate passed** — MEKO confirmed at v1.33.0 (see Pre-Flight Gate above)
- [ ] All MongoDB CRs are in `Running` phase before starting
- [ ] OpsManager is healthy and all automation agents are connected
- [ ] `mongodb-opsmanager` chart v0.9.3 is deployed (NetworkPolicy fix)

---

#### Step 2 — Scale MEKO to 0 replicas

Prevents MEKO and MCK from running in parallel and competing for CRD ownership.

> **MongoDB clusters are not affected.** They run on OpsManager automation agents, not the operator process. Data continues serving traffic during this window.

**Via Masthead (preferred — auditable):** Temporarily add to the `mongodb-enterprise-operator` app values for the target environment:
```yaml
enterprise-operator:
  operator:
    replicas: 0
```
Deploy via Jenkins → Masthead. Revert this value after MCK is confirmed healthy.

**Verify:**
```bash
kubectl get deployment mongodb-enterprise-operator -n mongodb
# DESIRED should be 0, READY should be 0
```

---

#### Step 3 — Multi-cluster steps

**Not applicable for Braze.** Braze deploys one operator instance per cluster environment. There is no kubectl MongoDB plugin, member cluster configuration, or cross-cluster RBAC to manage. Skip this step entirely.

---

#### Step 4 — CRD Installation (Declarative — via Helm `crds/` directory)

MCK CRDs are managed declaratively. The CRD manifests are committed to `helm-charts/charts/mongodb-k8s-controller/crds/` — copied from the upstream MCK repo at the pinned version used by the chart (v1.0.1 validated migration entry point). Helm automatically installs all files in the `crds/` directory during `helm install` and never deletes them on `helm uninstall`.

**No manual `kubectl apply` is required or should be performed.** The CRDs are installed as part of Step 6 (MCK Helm install).

The CRD manifests committed to the chart are:
```
crds/
├── mongodb.com_clustermongodbroles.yaml
├── mongodb.com_mongodb.yaml
├── mongodb.com_mongodbmulticluster.yaml
├── mongodb.com_mongodbsearch.yaml
├── mongodb.com_mongodbusers.yaml
├── mongodb.com_opsmanagers.yaml
└── mongodbcommunity.mongodb.com_mongodbcommunity.yaml
```

This approach is auditable: CRD manifests are version-controlled in the `helm-charts` repo alongside the chart version that requires them, providing full provenance and change history.

**Post-install verification** (run after Step 6):
```bash
# Confirm new MCK CRDs landed
kubectl get crds | grep mongodbcommunity
# Confirm existing mongodb.com CRDs are preserved
kubectl get crds | grep mongodb.com
# Should show: mongodb, mongodbmulticlusters, mongodbusers, opsmanagers, etc.
```

---

#### Step 5 — Deploy the updated `mongodb-opsmanager` chart

The opsmanager NetworkPolicy fix (chart v0.9.3) must be live before MCK starts up, since MCK begins reconciling OpsManager immediately on first startup.

**What to do:**
- Update `braze-deployments/apps/mongodb-opsmanager/config/config.yaml`: version `"0.8.0"` → `"0.9.3"`
- Deploy via Jenkins → Masthead
- Verify OpsManager pod remains healthy after NetworkPolicy update

---

#### Step 6 — Deploy MCK (`mongodb-k8s-controller` app)

> ⚠️ **Do not reuse MEKO Helm values** (official warning). Resource name collisions will prevent the migration from succeeding. This is why Braze created a separate `mongodb-k8s-controller` chart and app rather than updating the existing one in place.

**Pre-deployment:**
```bash
# Pull mongodb-kubernetes-1.8.0.tgz and generate Chart.lock
cd helm-charts/charts/mongodb-k8s-controller
helm dependency update .
```

**Deploy via Jenkins → Masthead** using the `mongodb-k8s-controller` app.

On startup, MCK will:
1. Create a new `mongodb-kubernetes-operator` Deployment (separate from the scaled-down MEKO Deployment)
2. Create new RBAC resources prefixed `mongodb-kubernetes-operator-`
3. Register a `ValidatingWebhookConfiguration` — taking over from MEKO's webhook
4. Install CRDs from the chart's `crds/` directory (see Step 4)
5. Scan all watched namespaces and begin reconciling existing `MongoDB`, `OpsManager`, and `MongoDBUser` CRs

---

#### Step 7 — Wait for reconciliation and validate

MCK picks up all existing CRs and applies updated sidecar images using the new `mongodb-kubernetes-` image prefix (replacing `mongodb-enterprise-` prefixed images from MEKO).

> ⚠️ **This triggers a rolling restart of all MongoDB pods** across all watched namespaces. Plan your maintenance window accordingly. With `maxConcurrentReconciles: 1` (Braze default), reconciliation is sequential — one resource at a time. For environments with multiple namespaces (`mongodb`, `mongodb-us10`, `mongodb-jp01`, etc.) containing sharded clusters, allow **30–60 minutes** for full reconciliation.

**Validation commands:**
```bash
# All CRs should reach Running/OK phase
kubectl get mongodb -A
kubectl get opsmanagers -A
kubectl get mongodbusers -A

# Confirm MCK operator pod is running
kubectl get pods -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator

# Confirm MEKO pod is still at 0 replicas
kubectl get deployment mongodb-enterprise-operator -n mongodb

# Confirm MCK operator version
kubectl get deployment mongodb-kubernetes-operator -n mongodb \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
# Expected: quay.io/mongodb/mongodb-kubernetes:1.8.0
```

Also verify:
- OpsManager web UI is accessible and reports all clusters as healthy
- Datadog metrics for MongoDB clusters continue flowing without gaps
- No PagerDuty alerts triggered

---

#### Step 8 — Remove old MEKO assets

Only perform after Step 7 validation passes for the environment.

```bash
# Remove MEKO Helm release (deployment, RBAC, webhook)
helm uninstall mongodb-enterprise-operator -n mongodb
```

In `braze-deployments/apps/mongodb-enterprise-operator/app.yaml`, remove or comment out the target entry for the migrated environment.

> **Keep the chart and app directories in git** — do not delete yet. They serve as rollback reference until all environments are migrated and the migration is declared complete.

---

### 3.5 Operator Scope — watchNamespace Configuration

The MCK Helm chart default for `watchNamespace` is `"*"`. However, this default is **overridden per-environment** in `braze-deployments/apps/mongodb-k8s-controller/values/<env>/<region>/values.yaml`, identical to the pattern used by MEKO today. The effective scope for all production and development environments is explicitly namespace-scoped:

| Environment | Cluster | watchNamespace (effective) |
|---|---|---|
| test / us-west-2 | k8s.test-003.t-usw-2.braze.com | `*` (single-purpose test cluster; only `mongodb` namespace present) |
| development / us-east-1 | — | `mongodb,mongodb-us01` |
| production / us-east-1 | k8s.cluster-010.p-use-1.braze.com | `mongodb,mongodb-us10` |
| production / ap-northeast-1 | — | `mongodb,mongodb-jp01` |
| production / ap-northeast-2 | — | `mongodb,mongodb-kr01` |
| production / ap-southeast-2 | — | `mongodb,mongodb-aus01` |
| production / ap-southeast-3 | — | `mongodb,mongodb-id01` |

MCK's per-environment scoping mirrors MEKO's existing values exactly — this migration introduces no change in operator blast radius. The test environment uses `*` because it is a single-purpose cluster where only the `mongodb` namespace exists and is DataOps-controlled.

---

## 4. Rollout Strategy

The migration is a two-phase programme. **Phase 0 (MEKO 1.33 upgrade) must be complete and validated across all environments before Phase 1 begins on any environment.**

```
Phase 0: MEKO 1.26.0 → 1.33.0 (prerequisite — all environments)
    ↓
⛔ GATE: All environments confirmed at MEKO v1.33.0 with all CRs healthy
    ↓

Phase 1 per environment (repeat Steps 1–8 above):
    Test
    ↓ (1-week soak)
    Development
    ↓ (3-day soak)
    Staging
    ↓ (3-day soak + backup validation)
    Production
    ✓ (maintenance window, incident response on standby)
```

### Phase 0 — MEKO Upgrade to v1.33.0

**Goal**: Satisfy the mandatory MCK migration prerequisite across all environments.

| Task | Owner | Notes |
|---|---|---|
| Update `Chart.yaml` + `cdv.yaml` for MEKO 1.33 | DataOps | Update dependency version and image names |
| Run `helm dependency update` | DataOps | Pull `enterprise-operator-1.33.0.tgz` |
| Deploy to test | DataOps | Validate all CRs healthy |
| Deploy to development | DataOps | Validate all CRs healthy |
| Deploy to staging | DataOps | Validate all CRs healthy |
| Deploy to production | DataOps | Validate all CRs healthy |
| **⛔ GATE** | DataOps | All environments confirmed at v1.33.0 before proceeding to Phase 1 |

### Phase 1 — Pre-Migration Preparation

**Goal**: All chart changes ready and validated before first cluster migration.

| Task | Status | Notes |
|---|---|---|
| New `mongodb-k8s-controller` Helm chart created | ✅ Done | `helm-charts/charts/mongodb-k8s-controller/` |
| New `mongodb-k8s-controller` Braze app created | ✅ Done | `braze-deployments/apps/mongodb-k8s-controller/` |
| `mongodb-opsmanager` NetworkPolicy made values-driven | ✅ Done | Chart bumped to v0.9.3 |
| New branches created in both repos | ✅ Done | `feat/mck-operator-migration` |
| Fill in `<AWS_ACCOUNT_ID>` placeholders | ⏳ Pending | ap-northeast-2, ap-southeast-2, ap-southeast-3 |
| Run `helm dependency update` for new chart | ⏳ Pending | Generates `Chart.lock` |
| Helm template dry-run validation | ⏳ Pending | `helm template` to verify rendered manifests |

### Phase 1 — Test Environment ✅ Complete (2026-04-10)

**Goal**: First live MCK deployment; validate operator behavior against real clusters.

| Validation Criteria | Result |
|---|---|
| MCK operator pod running | ✅ `Running`, 0 restarts |
| All MongoDB CRs reconciled | ✅ All 6 clusters `Running` under MCK |
| OpsManager healthy | ✅ Running (backup daemon StatefulSet issue is pre-existing, non-blocking) |
| Operator change validated | ✅ `mongosCount` 2→3 and `maxIncomingConnections` 3000→2500 applied by MCK within seconds |
| MEKO scaled to 0 | ✅ `mongodb-enterprise-operator` deployment at 0 replicas |
| StorageClass ownership transferred | ✅ `mongodb-gp3-xfs` annotated to `mongodb-k8s-controller` |
| Known issues (non-blocking) | ⚠️ `braze_readonly_role2` missing for hanz-test and srb-test — needs OpsManager UI fix |

**Soak period**: 1 week before promoting to Development. Test-003 pilot started 2026-04-10.

### Phase 1 — Development Environment

Same validation criteria as Test. **Soak period**: 3 days.

### Phase 1 — Staging Environment

| Additional Validation | Expected Result |
|---|---|
| Backup operations | Complete successfully (if enabled) |
| Sharded cluster reconciliation | Mongos, config servers, shards all healthy |
| PagerDuty alerts | None triggered within 24 hours |

**Soak period**: 3 days before promoting to Production.

### Phase 1 — Production Environment

| Task | Notes |
|---|---|
| Schedule maintenance window | Coordinate with Data Platforms and stakeholders; allow 60-minute window per environment for rolling restart |
| Incident response on standby | DataOps on-call engineer available during deployment |
| Deploy via Masthead | Use `--atomic` on Helm upgrade for auto-rollback on timeout |
| 24-hour active monitoring | Watch Datadog dashboards and OpsManager post-deploy |

---

## 5. Risk Assessment

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| MEKO 1.33 upgrade causes regression | **Low** | **High** | Phase 0 follows same progressive test→dev→staging→production rollout. MEKO 1.26→1.33 is a supported sequential upgrade with no CRD changes. |
| CRD schema breaking change | **Low** | **High** | MCK uses the same `mongodb.com` API group; existing CRs are unchanged. Verified against MCK CRD definitions. Dev validation gates before production. |
| OpsManager blocks MCK operator traffic | **Resolved** | **High** | NetworkPolicy in `mongodb-opsmanager` was hardcoded to MEKO pod labels. Fixed in chart v0.9.3 — labels are now values-driven and set to MCK defaults. |
| OpsManager incompatibility with MCK | **Low** | **High** | OpsManager 7.0.14 is within the supported range for MCK v1.8.0. Validated in dev/test before staging promotion. |
| Rolling restart causes MongoDB downtime | **Low** | **Medium** | MongoDB clusters use replica sets — rolling restarts are non-disruptive for reads/writes. Sharded clusters have mongos for routing continuity. Schedule production window during low-traffic hours. |
| ValidatingWebhookConfiguration conflict | **Low** | **Medium** | MEKO is scaled to 0 (Step 2) before MCK is installed (Step 6). MCK registers the webhook cleanly with no competing process. |
| Helm resource name collision | **None** | **High** | Mitigated by design — new chart (`mongodb-k8s-controller`) creates an entirely separate Helm release with no shared resource names. |
| `Chart.lock` dependency resolution failure | **Low** | **Low** | Run `helm dependency update` locally before committing. CI should validate the lock file. |
| ECR repos not pre-created | **Confirmed** | **High** | MCK uses different image names (`mongodb-kubernetes-*`). Repos must be Terraform-provisioned before deploy. Nodes cannot auto-create ECR repos. Raise ECR Terraform PR alongside each environment's MCK deploy PR. |
| Dual reconciliation during coexistence | **Confirmed** | **High** | MCK has no label/annotation-based ownership filtering. With `watchNamespace` scoped to environment namespaces, MCK reconciles all MongoDB CRs in those namespaces immediately — including MEKO-owned ones. Both operators running simultaneously is unsafe. Scale MEKO to 0 immediately after MCK pod is Running. Do not run both operators in parallel longer than necessary. |
| Pre-existing OpsManager role mismatches surface | **Confirmed** | **Low** | MCK surfaces `MongoDBUser` reconciliation errors for roles missing in OpsManager. These were pre-existing but previously silent. Audit all MongoDBUser CRs against OpsManager custom roles before migrating each environment. |
| StorageClass ownership annotation not updated after MEKO uninstall | **Confirmed** | **Medium** | `helm uninstall` with `keepResources: true` leaves MEKO's ownership annotation on the StorageClass. Must manually `kubectl annotate` before re-enabling `createStorageClasses: true`. |
| OpsManager Backup Daemon StatefulSet immutable spec | **Confirmed** | **Low** | MCK attempts to update immutable StatefulSet fields on the backup daemon. Backup pod continues running. Fix: delete and recreate the StatefulSet in a maintenance window to allow MCK to apply clean spec. |

---

## 5a. Test-003 Pilot Findings

The test-003 pilot was completed on **2026-04-10**. MCK v1.8.0 was deployed to `k8s.test-003.t-usw-2.braze.com` alongside MEKO v1.33.0, MEKO was scaled to 0, and all 6 clusters were verified Running under MCK. The following is a complete account of every issue encountered during the pilot.

### Summary

| # | Issue | Severity | Pre-existing? | Fixed? |
|---|---|---|---|---|
| 1 | RC build LAST_SUCCESSFUL_COMMIT poisoning (rc1–rc3) | Medium | No | Yes — branch recreated |
| 2 | Dependency tarballs not committed | High | No | Yes — tarballs committed to `charts/` |
| 3 | NetworkPolicy name collision | High | No | Yes — `{{ .Release.Name }}` used |
| 4 | StorageClass name collision | High | No | Yes — `createStorageClasses` flag added |
| 5 | ImagePullBackOff — ECR repos missing | High | No | Yes — Terraform PR merged |
| 6 | Dual reconciliation — MCK has no label filtering | High | No (by design) | Yes — MEKO scaled to 0 |
| 7 | Pre-existing OpsManager role errors | Low | Yes | Partial — hanz-test and srb-test roles need creation in OpsManager UI |
| 8 | OpsManager Backup Daemon StatefulSet immutable spec | Low | Yes | Not yet — backup daemon continues running |
| 9 | StorageClass ownership annotation after MEKO uninstall | Medium | No | Yes — `kubectl annotate` applied, `createStorageClasses: true` set |

### Key Finding: MCK Has No Label-Based Ownership Filtering

This is the most important architectural finding from the pilot and differs from what MongoDB's migration docs imply.

**Finding:** MCK v1.8.0 has no mechanism to selectively reconcile only "its own" clusters. The only scoping mechanism is `operator.watchNamespace`. With the environment-specific `watchNamespace` values in place, MCK immediately starts reconciling every MongoDB CR in the watched namespaces — including those previously managed by MEKO.

**Implication for production migration:** There is no "gradual cluster-by-cluster handoff" possible. The migration must be an atomic swap: scale MEKO to 0, MCK takes over all clusters simultaneously. The window between scaling MEKO to 0 and MCK completing reconciliation is safe (agents continue running their last automation config), but plan accordingly — each environment should be migrated as a whole, not cluster by cluster.

**Implication for the rollout plan:** Steps 2 and 6 of the migration procedure (scale MEKO to 0, then install MCK) must remain in that order. Installing MCK before scaling MEKO to 0 — even briefly — results in dual reconciliation. This was observed in the test-003 pilot: MCK started reconciling all 5 clusters within seconds of startup.

### test-003 Validation Results

```
kubectl get mdb -n mongodb (post-migration)
NAME               PHASE     VERSION      TYPE             AGE
geetha-test1       Running   7.0.30-ent   ShardedCluster   39d
hanz-test          Running   7.0.30-ent   ShardedCluster   122d
mdb-upgrade-test   Running   7.0.21-ent   ShardedCluster   297d
platform           Running   6.0.20-ent   ShardedCluster   297d
srb-test           Running   7.0.30-ent   ShardedCluster   15d
srbaltl-test       Running   7.0.21-ent   ShardedCluster   186d
```

MCK operator change validation (geetha-test1):
- `mongosCount` changed from 2 → 3: new pod `geetha-test1-mongos-2` created within seconds ✅
- `maxIncomingConnections` changed from 3000 → 2500: OpsManager automation config updated ✅
- Cluster returned to `Running` phase after reconciliation ✅

---

## 6. Rollback Plan

The rollback strategy is non-destructive at every stage.

### Phase 0 Rollback (MEKO 1.33 → 1.26)

If the MEKO 1.33 upgrade causes issues on any environment:

```bash
# Roll back to previous MEKO release
helm history mongodb-enterprise-operator -n mongodb
helm rollback mongodb-enterprise-operator <previous-revision> -n mongodb
```

Alternatively, revert `config/config.yaml` to the previous chart version and redeploy via Masthead.

### Phase 1 Rollback (MCK → MEKO)

If MCK deployment fails or validation does not pass:

**Step 1:** Uninstall MCK:
```bash
helm uninstall mongodb-k8s-controller -n mongodb
```

**Step 2:** Scale MEKO back to 1 replica:
```bash
# Remove the replicas: 0 override and redeploy via Masthead
# Or manually:
kubectl scale deployment mongodb-enterprise-operator --replicas=1 -n mongodb
```

**Step 3:** Revert `mongodb-opsmanager` NetworkPolicy to MEKO labels:
```yaml
# In braze-deployments app values for the environment:
operatorLabels:
  name: mongodb-enterprise-operator
  instance: mongodb-enterprise-operator
```
Deploy `mongodb-opsmanager` v0.9.3 with these values — no chart version change needed.

### Control-Plane State After MCK Rollback

Helm rollback restores the operator pod and Deployment, but control-plane resources outside Helm's scope require explicit verification. The table below documents the state of each resource category after `helm uninstall mongodb-k8s-controller` and what is needed for MEKO to resume ownership:

| Resource | State After `helm uninstall mongodb-k8s-controller` | Action Required |
|---|---|---|
| `ValidatingWebhookConfiguration` (MCK) | Removed by Helm uninstall. | None — MCK webhook is gone. |
| `ValidatingWebhookConfiguration` (MEKO) | Preserved — MEKO was scaled to 0, not uninstalled. Its webhook config remains in-cluster. | Scale MEKO back to 1 → MEKO re-registers its webhook automatically on startup. |
| Cluster RBAC (`mongodb-kubernetes-operator-*`) | Removed by Helm uninstall. | None — MEKO RBAC (`mongodb-enterprise-operator-*`) was preserved by `keepResources: true` and was never removed. |
| Shared CRDs (`mongodb.com_*.yaml`) | Never removed — Helm never deletes CRDs on uninstall. | None — MEKO resumes reconciling existing CR state immediately. |
| MCK-only CRDs (`MongoDBMultiCluster`, `ClusterMongoDBRole`, `MongoDBSearch`, `MongoDBCommunity`) | Remain in cluster — MEKO ignores them. | Optional cleanup after confirming rollback stability: `kubectl delete crd mongodbmulticlusters.mongodb.com clustermongodbroles.mongodb.com mongodbsearches.mongodb.com mongodbcommunity.mongodbcommunity.mongodb.com` |
| OpsManager NetworkPolicy | MCK's NetworkPolicy removed. MEKO's original `mongodb-operator` NetworkPolicy was preserved by `keepResources: true`. | Set `operatorLabels.name/instance: mongodb-enterprise-operator` in opsmanager app values and redeploy chart v0.9.3 — one Masthead deploy. |
| StorageClass annotation | If `createStorageClasses: true` was active and annotation was transferred to MCK, StorageClass is still present but owned by MCK release (now deleted). | Re-annotate to MEKO before scaling MEKO back: `kubectl annotate storageclass mongodb-gp3-xfs meta.helm.sh/release-name=mongodb-enterprise-operator meta.helm.sh/release-namespace=mongodb --overwrite` |

> **Rollback validation:** After scaling MEKO back to 1, verify it resumes reconciliation by watching `kubectl get mongodb -A -w` for 5 minutes. All clusters should remain in `Running` phase. MEKO resuming ownership after MCK rollback was validated during the test-003 pilot — MEKO confirmed to pick up all 6 clusters cleanly after being scaled from 0 → 1.

### Data Safety

MongoDB cluster data is stored in AWS EBS persistent volumes, **not** in operator state. The operator does not own MongoDB data — it only manages Kubernetes resources that describe the desired cluster topology. Rolling back the operator does not affect MongoDB data or cluster availability.

---

## 7. Success Criteria & Validation

### Functional Criteria

- [ ] Phase 0: All environments running MEKO v1.33.0 with all CRs healthy
- [ ] MCK operator pod is `Running` with 0 restarts post-deployment
- [ ] All `MongoDB` CRs report `Running` phase: `kubectl get mongodb -A`
- [ ] All `OpsManager` CRs report healthy state: `kubectl get opsmanagers -A`
- [ ] All `MongoDBUser` CRs reconcile successfully: `kubectl get mongodbusers -A`
- [ ] OpsManager web UI is accessible and reports all clusters as healthy
- [ ] Datadog metrics for MongoDB platform clusters continue flowing without gaps
- [ ] No PagerDuty alerts triggered within 24 hours of deployment
- [ ] MEKO Helm release cleanly uninstalled post-validation

### Operator Version Verification

```bash
# Confirm MCK operator version is 1.8.0
kubectl get deployment mongodb-kubernetes-operator \
  -n mongodb \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
# Expected: quay.io/mongodb/mongodb-kubernetes:1.8.0
```

### Post-Cutover Control-Plane Validation

Surface-level checks (pod Running, CR status, UI health) are necessary but not sufficient. The following control-plane checks must also pass before declaring the migration successful for an environment:

```bash
# 1. Confirm MCK webhook is registered
kubectl get validatingwebhookconfigurations | grep mongodb
# Expected: an entry for mongodb-kubernetes-operator-xxx is present

# 2. Check operator error rate in the first 15 minutes post-cutover
kubectl logs -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator \
  --since=15m | grep -Ec "ERROR|reconcil.*failed"
# Acceptable: only pre-existing OpsManager role errors (braze_readonly_role2 for hanz-test/srb-test)
# Not acceptable: new errors unrelated to known pre-existing issues

# 3. Confirm no admission failures
kubectl get events -n mongodb \
  --field-selector reason=FailedCreate \
  --sort-by=.lastTimestamp | tail -20
# Expected: no new FailedCreate events after MCK startup

# 4. Confirm reconcile queue drains — no cluster should stay in Pending > 5 min
kubectl get mongodb -A -w
# Observe for 5 minutes; all clusters should stabilize in Running phase

# 5. Active ownership proof — make one safe spec change on a non-critical cluster
# e.g. bump maxIncomingConnections by 1, verify MCK applies within 60 seconds
kubectl patch mongodb <non-critical-cluster> -n mongodb \
  --type=merge -p '{"spec":{"additionalMongodConfig":{"net.maxIncomingConnections": 2501}}}'
kubectl get mongodb <non-critical-cluster> -n mongodb -o jsonpath='{.status.phase}'
# Expected: returns to Running after change; revert to original value after verification
```

> **test-003 active ownership baseline:** MCK applied `mongosCount` 2→3 within 49 seconds and `maxIncomingConnections` 3000→2500 via OpsManager automation. Pod `Running` state alone was not accepted as proof of active reconciliation — a live spec change was required to confirm MCK ownership.

### Negative Criteria (Non-Regression)

- No increase in MongoDB cluster failover events in OpsManager
- No degradation in OpsManager automation agent connectivity
- No StorageClass provisioning failures
- No increase in MongoDB-related Datadog alert volume

---

## 8. Open Questions

| # | Question | Owner | Status |
|---|---|---|---|
| 1 | What is the exact MEKO EOL date? Should be confirmed with MongoDB support to set the final deadline for production migration. | DataOps | Open |
| 2 | Are there any MongoDB clusters using MEKO-specific features that may not have 1:1 parity in MCK v1.8.0? (e.g., specific OpsManager agent configuration flags) | DataOps | **Resolved (test-003)** — No MEKO-specific features found. All CRs (`MongoDB`, `OpsManager`, `MongoDBUser`) reconcile cleanly under MCK v1.8.0 with no schema changes required. |
| 3 | Should the Braze wrapper chart be renamed from `mongodb-enterprise-operator` to align with MCK naming? | DataOps / Platform | **Resolved** — New separate chart `mongodb-k8s-controller` created. Old chart kept intact for rollback. |
| 4 | Is there a requirement to upgrade OpsManager (currently 7.0.14) as part of this migration, or is it treated as a separate initiative? | DataOps | Open — OpsManager 7.0.14 is compatible with MCK v1.8.0. Upgrade is a separate initiative and not a blocker for MCK migration. |
| 5 | What are the AWS account IDs for ECR mirrors in ap-northeast-2, ap-southeast-2, ap-southeast-3? Required to complete the per-environment values files for `mongodb-k8s-controller`. | DataOps | Open — placeholders in prod values files; account IDs needed before dev/staging/prod deployments. |
| 6 | What is the expected MEKO v1.26.0 → v1.33.0 upgrade path — can Braze jump directly to 1.33, or are there intermediate version steps required? | DataOps | **Resolved** — MEKO 1.26→1.33 is an operator-only upgrade with no CRD changes across that version range. A direct jump from 1.26 to 1.33 is supported and was validated during test-003 pilot preparation. No intermediate version stops are required. |
| 7 | ECR Terraform PRs for remaining 6 production regions — need to be raised before MCK is deployed to those regions. | DataOps | Open — us-west-2 (test) done. Remaining: `braze-p-use-1-10/us-east-1`, `braze-prod/us-east-1`, `braze-p-apse-2/ap-southeast-2`, `braze-production-01-apse-3/ap-southeast-3`, `braze-production-01-apne-1/ap-northeast-1` (needs pull-through cache too), `braze-production-01-apne-2/ap-northeast-2` (needs pull-through cache too). |
| 8 | Pre-existing OpsManager roles `braze_readonly_role2@hanz_test` and `braze_readonly_role2@srb_test` missing — MongoDBUser reconciliation blocked. | DataOps | Open — must be created in OpsManager UI before dev migration. |
| 9 | OpsManager Backup Daemon StatefulSet immutable spec fix — requires deleting and recreating the StatefulSet. | DataOps | Open — backup daemon continues running; schedule StatefulSet recreation in a maintenance window. |

---

## 9. References

| Resource | Link / Path |
|---|---|
| MongoDB MCK Migration Guide (MEKO → MCK) | https://www.mongodb.com/docs/kubernetes/current/tutorial/migrate-to-mck/ |
| MCK Helm Chart Repository | https://mongodb.github.io/helm-charts |
| MCK Release Notes | https://github.com/mongodb/mongodb-kubernetes/releases |
| MCK v1.8.0 Support Matrix | https://www.mongodb.com/docs/kubernetes/current/reference/support-matrix/ |
| Braze MEKO Helm Chart (existing) | `helm-charts/charts/mongodb-enterprise-operator/` |
| Braze MCK Helm Chart (new) | `helm-charts/charts/mongodb-k8s-controller/` |
| Braze MEKO App (existing) | `braze-deployments/apps/mongodb-enterprise-operator/` |
| Braze MCK App (new) | `braze-deployments/apps/mongodb-k8s-controller/` |
| Braze OpsManager Helm Chart | `helm-charts/charts/mongodb-opsmanager/` |
| Braze Platform Clusters Helm Chart | `helm-charts/charts/mongodb-platform-clusters/` |
| Local MCK Repository | `/new_mongodb_kubernetes_repo/mongodb-kubernetes/` |
| Migration Runbook (detailed ops guide) | `braze-deployments/docs/operations/meko-to-mck-migration.md` |

---

*This document is maintained by the Braze Data Platforms / DataOps team. For questions or feedback, reach out on Slack: #devops-data-team.*
