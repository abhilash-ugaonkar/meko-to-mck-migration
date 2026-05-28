# MEKO Pre-Upgrade Validation

Run these checks **before** applying any MEKO chart bump to a cluster. They establish the baseline you'll compare against post-upgrade. If any check fails unexpectedly, **do not proceed with the upgrade** — investigate first.

**Applies to:**
- test-003 before each RC deploy (`0.<X>.0-rc<N>`)
- test-003, dev, and each prod region before each stable deploy (`0.<X>.0`)

**Reminder of the workflow:** RCs land on test-003 only. dev and prod only receive stable. Pre-upgrade validation is the same regardless — what changes is the chart version you're about to apply.

**Set the context once:**
```bash
export CTX=k8s.<cluster-fqdn>-opsadmin          # e.g., k8s.cluster-001.d-use-1.braze.com-opsadmin
export NS=mongodb                                # MongoDB CRs namespace
# If the cluster also watches mongodb-us01 (dev/prod), set:
# export NS_EXTRA=mongodb-us01
```

---

## 1. Helm release baseline

```bash
helm --kube-context $CTX -n $NS ls
```

Record: chart name, current rev number, chart version (e.g., `0.4.2`), appVersion (e.g., `1.26.0`). You'll need these for the `helm rollback` reference.

---

## 2. Operator deployment

```bash
kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator
kubectl --context $CTX -n $NS get pod -l app.kubernetes.io/name=mongodb-enterprise-operator -o wide
```

Expect:
- Deployment ready `1/1`.
- One operator pod, status `Running`, READY `1/1`, restarts ideally `0` (low restart count is fine; high means investigate first).

Capture the current operator image (used for rollback reference):
```bash
kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.spec.template.spec.containers[0].image}'
echo
```

Capture the watch-namespace setting:
```bash
kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="WATCH_NAMESPACE")].value}'
echo
```

---

## 3. Webhook RBAC sanity

Wrapper-managed ClusterRole + Binding (added in chart 0.4.2 to fix the upstream orphan):
```bash
kubectl --context $CTX get clusterrole braze-mongodb-enterprise-operator-webhook
kubectl --context $CTX get clusterrolebinding braze-mongodb-enterprise-operator-webhook-binding
```

Both must exist. If either is missing, the operator can't patch the webhook CA bundle on restart — fix this first before any upgrade.

Operator can update the ValidatingWebhookConfiguration:
```bash
kubectl --context $CTX auth can-i update validatingwebhookconfigurations \
  --as=system:serviceaccount:$NS:mongodb-enterprise-operator
# Expect: yes
```

ValidatingWebhookConfiguration exists with non-empty CA bundle:
```bash
kubectl --context $CTX get validatingwebhookconfiguration mdbpolicy.mongodb.com
kubectl --context $CTX get validatingwebhookconfiguration mdbpolicy.mongodb.com \
  -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | wc -c
# Expect: a large number (typically >1000), not 0
```

---

## 4. Cert fingerprint match (operator ↔ webhook CA)

```bash
OP_POD=$(kubectl --context $CTX -n $NS get pod -l app.kubernetes.io/name=mongodb-enterprise-operator \
  -o jsonpath='{.items[0].metadata.name}')

OP_FP=$(kubectl --context $CTX -n $NS exec "$OP_POD" -- \
  cat /tmp/k8s-webhook-server/serving-certs/tls.crt | openssl x509 -noout -fingerprint -sha256)

WH_FP=$(kubectl --context $CTX get validatingwebhookconfiguration mdbpolicy.mongodb.com \
  -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d | openssl x509 -noout -fingerprint -sha256)

echo "operator: $OP_FP"
echo "webhook:  $WH_FP"
[ "$OP_FP" = "$WH_FP" ] && echo "MATCH" || echo "MISMATCH — fix before upgrading"
```

If MISMATCH: restart the operator pod (`kubectl -n $NS rollout restart deploy/mongodb-enterprise-operator`); fingerprints should reconcile within ~30s. If they still don't match, the webhook RBAC is broken — fix RBAC before upgrading.

---

## 5. Storage — StorageClass + PVCs

StorageClass present:
```bash
kubectl --context $CTX get storageclass mongodb-gp3-xfs
kubectl --context $CTX get storageclass mongodb-gp3-xfs -o yaml | grep -E "(provisioner:|parameters:|type:|iops:|throughput:|fsType:)"
```

Expect: provisioner `ebs.csi.aws.com`, `type: gp3`, IOPS + throughput tuned.

PVCs bound for OpsManager AppDB and backup daemon (and any sharded clusters):
```bash
kubectl --context $CTX -n $NS get pvc -o wide
```

Expect: all PVCs in `Bound` status; STORAGECLASS column should match `mongodb-gp3-xfs`; no `Pending`/`Lost`.

Per-pod volume mounts look sane (random spot-check):
```bash
kubectl --context $CTX -n $NS get pod -o custom-columns=NAME:.metadata.name,VOLUMES:.spec.volumes[*].name | head -20
```

---

## 6. CR statuses (record for post-upgrade comparison)

```bash
kubectl --context $CTX get mongodb,mongodbusers,opsmanagers -A \
  -o custom-columns=KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,GEN:.metadata.generation,PHASE:.status.phase
```

Expect:
- All `MongoDB` CRs: `PHASE=Running`
- All `MongoDBUser` CRs: `PHASE=Updated`
- `MongoDBOpsManager` CRs: `.status.phase` may be empty at top level; check nested:

```bash
kubectl --context $CTX -n $NS get opsmanager -o jsonpath='{range .items[*]}{.metadata.name}{": opsManager="}{.status.opsManager.phase}{" appDB="}{.status.applicationDatabase.phase}{" backup="}{.status.backup.phase}{"\n"}{end}'
```

Expect `opsManager=Running`, `applicationDatabase=Running`. If `backup=Failed` is **pre-existing** on test-003 (long-standing STS immutable-spec issue), note it and ignore — it predates the upgrade.

**Save the generation numbers.** Post-upgrade you'll verify generation incremented (proving operator re-reconciled) but `observedGeneration` matches (proving reconcile finished).

---

## 7. Operator log baseline (clean)

```bash
kubectl --context $CTX -n $NS logs deploy/mongodb-enterprise-operator --since=1h \
  | grep -E "(Failed to configure admission webhooks|TLS handshake error|bad certificate)" | wc -l
# Expect: 0
```

If non-zero: the operator is hitting webhook RBAC or cert issues. Resolve before upgrading.

---

## 8. StatefulSet readiness

```bash
kubectl --context $CTX -n $NS get sts
```

Expect: every STS shows `READY` matching `REPLICAS` (e.g., `3/3`). No partial rollouts in progress.

---

## 9. Snapshot for rollback

Capture state to a file you can refer to during/after the upgrade:

```bash
mkdir -p /tmp/meko-pre-upgrade-$CTX-$(date -u +%Y%m%d-%H%M%S)
SNAP=/tmp/meko-pre-upgrade-$CTX-$(date -u +%Y%m%d-%H%M%S)

helm --kube-context $CTX -n $NS ls > $SNAP/helm-ls.txt
kubectl --context $CTX -n $NS get deploy mongodb-enterprise-operator -o yaml > $SNAP/operator-deploy.yaml
kubectl --context $CTX -n $NS get pods -o wide > $SNAP/pods.txt
kubectl --context $CTX get mongodb,mongodbusers,opsmanagers -A -o yaml > $SNAP/crs.yaml
kubectl --context $CTX -n $NS get sts -o yaml > $SNAP/sts.yaml
kubectl --context $CTX -n $NS get pvc -o yaml > $SNAP/pvc.yaml
kubectl --context $CTX -n $NS logs deploy/mongodb-enterprise-operator --since=1h > $SNAP/operator-log-last1h.txt

echo "Snapshot saved to $SNAP"
```

Use this snapshot to compare object versions, generation numbers, and log signatures after the upgrade.

---

## Go / no-go

If every section above is GREEN, proceed with the upgrade. If any section is RED:

| Failure | Action |
|---|---|
| Operator not ready / crashlooping | Don't upgrade. Investigate operator first. |
| Webhook RBAC missing | Don't upgrade. Apply chart 0.4.2 first to install the wrapper RBAC. |
| Cert fingerprint mismatch | Restart operator; if still mismatched, fix RBAC. |
| Any MongoDB CR not Running | Don't upgrade. Reconcile to clean state first. |
| StorageClass missing | Don't upgrade. Fix infrastructure first. |
| Operator log has TLS / webhook errors | Don't upgrade. Resolve the symptom first. |
| OpsManager backup.phase=Failed only on test-003 | Acceptable (pre-existing STS immutable issue, not blocking). |
