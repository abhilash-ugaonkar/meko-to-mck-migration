# MEKO Post-Upgrade Validation

Run these checks **after** the Jenkins deploy job completes (or after `helm upgrade`) to verify the new MEKO version is healthy. Pair with `MEKO-PRE-UPGRADE-VALIDATION.md` — pre-upgrade is your baseline, post-upgrade is the diff.

**Applies to:**
- test-003 after each RC deploy (validates the `0.<X>.0-rc<N>` artifact)
- test-003, dev, and each prod region after each stable deploy (`0.<X>.0`)

**Workflow reminder:** RCs go to test-003 only. dev and prod only consume stable. The 5-check playbook below is the same in both cases — only the expected chart version differs.

**Set the context:**
```bash
export CTX=k8s.<cluster-fqdn>-opsadmin
export NS=mongodb
export TARGET_MEKO=1.27.0          # the MEKO version you're upgrading TO
```

---

## The 5-check playbook (run all)

### Check 1 — Operator image + readiness

```bash
kubectl --context $CTX -n $NS get pod -l app.kubernetes.io/name=mongodb-enterprise-operator -o wide
kubectl --context $CTX -n $NS get pod -l app.kubernetes.io/name=mongodb-enterprise-operator \
  -o jsonpath='{.items[0].spec.containers[0].image}'
echo
```

Expect:
- One operator pod, `Running`, `READY 1/1`, `RESTARTS 0` (or low).
- Image tag ends with `:$TARGET_MEKO` (e.g., `…enterprise-operator-ubi:1.27.0`).

Operator startup banner shows new version:
```bash
kubectl --context $CTX -n $NS logs deploy/mongodb-enterprise-operator | grep -E '"Operator version' | head -1
# Expect: "Operator version: 1.27.0" (or whichever TARGET_MEKO)
```

### Check 2 — Operator log clean

```bash
kubectl --context $CTX -n $NS logs deploy/mongodb-enterprise-operator --tail=2000 \
  | grep -E "(Failed to configure admission webhooks|TLS handshake error|bad certificate)" | wc -l
# Expect: 0
```

Watch for 10 minutes (set up a `--follow` in a side terminal during the soak window). Any new TLS error indicates webhook RBAC drift.

### Check 3 — Webhook RBAC

```bash
kubectl --context $CTX auth can-i update validatingwebhookconfigurations \
  --as=system:serviceaccount:$NS:mongodb-enterprise-operator
# Expect: yes

kubectl --context $CTX get clusterrole braze-mongodb-enterprise-operator-webhook >/dev/null && echo "ClusterRole OK"
kubectl --context $CTX get clusterrolebinding braze-mongodb-enterprise-operator-webhook-binding >/dev/null && echo "Binding OK"
```

### Check 4 — Cert fingerprint match

```bash
OP_POD=$(kubectl --context $CTX -n $NS get pod -l app.kubernetes.io/name=mongodb-enterprise-operator \
  -o jsonpath='{.items[0].metadata.name}')

OP_FP=$(kubectl --context $CTX -n $NS exec "$OP_POD" -- \
  cat /tmp/k8s-webhook-server/serving-certs/tls.crt | openssl x509 -noout -fingerprint -sha256)

WH_FP=$(kubectl --context $CTX get validatingwebhookconfiguration mdbpolicy.mongodb.com \
  -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d | openssl x509 -noout -fingerprint -sha256)

echo "operator: $OP_FP"
echo "webhook:  $WH_FP"
[ "$OP_FP" = "$WH_FP" ] && echo "MATCH" || echo "MISMATCH"
```

If MISMATCH immediately after upgrade: wait 1 minute and re-check. Operator restart regenerates the serving cert and patches the webhook CA; takes ~30s after pod Ready.

### Check 5 — CR phases

```bash
kubectl --context $CTX get mongodb,mongodbusers -A \
  -o custom-columns=KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,GEN:.metadata.generation,OBSGEN:.status.observedGeneration,PHASE:.status.phase
```

Expect:
- `MongoDB` CRs: `PHASE=Running`, `OBSGEN` catches up to `GEN`.
- `MongoDBUser` CRs: `PHASE=Updated`, `OBSGEN` matches `GEN`.

OpsManager nested phases:
```bash
kubectl --context $CTX -n $NS get opsmanager \
  -o jsonpath='{range .items[*]}{.metadata.name}{": opsManager="}{.status.opsManager.phase}{" appDB="}{.status.applicationDatabase.phase}{" backup="}{.status.backup.phase}{"\n"}{end}'
```

Expect `opsManager=Running`, `applicationDatabase=Running`. If `backup=Failed` was pre-existing (test-003 STS issue), it stays Failed — that is OK.

---

## Pod rolling check

The operator typically restarts managed pods to apply new init-container versions. After upgrade, expect short ages on operator-managed pods:

```bash
kubectl --context $CTX -n $NS get pods -o wide
```

Expect:
- Operator pod itself: age ~few minutes (just rolled).
- AppDB pods (`mdb-opsmgr-db-*`): age ~5-15 min (rolled to refresh init containers).
- OpsManager pods (`mdb-opsmgr-0/1/2`): age ~5-15 min.
- Sharded cluster pods (`<release>-config-*`, `<release>-0-*`, `<release>-mongos-*`): age ~5-15 min.
- Backup daemon: may NOT roll if the long-standing STS immutable issue applies (especially test-003); accept.
- All pods `Running`, no `CrashLoopBackOff` or `ImagePullBackOff`.

Init-container version env vars match new MEKO:
```bash
kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator \
  -o jsonpath='{range .spec.template.spec.containers[0].env[?(@.name=="INIT_DATABASE_VERSION")]}{.value}{"\n"}{end}'
# Expect: $TARGET_MEKO

kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator \
  -o jsonpath='{range .spec.template.spec.containers[0].env[?(@.name=="INIT_APPDB_VERSION")]}{.value}{"\n"}{end}'

kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator \
  -o jsonpath='{range .spec.template.spec.containers[0].env[?(@.name=="INIT_OPS_MANAGER_VERSION")]}{.value}{"\n"}{end}'
```

---

## Helm release confirms

```bash
helm --kube-context $CTX -n $NS ls
```

Expect: new chart version (e.g., `0.5.0-rc1` for RC tier, `0.5.0` for stable), new appVersion, REVISION incremented, STATUS `deployed`.

```bash
helm --kube-context $CTX -n $NS history mongodb-enterprise-operator | head -5
```

The latest rev should reference the upgrade you just did. Note this rev number — you'll need the previous rev for rollback.

---

## Soak window

After all checks pass, leave the cluster running and spot-check periodically:

- **test-003:** 12 hours.
- **dev:** 24 hours.
- **prod regions:** 24 hours each (sequential — don't fan out).

Mid-soak quick check:
```bash
kubectl --context $CTX -n $NS logs deploy/mongodb-enterprise-operator --since=1h \
  | grep -E "(error|Error|ERROR|Failed|fatal)" | grep -vE "(backup-daemon.*invalid)" | head -20
```

The `grep -v` filters the known test-003 backup-daemon STS issue. Anything else recurring is suspect.

---

## Rollback procedure

If a check fails AND the failure is upgrade-attributable (not a pre-existing issue):

### Step 1 — Confirm previous rev

```bash
helm --kube-context $CTX -n $NS history mongodb-enterprise-operator
```

Note the previous-stable rev number (the one before the upgrade).

### Step 2 — Roll back

```bash
helm --kube-context $CTX -n $NS rollback mongodb-enterprise-operator <previous-rev>
```

Expected behavior:
- Operator pod is replaced with the previous-version image (~30s).
- Init-container env vars (`INIT_DATABASE_VERSION`, `INIT_APPDB_VERSION`, `INIT_OPS_MANAGER_VERSION`) revert.
- Operator reconciles managed pods → AppDB / OpsManager / sharded cluster pods roll back to prior init versions.
- All managed pods Running again within ~10-15 min.

### Step 3 — Verify rollback

Re-run Check 1 + Check 2 + Check 5 (image, log, CR phases). Image should be the prior MEKO version; CRs should return to Running.

### Step 4 — Restore version pin in `braze-deployments`

Open a PR reverting the chart-version pin (for whichever env you rolled back) and merge it so masthead-driven deploys don't re-apply the upgrade.

### When rollback isn't enough

If `helm rollback` fails OR the CRs don't return to Running within ~30 min:

1. Capture state: `kubectl get all,mongodb,mongodbusers,opsmanagers -A -o yaml > /tmp/rollback-debug-$(date -u +%s).yaml`
2. Capture operator log: `kubectl -n $NS logs deploy/mongodb-enterprise-operator --tail=10000 > /tmp/operator-log-$(date -u +%s).txt`
3. Check the `<cluster>-state` ConfigMap (per `gotcha_meko_state_configmap_persists_across_delete.md`) — it persists across CR delete and can hold stale deploymentState.
4. Open a MongoDB Support ticket. Reference the MEKO version transition, attach state dumps, and explicitly mention this is a downgrade from a supported sequential upgrade path (not a skip-version rollback).

---

## Go / no-go for next env

If all checks pass and soak is clean, promote to the next env per the rollout order:

```
test-003 → dev → us-east-10 → jp-01 → kr-01 → aus-01 → id-01
```

If any check fails or soak surfaces something unexpected: hold the promotion, decide rollback vs. fix-forward, communicate in `#devops-data-team`.
