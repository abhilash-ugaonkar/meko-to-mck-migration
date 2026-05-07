# Phase 0 — Webhook ClusterRole Orphan Fix

| Field | Value |
|---|---|
| **Author** | Abhilash Ugaonkar |
| **Date** | 2026-05-06 |
| **Status** | Draft for team review (PR not yet opened) |
| **Audience** | Data Platforms / DataOps team — including K8s newcomers and the original wrapper-chart author |
| **Related** | `TDR-MEKO-to-MCK-Migration-v2.md` Phase 0 (MEKO 1.26 → 1.33 upgrade) |

---

## TL;DR

- After the MEKO 1.26 → 1.33 upgrade on **test-003**, the operator pod logs `TLS handshake error: bad certificate` every ~10 seconds. CRD operations still work (so this is **noise**, not an outage), but it will recur on every Phase 0 deploy across Development / Staging / Production unless we fix the wrapper Helm chart first.
- Root cause is in the upstream subchart: a Helm `lookup` guard makes the webhook RBAC non-idempotent, so a previous lifecycle event left an orphaned ClusterRoleBinding pointing at a missing ClusterRole.
- **Proposed fix**: add the webhook ClusterRole + ClusterRoleBinding to **our Braze wrapper chart** (`helm-charts/charts/mongodb-enterprise-operator/`) under a distinct name, and disable the subchart's version via values. Three small file changes. Bundles cleanly with the 1.33 upgrade PR.

---

## A short Kubernetes primer (skip if you're comfortable with K8s)

If you're new to Kubernetes, here are the three concepts this fix touches, in plain language.

### ValidatingWebhookConfiguration

A **spec sanity-checker** that the Kubernetes API server consults *before* it saves a resource. When someone runs `kubectl apply -f mongodb-cluster.yaml`, the API server says: *"hold on — does the MongoDB operator's webhook think this spec is valid?"* It calls a small HTTPS endpoint on the operator pod (port 1993) and waits for a yes/no answer. Because it speaks HTTPS, it has to trust the operator's TLS certificate — that trust is recorded as a **CA bundle** inside the `ValidatingWebhookConfiguration` object.

### ClusterRole and ClusterRoleBinding

Think of a **ClusterRole** as a paper permission slip listing what someone is allowed to do (e.g. *"may patch validatingwebhookconfigurations"*). A **ClusterRoleBinding** is the act of attaching that permission slip to a specific ServiceAccount (the operator pod's identity). Without both — slip and attachment — the operator can't perform the listed actions.

### Helm chart (in our context)

The chart is a **blueprint** that, on every `helm upgrade`, creates these objects (Deployment, ServiceAccount, ClusterRole, ClusterRoleBinding, etc.) in the cluster. We have a small **Braze wrapper chart** at `helm-charts/charts/mongodb-enterprise-operator/` that pulls in MongoDB's upstream chart as a dependency tarball and adds Braze-specific extras (NetworkPolicy, StorageClass).

---

## What's broken on test-003 today

**Symptom (visible in operator logs every ~10 seconds):**

```
2026/05/06 19:00:16 http: TLS handshake error from 100.127.194.65:37327:
remote error: tls: bad certificate
```

**What's actually happening:**

1. The operator pod was restarted as part of the 1.33 upgrade.
2. On startup, the operator generated a fresh self-signed serving certificate for its webhook (port 1993) and stored it in `/tmp/k8s-webhook-server/serving-certs/`.
3. The operator was supposed to also patch the **CA bundle** inside the `ValidatingWebhookConfiguration mdbpolicy.mongodb.com` so the API server trusts the new cert. But it can't — the ClusterRole that grants that permission is missing.
4. Result: API server keeps calling the webhook, presents the old (now-stale) CA, fails the TLS handshake. The error is logged, then the API server moves on (because `failurePolicy: Ignore` lets the request through anyway).

**Concrete evidence** anyone can reproduce on test-003:

```bash
CTX="k8s.test-003.t-usw-2.braze.com-opsadmin"

# 1. Operator can't manage webhook configs:
kubectl --context=$CTX auth can-i patch validatingwebhookconfigurations \
  --as=system:serviceaccount:mongodb:mongodb-enterprise-operator
# Returns: no - RBAC: clusterrole.rbac.authorization.k8s.io
# "mongodb-enterprise-operator-mongodb-webhook" not found

# 2. The orphaned binding still exists, pointing at a non-existent ClusterRole:
kubectl --context=$CTX get clusterrolebinding \
  mongodb-enterprise-operator-mongodb-webhook-binding \
  -o jsonpath='{.roleRef.name}{"\n"}'
# Returns: mongodb-enterprise-operator-mongodb-webhook  (← the missing one)
```

The operator's startup log makes the cause explicit:

```
"Failed to configure admission webhooks. The operator might not have necessary
permissions anymore. Admission webhooks might not work correctly."
caller: webhook/setup.go:235
```

---

## Why it broke (root cause)

The upstream subchart `enterprise-operator/templates/operator-roles.yaml` (lines ~124–168) creates the webhook ClusterRole behind this Helm gate:

```yaml
{{- if and .Values.operator.webhook.registerConfiguration .Values.operator.webhook.installClusterRole }}
{{- if not (lookup "rbac.authorization.k8s.io/v1" "ClusterRole" "" "mongodb-enterprise-operator-mongodb-webhook") }}
kind: ClusterRole
...
```

The `lookup` function asks Kubernetes *"does this ClusterRole already exist?"* If yes, the chart skips creating it.

**Analogy:** the chart says: *"only issue this access pass if no one already has one."* That sounds reasonable — but it makes the resource **non-idempotent across release lifecycles**.

**What the timeline looks like for our cluster:**

1. **~498 days ago** — original MEKO install creates both `ClusterRole mongodb-enterprise-operator-mongodb-webhook` and the matching `ClusterRoleBinding`. Both are owned by Helm release v1.
2. **Some time later** — a `helm upgrade` runs while `keepResources: true` is set in our values. Helm re-evaluates `lookup` against the live cluster, sees the ClusterRole already exists, **skips it** in the new release manifest. The role is now silently outside Helm's tracking.
3. **Some later cleanup** — perhaps a `helm uninstall` of an old release with `keepResources: true`, or an out-of-band `kubectl delete`, removed the **ClusterRole** while leaving the **ClusterRoleBinding** behind (because the binding was tracked in a different release).
4. **Today, post-1.33 upgrade** — operator restarts, regenerates its serving cert, tries to patch the webhook config CA, RBAC denies it, TLS handshake errors begin.

> **The 1.26 → 1.33 upgrade did not *cause* this** — it only *surfaced* it, by triggering the operator-restart code path that needs the missing RBAC. The orphan has likely existed for weeks or months in silence.

---

## The fix in plain English

> **Move the webhook ClusterRole and ClusterRoleBinding into our Braze wrapper chart, with no `lookup` gate and a distinct name, so we own them directly and they're recreated on every deploy.**

Three file changes inside the wrapper chart `helm-charts/charts/mongodb-enterprise-operator/`:

| File | Change | Why |
|---|---|---|
| `templates/webhook-rbac.yaml` (**new**, ~30 lines) | Add a `ClusterRole` + `ClusterRoleBinding` for the operator's ServiceAccount, named `<release>-<namespace>-webhook` (intentionally **different** from the upstream's `mongodb-enterprise-operator-mongodb-webhook`). | Wrapper-owned, idempotent, no `lookup`, no collision with the existing 498-day-old orphan binding. |
| `values.yaml` (edit) | Set `enterprise-operator.operator.webhook.installClusterRole: false`. Keep `registerConfiguration: true` (so the operator still creates the webhook configuration object). | Disables the subchart's version of this RBAC, leaving our wrapper as the single owner. |
| `Chart.yaml` (edit) | Bump `version`. | Standard chart-version hygiene. |

**No other changes:** no upstream subchart fork, no per-environment values changes, no NetworkPolicy/StorageClass changes, no MCK chart changes.

The `ClusterRole` we add lists the same RBAC verbs the upstream version did:

```yaml
rules:
- apiGroups: ["admissionregistration.k8s.io"]
  resources: ["validatingwebhookconfigurations", "mutatingwebhookconfigurations"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
- apiGroups: [""]
  resources: ["services"]
  verbs: ["get", "list", "watch", "create", "update", "delete"]
```

(The `services` permissions are for the `operator-webhook` Service the operator manages on port 1993.)

---

## Q1 — Will this fix collide with the 1.33 upgrade?

**No. Bundling the fix and the 1.33 upgrade in the same PR is safe.** Three reasons:

1. **Distinct naming.** The new wrapper-managed ClusterRole/Binding is named `<release>-<namespace>-webhook` — different from the upstream's `mongodb-enterprise-operator-mongodb-webhook`. So even if the existing orphan binding (498 days old) is still on the cluster at deploy time, the new resources sit alongside it without overwriting.
2. **Subchart's webhook RBAC is disabled via values** (`installClusterRole: false`). The upstream template is skipped, so we never have two charts trying to manage the same ClusterRole name.
3. **The operator doesn't care which chart created its RBAC.** It only checks *"do I have these verbs?"* via SubjectAccessReview. A different ClusterRole name with the same verbs satisfies the check identically.

**Test-003 cleanup of the existing orphan** is *not* on the critical path. The 498-day-old `ClusterRoleBinding mongodb-enterprise-operator-mongodb-webhook-binding` will be a harmless leftover after the fix lands (it points at a missing ClusterRole, so it grants no permissions). It can be deleted whenever convenient:

```bash
kubectl --context=$CTX delete clusterrolebinding \
  mongodb-enterprise-operator-mongodb-webhook-binding
```

Recommended timing: **after** the new chart is deployed and the operator's TLS errors stop. That way we know the new RBAC is doing its job before we remove the old artifact.

---

## Q2 — Will the MCK migration carry MEKO state forward, or start fresh?

**All MCK RBAC is created fresh. Nothing carries forward from MEKO.**

Side-by-side comparison (verified against the local `mongodb-k8s-controller` chart):

| Resource | MEKO name | MCK name | Shared? |
|---|---|---|---|
| ServiceAccount | `mongodb-enterprise-operator` | `mongodb-kubernetes-operator` | No — fresh |
| ClusterRole (base) | `mongodb-enterprise-operator` | `mongodb-kubernetes-operator` | No — fresh |
| ClusterRoleBinding (base) | `mongodb-enterprise-operator` | `mongodb-kubernetes-operator` | No — fresh |
| ClusterRole (webhook) | `mongodb-enterprise-operator-mongodb-webhook` | `mongodb-kubernetes-operator-{ns}-webhook-cr` | No — fresh |
| ClusterRoleBinding (webhook) | `mongodb-enterprise-operator-{ns}-webhook-binding` | `mongodb-kubernetes-operator-{ns}-webhook-crb` | No — fresh |
| ValidatingWebhookConfiguration | `mdbpolicy.mongodb.com` | `mdbpolicy.mongodb.com` | Same name |
| Webhook Service | `operator-webhook` (port 1993) | `operator-webhook` (port 1993) | Same name |

**Two cluster-scoped objects share names** between MEKO and MCK: the `ValidatingWebhookConfiguration mdbpolicy.mongodb.com` and the `operator-webhook` Service. This is **not a problem** because the TDR's Phase 1 cutover sequence handles it explicitly:

1. **Scale MEKO operator to 0 replicas** (TDR Step 2).
2. Install MCK (TDR Step 6) — MCK creates its own webhook Service and registers the same-named webhook config under its own ownership (replacing MEKO's stale one).

With MEKO at zero replicas, there's no competing reconciler to fight MCK over those two cluster-scoped names. (See TDR Risk row *"ValidatingWebhookConfiguration conflict — Low"* and *"Dual reconciliation during coexistence — Confirmed/High"*.)

**Bonus finding from the MCK chart review:** MCK's webhook ClusterRole template has **no `lookup` gate**. So MCK does not have the same orphan-risk vulnerability we're fixing here. **This fix is MEKO-only**; the MCK chart needs no equivalent change.

---

## Risk and rollback

**Risk surface:** one new template adding a ClusterRole and a ClusterRoleBinding. No changes to:

- The operator Deployment, Service, or any pod-level resources
- NetworkPolicy or StorageClass templates (other Braze wrapper resources)
- Per-environment values files in `braze-deployments/apps/mongodb-enterprise-operator/values/`
- Any CRDs (`mongodb.com/v1` schema is unchanged)
- The MCK chart

**Worst case if something goes wrong:** the chart deploy fails Helm validation → the operator continues running with current behavior (TLS noise in logs, CRDs functional). **No outage path** — the cluster keeps serving traffic regardless.

**Rollback:** standard `helm rollback`. The fix is fully reversible. The 498-day-old orphan binding remains as it has — no functional effect either way.

---

## What reviewers should focus on

For the original chart-author and the team K8s reviewers, please specifically look at:

1. **Naming convention.** Is `<release>-<namespace>-webhook` consistent with how we name other wrapper-managed cluster-scoped resources? If you'd prefer a different convention (e.g., `<release>-webhook-rbac`), let's align on it now.
2. **Verbs list.** Does the proposed RBAC match what the operator actually needs to do? It should be sufficient to (a) read existing `ValidatingWebhookConfiguration` objects, (b) patch the CA bundle field, and (c) manage the `operator-webhook` Service. Anything missing or over-granted?
3. **Test-003 orphan cleanup timing.** Recommendation is to clean up *after* the new chart is deployed, in a separate one-line `kubectl delete`. If you'd rather it be part of the same PR (e.g., as a deploy-hook), that's worth a discussion.
4. **For the K8s newcomers** — anything in this doc that uses jargon without explanation? Please flag it; we'll add a definition.

---

## What we are NOT changing

- **No upstream subchart edits.** The fix lives entirely in our wrapper. We continue to consume MongoDB's official `enterprise-operator` chart unchanged.
- **No NetworkPolicy or StorageClass template changes.** Existing wrapper templates stay as they are.
- **No per-environment values overrides.** All environments inherit the new wrapper template via the chart version bump.
- **No MCK chart changes.** MCK is unaffected and doesn't have this bug.
- **No CRD changes** of any kind.

---

## Next steps (after team review)

Once the team is comfortable with the fix:

1. **Open one PR** on `feat/meko-upgrade-1-26-to-1-33` containing the three file changes (template + values + Chart.yaml).
2. **Validate locally** with `helm template` diff against current `main` — expected output: exactly two new resources (the wrapper-managed ClusterRole + ClusterRoleBinding), no other changes.
3. **Jenkins diff** via `k8s-mongodb-enterprise-operator-test-deploy` deployment-diff-viewer — confirms test-003 will receive only the expected delta.
4. **Deploy to test-003.** Verify within 1–2 minutes of operator restart that:
   - `kubectl get clusterrole | grep webhook` shows the new role.
   - `kubectl auth can-i patch validatingwebhookconfigurations --as=...` returns `yes`.
   - Operator log goes silent on TLS handshake errors.
   - The `validatingwebhookconfiguration mdbpolicy.mongodb.com` CA bundle fingerprint matches the operator's `/tmp/k8s-webhook-server/serving-certs/tls.crt` fingerprint.
5. **Delete the test-003 orphan binding** in a separate one-line action (see Q1).
6. **Schedule the same chart bump** for Development → Staging → Production, in lock-step with the existing TDR Phase 0 rollout plan.

---

*Questions, suggestions, naming preferences — please leave comments inline or in #devops-data-team. Once we converge, I'll open the PR.*
