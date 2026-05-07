# MEKO → MCK Migration: Platform Engineer Walkthrough

**Audience:** Braze platform engineers · **Duration:** 25 min talk + 5 min Q&A · **Date:** 2026-05-07
**Companion reference:** `K8S-OBJECT-IMPACT-MATRIX.md` (deeper grep-friendly doc)

---

## 1. Two-phase migration in one diagram

```
PHASE 0 — Operator version walk          PHASE 1 — Operator swap
==============================           ==============================
MEKO 1.26 (today)                        MEKO 1.33 (Phase 0 complete)
   ↓ chart bump                              ↓ scale MEKO Deployment to 0
MEKO 1.27                                MEKO at 0 replicas, pods alive
   ↓ chart bump                              ↓ helm install MCK 1.8.0
MEKO 1.28 ... 1.32                       MCK reconciles existing CRs
   ↓ chart bump                              ↓ rolling restart of MongoDB pods
MEKO 1.33                                    image prefix change
                                             ↓ helm uninstall MEKO (keepResources)
                                         MCK 1.8.0 (steady state)
```

**Required**: stepwise per MongoDB documented support contract — direct jump technically works (test-003 proves it) but breaks support coverage. Sequential is non-negotiable for prod.

---

## 2. Four charts under our control

| Chart | Role | What it manages |
|---|---|---|
| `mongodb-enterprise-operator` | MEKO operator (today) | Operator pod, RBAC, webhook config |
| `mongodb-k8s-controller` | MCK operator (target) | Same shape, separate Helm release, separate names |
| `mongodb-opsmanager` | OpsManager workload | `MongoDBOpsManager` CR + 3 NetworkPolicies + Ingress |
| `mongodb-platform-clusters` | Sharded MongoDB workload | Per-cluster `MongoDB` CR + `MongoDBUser` CRs + 3 NetworkPolicies per cluster |

The **operator charts** change. The **workload charts** mostly don't — the operator-managed StatefulSets (mongos, configsrv, shards, OpsManager, AppDB, backup daemon) get rolled by MCK in Phase 1, but the chart definitions of those workloads don't move.

---

## 3. Phase 0 — what changes in K8s (single env perspective)

| K8s object | Phase 0 impact |
|---|---|
| `Deployment mongodb-enterprise-operator` (in `mongodb` namespace) | Image bumps 7 times (1.27 → 1.33) |
| Operator subchart `ClusterRole mongodb-enterprise-operator` | RBAC verbs grow over the walk (telemetry added in 1.32) |
| Operator subchart `ClusterRole mongodb-enterprise-operator-mongodb-webhook` | **Currently orphaned on test-003** — see gotcha #1 below |
| Operator `Deployment` env vars | Telemetry-related env vars added in 1.32 (`MDB_OPERATOR_TELEMETRY_*`) |
| 5 `CustomResourceDefinitions` (mongodb, opsmanagers, mongodbusers, mongodbmulti, mongodbmulticluster) | Schema **additive only**. `v1` served+stored throughout. No fields Braze uses are removed |
| Wrapper `NetworkPolicy mongodb-operator` + StorageClass `mongodb-gp3-xfs` | Unchanged |
| `MongoDBOpsManager` CR + AppDB StatefulSets | Untouched |
| `MongoDB` CRs + mongos/configsrv/shard StatefulSets + PVCs | Untouched |
| `<cluster>-state` ConfigMap (operator-managed, per cluster) | Continues to track deployment state across upgrades |

### Phase 0 gotchas

1. **Webhook ClusterRole orphan** — yesterday's `confighook` blocker. Upstream chart's `lookup` gate left the test-003 cluster with an orphaned ClusterRoleBinding pointing at a missing ClusterRole. Symptom: continuous `TLS handshake error: bad certificate` in operator logs every ~10s. Fully diagnosed in `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md`. Mitigation: wrapper-managed webhook RBAC with distinct name; lands in the chart bump for the **first** Phase 0 step.
2. **Telemetry default-on in 1.32** — opt-out via Helm values `operator.telemetry.send.frequency: ""`. **Decision needed before Phase 0 reaches 1.32.** Adds RBAC verbs to operator's ClusterRole.
3. **`spec.shardSpecificPodSpec` deprecated in 1.30** — srb-test currently uses this. Field still works under 1.33; migrate to `spec.shardOverrides` post-Phase-0 (not blocking).

---

## 4. Phase 1 — what changes in K8s

### Sequence on a single env

| Step | Action | K8s objects affected |
|---|---|---|
| A | Scale MEKO Deployment to 0 | `Deployment mongodb-enterprise-operator` replicas → 0. Pods stopped. **Existing MongoDB pods keep running** (no data plane impact). |
| B | `helm install mongodb-k8s-controller` | NEW: `ServiceAccount mongodb-kubernetes-operator`, `ClusterRole mongodb-kubernetes-operator`, `ClusterRoleBinding mongodb-kubernetes-operator`, **separate** webhook RBAC `<op>-<ns>-webhook-{cr,crb}`, ClusterRoles for `clustermongodbroles`, `pvc-resize`, `telemetry`. NEW: `Deployment mongodb-kubernetes-operator`. NEW Service, NEW NetworkPolicy from MCK wrapper. **3 NEW CRDs**: `ClusterMongoDBRole`, `MongoDBSearch`, `MongoDBCommunity` (in a new API group `mongodbcommunity.mongodb.com`). |
| C | MCK reconciles existing CRs (`MongoDB`, `MongoDBOpsManager`, `MongoDBUser`) | MCK pushes new automation config to OpsManager → image prefix flips `mongodb-enterprise-*` → `mongodb-kubernetes-*` → **rolling restart of all MongoDB pods**, StatefulSet by StatefulSet. **PVCs preserved.** Same StatefulSet/Service/PVC names. |
| D | Same-named cluster-scoped objects re-owned | `ValidatingWebhookConfiguration mdbpolicy.mongodb.com` + `Service operator-webhook:1993` get re-owned by MCK Helm release. Safe because MEKO is at 0 — no competing reconciler. |
| E | **Update `mongodb-opsmanager` chart values** | `operatorLabels.name: mongodb-enterprise-operator` → `mongodb-kubernetes-operator`. The 3 OpsManager NetworkPolicies (`mdb-opsmgr-svc`, `mdb-opsmgr-appdb`, `mdb-opsmgr-backup-daemon`) use this selector to allow operator-pod ingress on port 8080. **Without this update, MCK pods can't reach OpsManager.** |
| F | `helm uninstall mongodb-enterprise-operator` (with `keepResources: true`) | MEKO Deployment removed. CRDs preserved (shared). Wrapper NetworkPolicy + StorageClass preserved. Orphaned MEKO RBAC retained for rollback. |

### Phase 1 gotchas (5 — including newly identified)

1. **Dual reconciliation** — MEKO must be at 0 replicas BEFORE MCK installs. Both operators reconciling the same CRs simultaneously is unsafe.
2. **MCK ECR repos missing for prod regions** ⚠️ — Terraform PR `feat/mck-ecr-repos-usw2` exists for **us-west-2 development only**. Need to expand and merge for: `us-east-1`, `ap-northeast-1`, `ap-northeast-2`, `ap-southeast-2`, `ap-southeast-3`. **Production MCK rollout is blocked on this Terraform work.**
3. **MCK app missing in `braze-deployments/apps/`** ⚠️ — `mongodb-k8s-controller` masthead app doesn't exist yet. Needed before any non-test deploy.
4. **MCK Jenkins jobs missing for dev/prod** ⚠️ — only `k8s-mongodb-k8s-controller-test-deploy` exists. Dev/staging/prod Jenkins job definitions need to be added.
5. **MCK sample TLS template needs gate-verification** ⚠️ — MCK subchart includes `mongodbcommunity_cr_with_tls.yaml` (153 lines) that emits an `Issuer`, `Certificate`, and sample `MongoDBCommunity` CR. **Verify it's gated off** in our Braze MCK wrapper values; otherwise it ships unwanted resources to clusters.

---

## 5. What is NOT touched (data preservation)

✅ PVC data (mongos/configsrv/shard/AppDB) — preserved  
✅ Secret contents (admin passwords, datadog credentials) — preserved  
✅ Ingress URL + cert-manager certs — preserved  
✅ OpsManager database content — preserved  
✅ Automation history in OpsManager — preserved  
✅ Sharded data on disk — preserved

The migration moves the operator process; it does not move data.

---

## 6. Engineering asks — please weigh in

1. **Webhook ClusterRole naming**: Distinct (`<release>-<ns>-webhook`) vs upstream-style (`mongodb-enterprise-operator-mongodb-webhook`)? Trade-off in `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md`.
2. **Telemetry posture for 1.32**: Opt-out company-wide or accept default opt-in?
3. **`operatorLabels.name` cutover for `mongodb-opsmanager`**: Single PR or staggered per env? Impact: NetworkPolicy selector for OpsManager port-8080 ingress.
4. **MCK sample TLS template gate**: Confirm it's disabled (or recommend disabling) in our MCK wrapper values before any non-test deploy.

---

## 7. Reference docs

- **TDR-v2** (`TDR-MEKO-to-MCK-Migration-v2.md`) — strategy + per-env rollout plan
- **Change analysis** (`MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md`) — per-version feature impact on Braze single-cluster setup
- **Webhook fix** (`PHASE0-WEBHOOK-CLUSTERROLE-FIX.md`) — yesterday's confighook blocker
- **K8s impact matrix** (`K8S-OBJECT-IMPACT-MATRIX.md`) — exhaustive grep-friendly companion to this walkthrough
- **Retrace plan** (`DEMO-MEKO-to-MCK-Retrace-Plan.md`) — step-by-step demo runbook (predates sequential decision; needs revision)

---

## 8. Top of mind for this group

| Concern | Surface |
|---|---|
| NetworkPolicy selectors that depend on operator pod labels | `mongodb-opsmanager` chart, all 3 NPs — Phase 1 critical |
| ClusterRole/ClusterRoleBinding orphans | MEKO subchart `lookup` gate — Phase 0 issue |
| New CRDs that ship by default | MCK adds 3 (ClusterMongoDBRole, MongoDBSearch, MongoDBCommunity) — verify we want all of them |
| ECR pull-through caches per region | MCK Terraform — production blocker |
| Image prefix change (`mongodb-enterprise-*` → `mongodb-kubernetes-*`) | Triggers rolling restart of every MongoDB pod in Phase 1 |
| `keepResources: true` semantics | What MEKO uninstall leaves behind, what MCK adopts |

**Comments → leave inline or in #devops-data-team. Will incorporate into TDR-v3 before the development rollout.**
