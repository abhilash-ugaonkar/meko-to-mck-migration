# Webhook ClusterRole Orphan — Cross-Cluster Diagnostic

**Purpose:** Determine whether the webhook ClusterRole orphan observed on `k8s.test-003.t-usw-2.braze.com` is unique to that cluster's pilot history, or present across dev/staging/prod.

**Why this matters:** If the orphan is everywhere, the wrapper webhook RBAC fix is essential for every Phase 0 deploy. If it's test-003-only, the fix is preventive (still valuable for hardening) but less urgent for other envs.

**Date:** 2026-05-11 · **Companion to:** `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md`

---

## Why orphan presence may differ across clusters

The orphan exists when:
1. The upstream `lookup`-gated webhook ClusterRole was created by some past Helm release.
2. A later lifecycle event detached the ClusterRole from Helm tracking (typically a `helm upgrade` with `keepResources: true` + the lookup gate re-evaluating and skipping the resource).
3. The ClusterRole was then deleted out-of-band (or by an old release's uninstall), leaving the ClusterRoleBinding orphaned.

This sequence depends on **cluster history**, not chart version. test-003 has 498 days of helm release history; some prod clusters have similar or longer histories. Dev/staging may have shorter or different histories. **Each cluster needs to be checked individually.**

---

## Reusable diagnostic command block

Set the kubectl context, then run the block. No mutative commands.

```bash
# Set the cluster you want to check
CTX="<your-kubectl-context>"   # e.g., k8s.cluster-010.p-use-1.braze.com-opsadmin

echo "=== Cluster: $CTX ==="

# 1. RBAC check — does the operator's ServiceAccount have webhook update permission?
# NOTE: use 'update', not 'patch'. The upstream subchart's ClusterRole grants
# get/create/update/delete on validatingwebhookconfigurations. The operator uses
# 'update' to sync the CA bundle, NOT 'patch'. Testing for 'patch' returns "no"
# even on perfectly healthy clusters.
echo "-- 1. RBAC check (verb: update) --"
kubectl --context=$CTX auth can-i update validatingwebhookconfigurations \
  --as=system:serviceaccount:mongodb:mongodb-enterprise-operator

# 2. ClusterRoleBinding — does it exist? What does it reference?
echo "-- 2. ClusterRoleBinding state --"
kubectl --context=$CTX get clusterrolebinding \
  mongodb-enterprise-operator-mongodb-webhook-binding \
  -o jsonpath='roleRef: {.roleRef.name}{"\n"}created: {.metadata.creationTimestamp}{"\n"}' 2>&1

# 3. ClusterRole — does the referenced role actually exist?
echo "-- 3. ClusterRole state --"
kubectl --context=$CTX get clusterrole \
  mongodb-enterprise-operator-mongodb-webhook 2>&1 | tail -1

# 4. Cert fingerprints — operator serving cert vs webhook config CA
echo "-- 4. Operator serving cert fingerprint --"
kubectl --context=$CTX exec -n mongodb \
  $(kubectl --context=$CTX get pod -n mongodb -l app.kubernetes.io/name=mongodb-enterprise-operator \
    -o jsonpath='{.items[0].metadata.name}') \
  -- cat /tmp/k8s-webhook-server/serving-certs/tls.crt 2>/dev/null | openssl x509 -noout -fingerprint -sha256

echo "-- 4. Webhook config CA bundle fingerprint --"
kubectl --context=$CTX get validatingwebhookconfiguration mdbpolicy.mongodb.com \
  -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null | base64 -d | openssl x509 -noout -fingerprint -sha256

# 5. TLS handshake error count in last 5 minutes
echo "-- 5. TLS handshake errors (last 5m) --"
kubectl --context=$CTX logs -n mongodb deploy/mongodb-enterprise-operator --since=5m 2>&1 \
  | grep -c "TLS handshake error"
```

---

## Interpretation rubric

**Important**: the RBAC check is the *weakest* signal — the fingerprint comparison + TLS error count are the authoritative health checks. If fingerprints match and TLS errors = 0, the cluster is healthy regardless of what `auth can-i` returns.

| Check 1 RBAC | Check 2 Binding | Check 3 Role | Check 4 Fingerprints | Check 5 TLS errors | Verdict |
|---|---|---|---|---|---|
| `yes` | exists, points at existing role | exists | match | 0 | ✅ **Healthy** |
| `no` (no "not found" suffix) | exists, points at existing role | exists | **match** | 0 | ✅ **Healthy** — `auth can-i` is misleading here (see note below) |
| `no - RBAC: ... not found` | exists, points at missing role | **NotFound** | mismatch | > 0 | 🐛 **Orphan present** — wrapper webhook RBAC fix needed |
| `yes` | NotFound | exists | match | 0 | ✅ **Healthy** but binding name differs — note for chart-author |
| `no` | NotFound | NotFound | — | > 0 | ⚠️ **RBAC fully missing** — operator can't manage webhook at all; investigate |
| `yes` or `no` | exists | exists | mismatch | > 0 | ⚠️ **Partial state** — operator hasn't synced CA yet (recent restart?). Wait 2 min, recheck |

**Note on "RBAC `no` with no 'not found' suffix":** the upstream subchart's ClusterRole grants `get/create/update/delete` on `validatingwebhookconfigurations` but **not `patch`**. Earlier versions of this doc tested the `patch` verb which always returns `no` even on healthy clusters. The diagnostic block has been corrected to use `update`. If you ran an earlier version with `patch`, re-run with `update` to get the right signal.

---

## Clusters worth checking

Based on the kubectl contexts present in your kubeconfig:

| Env | Context | Priority | Why |
|---|---|---|---|
| test-003 | `k8s.test-003.t-usw-2.braze.com-opsadmin` | ✅ done | Reference baseline (confirmed orphan present) |
| test-001 | `k8s.test-001.t-usw-2.braze.com-opsadmin` | High | Parallel test cluster — compare to test-003 |
| development | `k8s.cluster-001.d-use-1.braze.com-opsadmin` | High | Will receive Phase 0 sequential walk soon |
| prod us-east-10 | `k8s.cluster-010.p-use-1.braze.com-opsadmin` | Medium | Largest prod blast radius |
| prod jp-01 | `k8s.cluster-001.p-apne-1.braze.com-opsadmin` | Medium | Different region for variance check |
| prod id-01 | `k8s.cluster-001.p-apse-3.braze.com-opsadmin` | Optional | One additional prod sample if time |

**Recommended minimum**: test-001 + development + 1 prod region. That gives enough data points to decide whether the orphan is universal or test-003-specific.

---

## Does sequential upgrade change the webhook issue?

**Short answer: No. The fix is still needed, and arguably even more important with sequential.**

The orphan is not caused by the 1.26 → 1.33 jump itself. It's caused by:
- The upstream subchart's `lookup`-gated webhook ClusterRole template
- Lifecycle events (helm upgrade + keepResources + later cleanup) that detach the role from Helm tracking

These are independent of whether you bump 1.26 → 1.33 in one step or seven.

**Why the fix is at least as important with sequential:**

1. **Each operator restart triggers the webhook code path.** During a sequential walk, the operator restarts 7 times (one per version bump). The "fail to patch CA → TLS noise" mode has 7 opportunities to surface, not fewer.

2. **The `lookup` gate is evaluated 7 times.** Each step re-evaluates `{{- if not (lookup ... "mongodb-enterprise-operator-mongodb-webhook") }}`. Helm release tracking can drift mid-walk on any of those 7 steps, creating a NEW orphan even on clusters that didn't have one before.

3. **`failurePolicy: Ignore` keeps CRDs functional in both modes.** But cosmetic noise will dominate operator logs for the full duration of the walk if RBAC stays broken — making real issues harder to spot during validation.

4. **The wrapper-managed RBAC fix (`<release>-<ns>-webhook` with no lookup gate) eliminates the issue permanently across all 7 hops.** Land it once, never deal with it again.

**Conclusion**: fix BEFORE starting the sequential walk on each env. The fix:
- Works on 1.26 (current state)
- Works on every intermediate version 1.27 through 1.33
- Carries forward to MCK (which already has wrapper-managed RBAC by design)
- Costs one extra PR, but saves troubleshooting time across all 7 walk steps

---

## Next steps

1. Run the diagnostic block on each cluster in the priority list.
2. Tabulate results (one row per cluster).
3. If the orphan is present on dev/staging/prod → fix is essential everywhere; prioritize merging `PHASE0-WEBHOOK-CLUSTERROLE-FIX.md` PR.
4. If the orphan is test-003-only → fix is still recommended (preventive hardening), but less time-critical for other envs. Land it during normal review cadence before Phase 0 starts.
5. Either way: land the fix BEFORE step 1 of the sequential walk per environment.

---

## Findings (live results, append as you check more clusters)

### 2026-05-11 — full cross-cluster sweep complete

| Cluster | Context | Binding created | Role exists? | Fingerprints | TLS/5m | Verdict |
|---|---|---|---|---|---|---|
| test/us-west-2 | `k8s.test-003.t-usw-2.braze.com-opsadmin` | 2024-12-23 | ❌ NotFound | mismatch | 28 | 🐛 **Orphan** |
| dev/us-east-1 | `k8s.cluster-001.d-use-1.braze.com-opsadmin` | 2024-06-05 | ✅ exists | **match** | 0 | ✅ **Healthy** |
| prod us-east-10 (us-east-1) | `k8s.cluster-010.p-use-1.braze.com-opsadmin` | 2025-03-07 | ❌ NotFound | mismatch | 3 | 🐛 **Orphan** |
| prod jp-01 (ap-northeast-1) | `k8s.cluster-001.p-apne-1.braze.com-opsadmin` | 2026-01-06 | ❌ NotFound | mismatch | 0¹ | 🐛 **Orphan** |
| prod kr-01 (ap-northeast-2) | `k8s.cluster-001.p-apne-2.braze.com-opsadmin` | 2026-03-17 | ❌ NotFound | mismatch | 0¹ | 🐛 **Orphan** |
| prod aus-01 (ap-southeast-2) | `k8s.cluster-001.p-apse-2.braze.com-opsadmin` | 2024-11-19 | ❌ NotFound | mismatch | 0¹ | 🐛 **Orphan** |
| prod id-01 (ap-southeast-3) | `k8s.cluster-001.p-apse-3.braze.com-opsadmin` | 2025-03-25 | ❌ NotFound | mismatch | 0¹ | 🐛 **Orphan** |
| test-001 | `k8s.test-001.t-usw-2.braze.com-opsadmin` | — | — | — | — | n/a (no MEKO installed) |

¹ Zero TLS errors on these prod regions reflects low CR activity in the 5-minute sampling window only — the orphan is structurally present. Each operator restart during Phase 0's 7-step walk WILL fail to patch the webhook config CA on these clusters, generating noise during validation windows.

### Key finding

**5 of 5 production regions have the orphan.** Only dev is healthy. test-003 has it.

**Implication**: the wrapper webhook RBAC fix is no longer "preventive nice-to-have" — it resolves an **active issue in every production cluster**. The fix becomes a **gating prerequisite for Phase 0** on prod, not just test-003.

### Original cluster install dates (from binding `creationTimestamp`)

| Cluster | Binding age (approx) | State |
|---|---|---|
| dev | ~700 days (2024-06-05) | ✅ Healthy — pre-dates the orphan-causing chart change |
| prod aus-01 | ~539 days (2024-11-19) | 🐛 Orphan |
| test-003 | ~505 days (2024-12-23) | 🐛 Orphan |
| prod us-east-10 | ~431 days (2025-03-07) | 🐛 Orphan |
| prod id-01 | ~413 days (2025-03-25) | 🐛 Orphan |
| prod jp-01 | ~125 days (2026-01-06) | 🐛 Orphan |
| prod kr-01 | ~55 days (2026-03-17) | 🐛 Orphan |

**Pattern**: dev is the oldest install and the only healthy one. Every cluster installed after 2024-11-19 has the orphan. This strongly suggests an upstream chart change between mid-2024 and late-2024 (likely the introduction or modification of the `lookup` gate on the webhook ClusterRole) caused all newer installs to be vulnerable. Dev pre-dates that change.

### Phase 0 readiness verdict

- ✅ Dev: safe to start Phase 0 walk without the fix (will benefit from the fix anyway for future hardening, but not blocking)
- ❌ test-003: needs the fix before any operator-restart event
- ❌ All 5 prod regions: need the fix before Phase 0 walk begins on those envs

**Sequence**: land webhook fix PR → deploy to all envs first → THEN begin sequential walk per env.
