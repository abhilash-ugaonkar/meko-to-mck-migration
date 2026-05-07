# MEKO → MCK Migration: K8s Object Impact Matrix

**Companion to:** `PLATFORM-ENGR-WALKTHROUGH.md` · **Audience:** Platform engineers (grep-friendly reference)
**Last validated:** 2026-05-07 against feat branches `rc-meko-upgrade-1-26-to-1-33`, `feat/mck-operator-migration`, `feat/mck-ecr-repos-usw2`

This document enumerates every Kubernetes object emitted (or operator-managed) by the four charts under our control, marks each with its Phase 0 and Phase 1 impact, and lists the gotchas + invariants. Engineers should grep for the resource type, name pattern, or chart they care about.

**Legend**

| Phase 0 | Phase 1 |
|---|---|
| ✅ unchanged | ✅ unchanged |
| 🔄 image bump | 🔄 ownership transfer |
| ⚠️ schema additive | 🔧 values update needed |
| 🔧 RBAC add | 🆕 new resource (MCK-side) |
| 🐛 known gotcha | ❌ removed (MEKO-side after uninstall) |

---

## 1. Chart: `mongodb-enterprise-operator` (MEKO wrapper)

`/Users/Abhilash.Ugaonkar/Documents/GIT-BRAZE/helm-charts/charts/mongodb-enterprise-operator/`

### 1a. Wrapper templates (Braze-owned)

| Resource | Name | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `NetworkPolicy` | `mongodb-operator` | ✅ unchanged | ❌ removed (after uninstall) | wrapper template at `templates/networkpolicy.yaml` |
| `StorageClass` | `mongodb-gp3-xfs` (loop) | ✅ unchanged | 🔧 ownership annotation needed | `keepResources: true` leaves SC behind; MCK takes ownership requires re-annotate |

### 1b. Subchart `enterprise-operator` (upstream MongoDB)

| Resource | Name template | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `ServiceAccount` | `mongodb-enterprise-operator` | ✅ | ❌ removed | created from `templates/operator-sa.yaml` |
| `ClusterRole` | `mongodb-enterprise-operator` | 🔧 RBAC add | ❌ removed | telemetry verbs added in 1.32 |
| `ClusterRoleBinding` | `mongodb-enterprise-operator` | ✅ | ❌ removed | |
| `Role` (per watched ns) | `mongodb-enterprise-operator` | ✅ | ❌ removed | |
| `RoleBinding` (per watched ns) | `mongodb-enterprise-operator` | ✅ | ❌ removed | |
| `ClusterRole` (webhook) | `mongodb-enterprise-operator-mongodb-webhook` | 🐛 orphan on test-003 | ❌ removed | gated by `lookup`; orphan documented in `gotcha_meko_133_webhook_clusterrole_rename.md` |
| `ClusterRoleBinding` (webhook) | `mongodb-enterprise-operator-mongodb-webhook-binding` | 🐛 references missing CR | ❌ removed | 498-day-old orphan on test-003 |
| `Service` (webhook) | `operator-webhook` (port 1993) | ✅ | 🔄 re-owned by MCK release | same name in MCK chart |
| `ValidatingWebhookConfiguration` | `mdbpolicy.mongodb.com` | ⚠️ CA bundle drift on each operator restart | 🔄 re-owned by MCK release | failurePolicy: Ignore (cosmetic noise on Phase 0) |
| `Deployment` | `mongodb-enterprise-operator` | 🔄 image bump 7× | ❌ removed | image: `quay/mongodb/mongodb-enterprise-operator-ubi:1.27 → 1.33` |
| `ConfigMap` | `secret-configuration` | ✅ | ❌ removed | from `templates/secret-config.yaml` |
| `ConfigMap` | `mongodb-enterprise-operator-member-list` (in multi-cluster) | ✅ | ❌ removed | not used in our single-cluster setup |
| `ServiceAccount` | `mongodb-enterprise-appdb` | ✅ | 🔄 replaced by MCK's `mongodb-kubernetes-appdb` | MCK creates equivalent |

### 1c. CRDs (5 — shared with MCK; Helm release neutral via `keepResources: true`)

| CRD | Served | Stored | Phase 0 | Phase 1 |
|---|---|---|---|---|
| `mongodb.mongodb.com` | v1 | v1 | ⚠️ schema additive | ✅ |
| `opsmanagers.mongodb.com` | v1 | v1 | ⚠️ schema additive | ✅ |
| `mongodbusers.mongodb.com` | v1 | v1 | ⚠️ schema additive | ✅ |
| `mongodbmulti.mongodb.com` | v1 | v1 | ⚠️ schema additive | ✅ (n/a — single-cluster) |
| `mongodbmulticluster.mongodb.com` | v1 | v1 | ⚠️ schema additive | ✅ (n/a — single-cluster) |

CRD changes 1.26 → 1.33: 2,472 line additions (nested optional fields), 200 deletions (whitespace shifts only). No fields Braze uses are removed. See `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` Section 6.

---

## 2. Chart: `mongodb-k8s-controller` (MCK wrapper)

`/Users/Abhilash.Ugaonkar/Documents/GIT-BRAZE/helm-charts/charts/mongodb-k8s-controller/`

### 2a. Wrapper templates (Braze-owned)

| Resource | Name | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `NetworkPolicy` | `{{ .Release.Name }}` | n/a | 🆕 new | uses `.Release.Name` (vs MEKO's hardcoded `mongodb-operator`) |
| `StorageClass` | (gated by `createStorageClasses`) | n/a | 🆕 new (gated) | safer than MEKO's unconditional loop |

### 2b. Subchart `mongodb-kubernetes` 1.8.0 (upstream MongoDB)

| Resource | Name template | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `ServiceAccount` | `mongodb-kubernetes-operator` | n/a | 🆕 new | distinct prefix from MEKO |
| `ClusterRole` | `mongodb-kubernetes-operator` | n/a | 🆕 new | base operator RBAC (`operator-roles-base.yaml`) |
| `ClusterRoleBinding` | `mongodb-kubernetes-operator` | n/a | 🆕 new | |
| `Role` / `RoleBinding` (per watched ns) | `mongodb-kubernetes-operator` | n/a | 🆕 new | |
| `ClusterRole` (webhook) | `<op>-<ns>-webhook-cr` | n/a | 🆕 new | **NO `lookup` gate** — namespaced naming avoids collision |
| `ClusterRoleBinding` (webhook) | `<op>-<ns>-webhook-crb` | n/a | 🆕 new | |
| `ClusterRole` (clustermongodbroles) | `<op>-<ns>-cluster-mongodb-role` | n/a | 🆕 new (gated by `enableClusterMongoDBRoles`, default `true`) | for new ClusterMongoDBRole CRD |
| `ClusterRole` (pvc-resize) | `<op>-pvc-resize` | n/a | 🆕 new (gated by `enablePVCResize`, default `true`) | for PVC-resize support added in 1.28 |
| `ClusterRole` (telemetry) | `<op>-cluster-telemetry` | n/a | 🆕 new (gated) | telemetry data collection |
| `Service` | `operator-webhook` (port 1993) | n/a | 🔄 same name as MEKO | safe — MEKO at 0 during Phase 1 |
| `ValidatingWebhookConfiguration` | `mdbpolicy.mongodb.com` | n/a | 🔄 same name as MEKO | re-owned; safe |
| `Deployment` | `mongodb-kubernetes-operator` | n/a | 🆕 new | image: `quay/mongodb/mongodb-kubernetes:1.8.0` |
| `ConfigMap` | `secret-configuration` | n/a | 🆕 new | |
| `ServiceAccount` | `mongodb-kubernetes-appdb` | n/a | 🆕 new | parallel to MEKO's `mongodb-enterprise-appdb` |
| `Issuer`, `Certificate`, `MongoDBCommunity` (sample) | from `mongodbcommunity_cr_with_tls.yaml` | n/a | ⚠️ **gate-verification needed** | 153-line sample template; ensure disabled in Braze wrapper values |

### 2c. CRDs added by MCK (3 NEW vs MEKO)

| CRD | API Group | Default-installed | Notes |
|---|---|---|---|
| `clustermongodbroles.mongodb.com` | mongodb.com | yes (gated) | new role abstraction |
| `mongodbsearch.mongodb.com` | mongodb.com | yes | for MongoDB Search workload |
| `mongodbcommunity.mongodbcommunity.mongodb.com` | mongodbcommunity.mongodb.com | yes | community-edition workload — **likely not used by Braze** |

5 shared CRDs (mongodb, opsmanagers, mongodbusers, mongodbmulti, mongodbmulticluster) inherited from prior MEKO state.

---

## 3. Chart: `mongodb-opsmanager` (OpsManager workload)

`/Users/Abhilash.Ugaonkar/Documents/GIT-BRAZE/helm-charts/charts/mongodb-opsmanager/`

### 3a. Chart-emitted

| Resource | Name template | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `MongoDBOpsManager` CR | `mdb-opsmgr` | ✅ | ✅ — same CR, MCK now reconciles | spec unchanged |
| `Secret` | `mdb-opsmgr-admin-secret` | ✅ | ✅ | admin credentials |
| `Secret` | `mdb-opsmgr-s3-credentials` (if `backup.enabled`) | ✅ | ✅ | |
| `Secret` | `datadog-creds` (if `enableDatadogMetrics`) | ✅ | ✅ | shared across `mongodb` namespace |
| `NetworkPolicy` | `mdb-opsmgr-svc` | ✅ | 🔧 **operatorLabels selector update** | port 8080 ingress; **selects MEKO pod labels today** |
| `NetworkPolicy` | `mdb-opsmgr-appdb` | ✅ | 🔧 **operatorLabels selector update** | port 27017, 4949 |
| `NetworkPolicy` | `mdb-opsmgr-backup-daemon` | ✅ | 🔧 **operatorLabels selector update** | port 8080 |
| `PodDisruptionBudget` | `mdb-opsmgr-svc` (minAvailable 1) | ✅ | ✅ | |
| `PodDisruptionBudget` | `mdb-opsmgr-backup-daemon` (minAvailable 1) | ✅ | ✅ | |
| `PodDisruptionBudget` | `mdb-opsmgr-db` (minAvailable ceil(N/2)) | ✅ | ✅ | |
| `Ingress` | templated (cert-manager `letsencrypt`) | ✅ | ✅ | URL + cert preserved |

### 3b. Operator-managed (out of chart, rendered from `MongoDBOpsManager` CR)

| Resource | Name | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `StatefulSet` | `mdb-opsmgr` (3 replicas) | ✅ | 🔄 image prefix flip → rolling restart | OpsManager 7.0.14 |
| `StatefulSet` | `mdb-opsmgr-db` (3 replicas, AppDB) | ✅ | 🔄 image prefix flip → rolling restart | featureCompatibilityVersion 6.0/7.0 |
| `StatefulSet` | `mdb-opsmgr-backup-daemon` (1 replica, prod only) | ✅ | 🔄 image prefix flip → rolling restart | **STS spec issue pre-existing — see gotchas** |
| `Service` | headless services per StatefulSet | ✅ | ✅ | |
| `PVC` | `mongodb-versions` and AppDB PVCs | ✅ | ✅ | data preserved |
| `Secret` (operator-managed) | TLS certs (`mdb-opsmgr-cert`, `app-db-cert`, `braze-opsmgr-cert`, `new-opsmgr-cert`) | ✅ | ✅ | |

### 3c. Critical Phase 1 update — `operatorLabels`

In every per-env `mongodb-opsmanager` values file, the `operatorLabels.name` and `operatorLabels.instance` keys feed the NetworkPolicy `podSelector` for ingress from operator pods. **During Phase 1**:

```yaml
# BEFORE (MEKO)
operatorLabels:
  name: mongodb-enterprise-operator
  instance: mongodb-enterprise-operator

# AFTER (MCK)
operatorLabels:
  name: mongodb-kubernetes-operator
  instance: mongodb-kubernetes-operator
```

Without this update, MCK pods cannot reach OpsManager on port 8080 → all reconciles fail. **Coordinate this values change to land in the same masthead deploy as the MCK install** (Phase 1 step E).

---

## 4. Chart: `mongodb-platform-clusters` (Sharded MongoDB workload)

`/Users/Abhilash.Ugaonkar/Documents/GIT-BRAZE/helm-charts/charts/mongodb-platform-clusters/`

### 4a. Chart-emitted (per cluster `<cluster>` defined in values)

| Resource | Name template | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `MongoDB` CR | `<cluster>` (e.g., `platform`, `srb-test`) | ✅ | ✅ — MCK reconciles | spec unchanged |
| `MongoDBUser` CR | `braze-db-admin-<cluster>` | ✅ | ✅ | admin user |
| `MongoDBUser` CR | `datadog-<cluster>` | ✅ | ✅ | Datadog scraping user |
| `MongoDBUser` CR (custom) | `<username>-<cluster>` | ✅ | ✅ | per `customUsers` map |
| `ConfigMap` | `opsmanager-configuration-<cluster>` | ✅ | ✅ | OpsManager URL + orgId |
| `Secret` | `mongodb-braze-db-admin-password-<cluster>` | ✅ | ✅ | admin password |
| `Secret` | `mongodb-<cluster>-<custom-user>-password` | ✅ | ✅ | per custom user |
| `NetworkPolicy` | `mongodb-<cluster>-clusters-mongos` | ✅ | ✅ | targets `app: <cluster>-svc` (operator-rendered pod labels — unchanged in Phase 1) |
| `NetworkPolicy` | `mongodb-<cluster>-clusters-configsrv` | ✅ | ✅ | targets `app: <cluster>-cs` |
| `NetworkPolicy` | `mongodb-<cluster>-clusters-shard` | ✅ | ✅ | targets `app: <cluster>-sh`; **egress includes OpsManager port 8080** |
| `PodDisruptionBudget` | `mongodb-<cluster>-clusters-mongos` | ✅ | ✅ | minAvailable from values |
| `PodDisruptionBudget` | `mongodb-<cluster>-clusters-configsrv` | ✅ | ✅ | minAvailable ceil(N/2) |
| `PodDisruptionBudget` | `mongodb-<cluster>-clusters-shard-<i>` (per shard) | ✅ | ✅ | |
| `Job` (post-install hook, optional) | `<release>-sdm-<revision>` | ✅ | ✅ | SDM integration via dplat-api |

### 4b. Operator-managed (out of chart, rendered from `MongoDB` CR)

| Resource | Name | Phase 0 | Phase 1 | Notes |
|---|---|---|---|---|
| `StatefulSet` (mongos) | `<cluster>-svc` | ✅ | 🔄 image prefix flip → rolling restart | replicas = `mongosCount` |
| `StatefulSet` (configsrv) | `<cluster>-cs` | ✅ | 🔄 image prefix flip → rolling restart | replicas = `configServerCount` |
| `StatefulSet` (per shard) | `<cluster>-sh-<i>` | ✅ | 🔄 image prefix flip → rolling restart | replicas per shard = `mongodsPerShardCount` |
| `Service` (headless) | `<cluster>-svc`, `<cluster>-cs`, `<cluster>-sh` | ✅ | ✅ | name preserved |
| `PVC` | `data-<pod>`, `journal-<pod>`, `logs-<pod>` per pod | ✅ | ✅ | **data preserved** |
| `ConfigMap` | `<cluster>-state` | ⚠️ persists across CR delete | ⚠️ persists across CR delete | see `gotcha_meko_state_configmap_persists_across_delete.md` |

### 4c. Variants (per env) — scope reminder

`mongodb-platform-clusters` has **30+ named variants** across 7 masthead targets. Each variant deploys to a different namespace via `helmOverride.namespace`:

| Target | Variants | Namespace pattern |
|---|---|---|
| test | base, jmackey-test, arsh-test, srb-test, mdb-versions-test, srbaltl-test, mdb-upgrade, pod-spread-test, hanz-test, geetha-test1 | `mongodb` |
| dev (us-east-1) | us01, plati-us01, restore-us01, gpt-at-braze-us01 | `mongodb`, `mongodb-us01` |
| prod-id-01 | platform-id01, generic-users-id01 | `mongodb-id01` |
| prod-aus-01 | platform-au01, generic-users-au01 | `mongodb-au01` |
| prod-us-east-10 | platform-us10, catalogs-us10, generic-users-us10, user-extras-us10, restore-us10 | `mongodb-us10` |
| prod-jp-01 | platform-jp01, generic-users-jp01 | `mongodb-jp01` |
| prod-kr-01 | platform-kr01, generic-users-kr01, user-extras-kr01 | `mongodb-kr01` |

**Phase 1 must reconcile every variant.** MCK's `watchNamespace` must match the per-env value (e.g., `mongodb,mongodb-us10` for prod us-east-10).

---

## 5. Critical operational invariants (data preservation)

| Concern | Preserved in Phase 0? | Preserved in Phase 1? |
|---|---|---|
| MongoDB data on PVCs (mongos/configsrv/shards) | ✅ | ✅ — pods restart, PVCs reattach |
| OpsManager AppDB data (`mongodb-versions`, AppDB PVCs) | ✅ | ✅ |
| Backup daemon S3 contents | ✅ | ✅ |
| Admin/datadog/custom user passwords | ✅ | ✅ — Secrets untouched |
| OpsManager TLS certs (`mdb-opsmgr-cert` etc.) | ✅ | ✅ |
| Ingress URL + cert-manager certs | ✅ | ✅ |
| OpsManager automation history | ✅ | ✅ — automation config updated in place |

The migration moves the operator process; it does not move data.

---

## 6. Gotchas table (cross-references)

| # | Gotcha | Phase | Reference |
|---|---|---|---|
| 1 | Webhook ClusterRole orphan (lookup gate) | 0 | `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md` · memory: `gotcha_meko_133_webhook_clusterrole_rename.md` |
| 2 | Telemetry default-on in 1.32 | 0 | `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` §3 (Version 1.32) |
| 3 | `spec.shardSpecificPodSpec` deprecation in 1.30 | 0 (deferred) | `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` §3 (Version 1.30) |
| 4 | K8s ≥ 1.30 minimum from MEKO 1.31 | 0 | `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` §7 |
| 5 | Sequential upgrade required for Support | 0 | memory: `gotcha_meko_sequential_upgrade_required.md` |
| 6 | Dual reconciliation if MEKO not at 0 | 1 | `TDR-MEKO-to-MCK-Migration-v2.md` §5 Risk row |
| 7 | StorageClass ownership annotation post-uninstall | 1 | TDR §5 Risk row |
| 8 | `<cluster>-state` ConfigMap survives CR delete | 1 | memory: `gotcha_meko_state_configmap_persists_across_delete.md` |
| 9 | **OpsManager NetworkPolicy `operatorLabels` cutover** | 1 | newly identified — see §3c above |
| 10 | **MCK ECR repos missing for prod regions** | 1 prereq | branch `feat/mck-ecr-repos-usw2` — us-west-2 only today |
| 11 | **MCK app missing in `braze-deployments/apps/`** | 1 prereq | newly identified |
| 12 | **MCK Jenkins jobs missing for dev/prod** | 1 prereq | only `k8s-mongodb-k8s-controller-test-deploy` exists |
| 13 | **MCK sample TLS template needs gate-verification** | 1 | `mongodbcommunity_cr_with_tls.yaml` (153 lines) |
| 14 | Backup daemon STS forbidden-spec issue | pre-existing | TDR §5 Risk row |

---

## 7. Per-environment footprint

| Env | MEKO target | OpsManager target | Clusters target | Variants count | Cluster K8s version |
|---|---|---|---|---|---|
| test (us-west-2) | ✅ `test` | ✅ `test` | ✅ `test` | 10 | 1.33 (verified) |
| dev (us-east-1) | ✅ `development` | ✅ `development` | ✅ `development` | 4 | needs verification ≥ 1.30 |
| prod ap-southeast-3 (id-01) | ✅ `production-id-01` | ✅ `production-id-01` | ✅ `production-id-01` | 2 | needs verification ≥ 1.30 |
| prod ap-southeast-2 (aus-01) | ✅ `production-aus-01` | ✅ `production-aus-01` | ✅ `production-aus-01` | 2 | needs verification ≥ 1.30 |
| prod us-east-1 (us-10) | ✅ `production-us-east-10` | ✅ `production-us-east-10` | ✅ `production-us-10` | 5 | needs verification ≥ 1.30 |
| prod ap-northeast-1 (jp-01) | ✅ `production-jp-01` | ✅ `production-jp-01` | ✅ `production-jp-01` | 2 | needs verification ≥ 1.30 |
| prod ap-northeast-2 (kr-01) | ✅ `production-kr-01` | ✅ `production-kr-01` | ✅ `production-kr-01` | 3 | needs verification ≥ 1.30 |

---

## 8. Quick reference — chart, app, Jenkins, ECR per component

| Component | Helm chart | braze-deployments app | Jenkins (test/dev/prod) | ECR (prod regions) |
|---|---|---|---|---|
| MEKO operator | `mongodb-enterprise-operator` v0.2.1 | `mongodb-enterprise-operator` | ✅ all 3 | ✅ all 5 |
| MCK operator | `mongodb-k8s-controller` v0.3.0-rc1 | ❌ **MISSING** | ⚠️ test only | ⚠️ us-west-2 dev only |
| OpsManager | `mongodb-opsmanager` v0.8.0 | `mongodb-opsmanager` | ✅ all 3 | ✅ all 5 (uses MEKO image set today; MCK image set when migrated) |
| Sharded clusters | `mongodb-platform-clusters` v0.17.0 | `mongodb-platform-clusters` | ✅ all 3 | ✅ all 5 (uses MEKO image set today; MCK image set when migrated) |

---

*Validated 2026-05-07. Re-validate before Dev rollout if any branch advances.*
