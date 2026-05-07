# Kamaji Review Response: MEKO to MCK Migration TDR

**TDR:** MEKO to MCK Upgrade  
**Review date:** 2026-04-17  
**Respondent:** Abhilash Ugaonkar (Data Platforms / DataOps)  
**Full revised TDR:** `TDR-MEKO-to-MCK-Migration-v2.md`

This document addresses each of the 6 actionable issues raised in the Kamaji design review. For each issue: the concern, our response, and where to find the detail in v2.

---

## Issue 1 (High) — Migration sequence is internally inconsistent about the MEKO 1.33 prerequisite

> **Reviewer concern:** The summary states MEKO 1.33 is a mandatory prerequisite, but the step-by-step procedure jumps directly to MCK without a distinct Phase 0 gate. Teams could follow the procedure and bypass the prerequisite.

**Response: Resolved.**

The procedure in v2 (Section 3.4) now opens with an explicit **Pre-Flight Gate** that must pass before any Phase 1 step begins:

```bash
kubectl get deployment mongodb-enterprise-operator -n mongodb \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
# Output must contain: 1.33.0
```

The rollout diagram in Section 4 now includes a hard ⛔ GATE row between Phase 0 and Phase 1: *"All environments confirmed at MEKO v1.33.0 with all CRs healthy before proceeding."*

Additionally, Open Question 6 is resolved: MEKO 1.26→1.33 is an operator-only upgrade with no CRD changes. A direct jump to 1.33 is supported — no intermediate version stops required.

---

## Issue 2 (High) — CRD changes via ad hoc `kubectl apply` from a remote URL

> **Reviewer concern:** Step 3 instructs `kubectl apply -f https://mongodb.github.io/...`. This mutates cluster-scoped CRDs outside Helm, weakens provenance and SOX-style auditability, and can drift from the deployed chart version.

**Response: Resolved — CRDs are already managed declaratively.**

The MCK Helm chart includes a `crds/` directory with all CRD manifests copied from the upstream MCK repo at the pinned version used by the chart. Helm automatically installs these on `helm install` and never deletes them on `helm uninstall`. **No manual `kubectl apply` is needed or should be performed.**

```
helm-charts/charts/mongodb-k8s-controller/crds/
├── mongodb.com_clustermongodbroles.yaml
├── mongodb.com_mongodb.yaml
├── mongodb.com_mongodbmulticluster.yaml
├── mongodb.com_mongodbsearch.yaml
├── mongodb.com_mongodbusers.yaml
├── mongodb.com_opsmanagers.yaml
└── mongodbcommunity.mongodb.com_mongodbcommunity.yaml
```

CRD manifests are version-controlled alongside the chart that requires them — full provenance and change history via git. Step 4 in v2 reflects this and has been renamed to *"CRD Installation (Declarative — via Helm `crds/` directory)"*.

---

## Issue 3 (Medium) — Operator configured to watch all namespaces without justification

> **Reviewer concern:** Both current and proposed values use `watchNamespace: "*"`. No justification or blast-radius analysis is provided.

**Response: Resolved — `"*"` is the chart default only; it is overridden per-environment.**

The chart default `watchNamespace: "*"` is overridden in `braze-deployments/apps/mongodb-k8s-controller/values/<env>/<region>/values.yaml` for every environment, identical to the pattern used by MEKO today. The effective scope is explicitly namespace-scoped:

| Environment | watchNamespace (effective) |
|---|---|
| test / us-west-2 | `*` (single-purpose test cluster; only `mongodb` namespace present) |
| development / us-east-1 | `mongodb,mongodb-us01` |
| production / us-east-1 (cluster-010) | `mongodb,mongodb-us10` |
| production / ap-northeast-1 | `mongodb,mongodb-jp01` |
| production / ap-northeast-2 | `mongodb,mongodb-kr01` |
| production / ap-southeast-2 | `mongodb,mongodb-aus01` |
| production / ap-southeast-3 | `mongodb,mongodb-id01` |

MCK scoping mirrors MEKO's existing values exactly — this migration introduces no change in operator blast radius. Section 3.5 in v2 documents this.

---

## Issue 4 (Medium) — Compatibility inferred from shared API group/schema only, without evidence on behavioral parity

> **Reviewer concern:** Section 3.1 concludes "no action required" based on same schema. Does not assess changes in webhook behavior, defaults, finalizers, status semantics, or OpsManager interactions.

**Response: Resolved — behavioral compatibility verified in test-003 pilot.**

Section 3.1 in v2 adds a **Behavioral Compatibility** table backed by evidence from the test-003 pilot (2026-04-10):

| Aspect | Evidence |
|---|---|
| Webhook | MCK webhook replaced MEKO's cleanly; no rejected CR updates observed post-cutover. |
| Finalizers | No operator-set finalizers on Braze MongoDB CRs — no behavioral change. |
| Status semantics | `phase: Running` identical. All 6 clusters reached Running under MCK with zero spec changes. |
| Reconciliation / agent images | Same OpsManager automation agent model. Image prefix update (`mongodb-kubernetes-*`) is a non-disruptive rolling update. |
| OpsManager compatibility | OpsManager 7.0.14 within MCK v1.8.0 support matrix. All agents showed Active in OpsManager UI post-handoff. |
| CR fields | `spec.members`, `spec.version`, `spec.shardCount`, `spec.mongosCount`, `spec.maxIncomingConnections`, `spec.roles` — all reconciled correctly. |
| Active reconciliation | `mongosCount` 2→3 applied in 49s; `maxIncomingConnections` 3000→2500 propagated via OpsManager automation. |

---

## Issue 5 (Medium) — Rollback focuses on Helm revision reversal; does not cover control-plane resource reversibility

> **Reviewer concern:** Rollback does not describe the state of webhooks, cluster roles, CRD schema changes, or how to verify MEKO resumes ownership cleanly.

**Response: Resolved — rollback now documents every control-plane resource.**

Section 6 in v2 adds a **Control-Plane State After MCK Rollback** table:

| Resource | After `helm uninstall mongodb-k8s-controller` | Action |
|---|---|---|
| MCK ValidatingWebhookConfiguration | Removed by uninstall | None |
| MEKO ValidatingWebhookConfiguration | Preserved (MEKO was scaled to 0, not uninstalled) | Scale MEKO to 1 → re-registers automatically |
| Cluster RBAC | MCK RBAC removed; MEKO RBAC preserved via `keepResources: true` | None |
| Shared CRDs (`mongodb.com`) | Never removed by Helm | None — MEKO resumes from existing CR state |
| MCK-only CRDs | Remain; MEKO ignores them | Optional manual cleanup |
| OpsManager NetworkPolicy | Requires reverting `operatorLabels` values | One Masthead deploy of `mongodb-opsmanager` v0.9.3 |
| StorageClass annotation | Re-annotate to MEKO if ownership was transferred | `kubectl annotate` — one command |

MEKO resuming ownership after MCK rollback was validated during the test-003 pilot — all 6 clusters picked up cleanly after scaling MEKO from 0 → 1.

---

## Issue 6 (Medium) — Validation criteria are surface-level and may miss operator control-plane regressions

> **Reviewer concern:** Success checks emphasize pod Running state, CR status, UI reachability, and lack of alerts. Does not check webhook health, operator log error rate, reconcile queue stability, or proof that MCK is actively reconciling.

**Response: Resolved — post-cutover control-plane validation added.**

Section 7 in v2 adds a **Post-Cutover Control-Plane Validation** block:

```bash
# 1. Confirm MCK webhook is registered
kubectl get validatingwebhookconfigurations | grep mongodb

# 2. Check operator error rate in first 15 minutes
kubectl logs -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator \
  --since=15m | grep -Ec "ERROR|reconcil.*failed"
# Acceptable: only pre-existing braze_readonly_role2 errors

# 3. Confirm no admission failures
kubectl get events -n mongodb --field-selector reason=FailedCreate \
  --sort-by=.lastTimestamp | tail -20

# 4. Reconcile queue stability — no cluster in Pending > 5 min
kubectl get mongodb -A -w   # observe for 5 minutes

# 5. Active ownership proof — apply one safe spec change, verify MCK applies within 60s
```

The test-003 pilot established the baseline: pod `Running` state alone was not accepted as proof. A live spec change was required — MCK applied it within 49 seconds, confirming active ownership.

---

*Full revised TDR with all changes: `TDR-MEKO-to-MCK-Migration-v2.md`*
