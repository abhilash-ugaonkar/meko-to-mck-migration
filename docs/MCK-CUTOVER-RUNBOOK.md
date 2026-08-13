# MCK Cutover Runbook — per-region operational procedure

**Status:** validated end-to-end on **olaf/dev** (`k8s.cluster-001.d-use-1.braze.com`), 2026-08-05 → 2026-08-10.
**Applies to:** every remaining environment (development done; 5 prod regions pending).
**Supersedes** the step sequence in `PLATFORM-ENGR-WALKTHROUGH.md` §4, which still documents a
"step E" that no longer exists.

This is the *operational* runbook. For root-cause background on each gotcha see
`meko-to-mck-migration.md` (test-003 pilot findings).

---

## The sequence at a glance

```
STEP 0   OM chart 0.8.0 -> 0.9.3        SEPARATE WINDOW, days before cutover
         + one-time StatefulSet recreate      <-- the only disruptive step
─────────────────────────────────────────────────────────────────────────────
STEP A   scale MEKO to 0                 cutover window starts
STEP B   deploy MCK                      first install; applies crds/
STEP C   MCK reconciles all CRs          pods roll onto mongodb-kubernetes-* images
STEP D   verify                          webhook, clusters, users
─────────────────────────────────────────────────────────────────────────────
         SOAK  (~4 days on olaf)         MEKO stays installed at 0 replicas
STEP F   helm uninstall MEKO             rollback becomes a redeploy after this
STEP G   annotate StorageClass ownership MANUAL — the only one left
STEP H   flip createStorageClasses: true final PR + deploy
```

**There is no step E.** It was the `operatorLabels` flip, retired by the stable-label NetworkPolicy
selector in `mongodb-opsmanager` 0.9.3 (Gotcha 11). Ignore any doc that still lists it.

**Why step 0 is separate:** it is the *only* step that needs manual StatefulSet surgery. Doing it in
its own window days earlier makes the cutover itself hands-off. On test-003 (where 0.9.3 did not yet
exist) that surgery landed *inside* the cutover; on olaf it did not.

---

## Prerequisites

| Check | Command / where |
|---|---|
| MEKO on 1.33.0 | `kubectl get deploy mongodb-enterprise-operator -n mongodb -o jsonpath='{.spec.template.spec.containers[0].image}'` |
| MCK ECR repos exist (5) | `aws ecr describe-repositories --repository-names quay/mongodb/mongodb-kubernetes ...` |
| MCK chart pin for the region | `apps/mongodb-k8s-controller/config/<env>/config.yaml` — **must exist**, no global pin by design |
| `createStorageClasses: false` | `apps/mongodb-k8s-controller/values/<env>/<region>/values.yaml` |
| Jenkins deploy job | `k8s-mongodb-k8s-controller-<env>-deploy` |
| MongoDBUser audit | see *Pre-flight* below |
| StorageClass render vs live | see *Pre-flight* below |

### Pre-flight 1 — MongoDBUser audit (do this days before)

MCK surfaces pre-existing Ops Manager failures far more loudly than MEKO, in a ~10s reconcile loop.
Clear them first so migration problems are not lost in known noise.

```bash
for ns in mongodb mongodb-<env>; do
  kubectl get mongodbusers -n $ns --no-headers | awk '$2!="Updated"'
done
```

Two failure classes seen on olaf:
- `Role flushMongos@admin doesn't exist` → create the custom role in the **Ops Manager UI**
- `Secret "datadog-creds-platform" not found` → create the Secret, or delete the resource if obsolete

### Pre-flight 2 — StorageClass render vs live

StorageClass `parameters` are **immutable**. A mismatch only surfaces at STEP H, after MEKO is gone —
the worst possible moment. Verify in advance that MCK's render matches live byte-for-byte on
`provisioner`, `parameters`, `mountOptions`, `reclaimPolicy`, `volumeBindingMode`,
`allowVolumeExpansion`.

```bash
helm template mongodb-k8s-controller <chart> -f <region-values>.yaml --namespace mongodb \
  | yq 'select(.kind=="StorageClass")'
kubectl get sc <name> -o yaml
```

**Which classes each region has** (verified 2026-08-05, all matched):

| Region | MEKO-owned StorageClasses |
|---|---|
| dev, JP-01, KR-01, AU-01, ID-01 | `mongodb-gp3-xfs` |
| **US-10** | `mongodb-gp3-xfs` **and `mongodb-gp3-custom-kms`** |

US-10 therefore needs **two** annotates at STEP G. `data-*` PVCs use `mongodb-gp3-xfs`, `logs-*` use
`mongodb-gp3-custom-kms`; both share one KMS key.

---

## STEP 0 — Ops Manager chart 0.8.0 → 0.9.3  (separate window)

Add `apps/mongodb-opsmanager/config/<env>/config.yaml` pinning `0.9.3`, merge, deploy via
`k8s-mongodb-opsmanager-<env>-deploy` (`DRY_RUN=true` first, then `false`, IMPACT/RISK **MEDIUM**).

**0.9.3 delivers two things:** the NetworkPolicy admits *either* operator (so nothing to flip at
cutover), and `excludeChartVersionLabel` stops the chart stamping version labels onto the
`MongoDBOpsManager` CR — labels the operator propagates onto immutable `volumeClaimTemplates`.

### ⚠️ Expected: the deploy succeeds, then the operator fails

**A green DRY_RUN does not predict this.** Helm only updates the CR; the error is raised later by the
operator. Expect `DRY_RUN=SUCCESS`, real deploy `SUCCESS`, and then:

```
AppDB=Failed
StatefulSet.apps "mdb-opsmgr-db" is invalid: spec: Forbidden: updates to statefulset
spec for fields other than 'replicas', 'ordinals', 'template', 'updateStrategy',
'revisionHistoryLimit', 'persistentVolumeClaimRetentionPolicy' and 'minReadySeconds'
are forbidden
```

### The fix — orphan-delete, in this order

The operator surfaces the AppDB first and only raises the backup-daemon error once AppDB is healthy.

```bash
kubectl delete sts mdb-opsmgr-db -n mongodb --cascade=orphan
# wait for Running before continuing:
kubectl get opsmanager mdb-opsmgr -n mongodb \
  -o jsonpath='{.status.applicationDatabase.phase}{"\n"}'
kubectl delete sts mdb-opsmgr-backup-daemon -n mongodb --cascade=orphan
```

**`--cascade=orphan` is mandatory** — the AppDB is a live 3-member replica set. Orphan-delete removes
only the StatefulSet object; the pods keep serving and the operator adopts them into the new one.

### Before / after (olaf, 2026-08-05)

```
MongoDBOpsManager CR labels
  before  {"app.kubernetes.io/managed-by":"Helm",
           "app.kubernetes.io/version":"7.0.14",
           "helm.sh/chart":"mongodb-opsmanager-0.8.0"}
  after   {"app.kubernetes.io/managed-by":"Helm"}

AppDB volumeClaimTemplate labels
  before  same three labels        <-- the propagation that made VCT immutable-blocked
  after   {"app.kubernetes.io/managed-by":"Helm"}

NetworkPolicy mdb-opsmgr-svc, operator ingress selector
  before  {component: controller,
           instance: mongodb-enterprise-operator,
           name:     mongodb-enterprise-operator}
  after   {component: controller}          <-- admits MEKO *and* MCK

StatefulSets            uid before      uid after       result
  mdb-opsmgr-db         79329b78...     d0553bc2...     RECREATED (generation=1)
  mdb-opsmgr-backup-d.  d1453d24...     f98dae30...     RECREATED (generation=1)
  mdb-opsmgr            08efe6bb...     08efe6bb...     untouched (no VCT)

Pods:  9/9 UIDs IDENTICAL, restart counts unchanged  -> ADOPTED, not replaced
Phases: OM=Running AppDB=Running Backup=Running
```

**This is the last StatefulSet surgery that region will ever need.** With no version label left on
either VCT, all future OM chart bumps update in place.

---

## STEP A — scale MEKO to 0

```bash
kubectl scale deployment mongodb-enterprise-operator -n mongodb --replicas=0
```

```
$ kubectl get deploy mongodb-enterprise-operator -n mongodb
NAME                          READY   UP-TO-DATE   AVAILABLE   AGE
mongodb-enterprise-operator   0/0     0            0           2y66d

$ kubectl get pods -n mongodb | grep -c mongodb-enterprise-operator
0
```

Data plane is untouched — MongoDB pods and Ops Manager keep running; only reconciliation stops.

**Must precede STEP B.** MCK has no label- or annotation-based ownership filtering — the only scoping
is `watchNamespace`. The moment it starts it reconciles *every* MongoDB CR in scope. Two operators
reconciling the same CRs is the confirmed high-severity risk (Gotcha 6).

**Revert:** `kubectl scale deployment mongodb-enterprise-operator -n mongodb --replicas=1` — seconds, zero impact.

---

## STEP B — deploy MCK

Jenkins `k8s-mongodb-k8s-controller-<env>-deploy`, `DRY_RUN=true` first, then:

```
MASTHEAD_APPLICATION = mongodb-k8s-controller
MASTHEAD_TARGET      = <env>
MASTHEAD_CLUSTER     = <cluster fqdn>
DRY_RUN              = false
IMPACT / RISK        = MEDIUM
```

```
Output from successful 'helm upgrade':
NAME: mongodb-k8s-controller
STATUS: deployed
```

**If the region has no config overlay, the job fails here by design** — this is correct, not a bug:

```
level=error msg=failed to deploy to the cluster error=failed evaluating chart version:
failed getting config for key and template helm.chart.version: unable to find config at
template helm.chart.version for cluster <fqdn> in any files
```

### What a clean first install looks like (olaf)

```
23 objects added, 0 changed:
   4 ClusterRole    2 ClusterRoleBinding   1 Deployment
   1 NetworkPolicy  2 Role                 6 RoleBinding    7 ServiceAccount

0 StorageClass rendered          <-- proves createStorageClasses: false
NetworkPolicy named mongodb-k8s-controller, NOT mongodb-operator (no collision with MEKO)
resources land in BOTH watch namespaces (mongodb and mongodb-<env>)
```

The 4 MCK-only CRDs appear here — Helm applies `crds/` on **install** only:

```
$ kubectl get crd | grep -E 'clustermongodbroles|mongodbsearch|mongodbcommunity|voyageais'
clustermongodbroles.mongodb.com                 2026-08-06T17:25:38Z
mongodbcommunity.mongodbcommunity.mongodb.com   2026-08-06T17:25:38Z
mongodbsearch.mongodb.com                       2026-08-06T17:25:38Z
voyageais.ai.mongodb.com                        2026-08-06T17:25:38Z
```

### 🛑 CHECKPOINT — last free exit

Verify **before** pods start rolling. Reverting here costs nothing; after STEP C it costs a second
full restart.

```bash
kubectl get pods -n mongodb | grep mongodb-kubernetes-operator      # 1/1 Running
kubectl logs -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator --tail=200 \
  | grep '"level":"error"'                                          # expect none
kubectl get sc <name> -o yaml | grep release-name                   # still MEKO — correct
```

Watch specifically for `ImagePullBackOff` (missing ECR repo) and
`Index mdbsearch-for-mongodbresourceref-index does not exist` (someone scoped `watchedResources`).

---

## STEP C — MCK reconciles

Automatic. MCK pushes new automation config to Ops Manager; the image prefix flips
`mongodb-enterprise-*` → `mongodb-kubernetes-*` and every MongoDB pod rolls, StatefulSet by
StatefulSet. **PVCs, StatefulSet names and Service names are all preserved.**

```bash
kubectl get mongodb -n mongodb-<env> -w
kubectl get sts -n mongodb-<env> \
  -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
```

`Pending` on the MongoDB CRs is the normal in-flight state, not an error.

```
progress (olaf, 14 StatefulSets)
  early   12 mongodb-enterprise-database-ubi:1.33.0
           2 mongodb-kubernetes-database:1.9.1
  done    14 mongodb-kubernetes-database:1.9.1
          50/50 pods 1/1 Running
```

### ⭐ What must NOT happen here

```
OM-side StatefulSets     uid before      uid after       result
  mdb-opsmgr-db          d0553bc2...     d0553bc2...     UNCHANGED — no surgery
  mdb-opsmgr-backup-d.   f98dae30...     f98dae30...     UNCHANGED — no surgery
```

Because STEP 0 already stripped the version labels, MCK adopts both Ops Manager StatefulSets and
rolls the AppDB **in place** (`mongodb-agent-ubi:108.0.2.8729-1` → `mongodb-agent:108.0.12.8846-1`,
generation 1 → 2). If you see the immutable-VCT error here, STEP 0 was skipped or incomplete.

> **Note on pod UIDs — the opposite of STEP 0.** At STEP 0 the *StatefulSet* UIDs change and the
> *pod* UIDs do not (adoption). At STEP C the *StatefulSet* UIDs stay and the *pod* UIDs change
> (rolling update onto new images). Both are correct; do not use one as the test for the other.

---

## STEP D — verify

```bash
kubectl get mongodb -n mongodb-<env>          # all Running
kubectl get pods -n mongodb-<env> | grep -vc Running    # 0
kubectl get opsmanager mdb-opsmgr -n mongodb \
  -o jsonpath='OM={.status.opsManager.phase} AppDB={.status.applicationDatabase.phase} Backup={.status.backup.phase}{"\n"}'
for ns in mongodb mongodb-<env>; do kubectl get mongodbusers -n $ns --no-headers | awk '$2!="Updated"'; done
```

Compare the MongoDBUser list against the pre-flight baseline — it should be **identical**. New
entries mean MCK surfaced something; unchanged means no regression.

### Webhook — do NOT check for Helm ownership

`PLATFORM-ENGR-WALKTHROUGH.md` describes MCK "re-owning" the `ValidatingWebhookConfiguration`. That
is **wrong**: it is not Helm-managed at all (no `meta.helm.sh/release-name`, no labels). The operator
creates it at **runtime**; MCK simply recreates it pointing at its own Service.

Check the wiring instead:

```bash
kubectl get svc operator-webhook -n mongodb -o jsonpath='{.spec.selector}{"\n"}'
# {"app.kubernetes.io/name":"mongodb-kubernetes-operator"}
kubectl get endpoints operator-webhook -n mongodb -o jsonpath='{.subsets[*].addresses[*].ip}{"\n"}'
kubectl get pods -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator \
  -o jsonpath='{.items[0].status.podIP}{"\n"}'
# the two IPs must match
```

---

## SOAK — leave MEKO installed at 0 replicas

**Do not run STEP F in the cutover window.** MEKO at 0 costs nothing and keeps rollback a single
`kubectl scale`. olaf soaked ~4 days with zero operator errors before uninstalling.

---

## STEP F — uninstall MEKO

```bash
helm list -n mongodb
kubectl get deploy mongodb-enterprise-operator -n mongodb     # confirm 0/0
helm uninstall mongodb-enterprise-operator -n mongodb
```

No extra flags — `keepResources: true` is already the chart default.

```
$ helm list -n mongodb
NAME                          NAMESPACE  REVISION  STATUS     CHART                                APP VERSION
mongodb-enterprise-operator   mongodb    26        deployed   mongodb-enterprise-operator-0.11.0   1.33.0
mongodb-k8s-controller        mongodb    1         deployed   mongodb-k8s-controller-0.2.0         1.9.1
mongodb-opsmanager            mongodb    17        deployed   mongodb-opsmanager-0.9.3             7.0.14

$ kubectl get deploy mongodb-enterprise-operator -n mongodb
NAME                          READY   UP-TO-DATE   AVAILABLE   AGE
mongodb-enterprise-operator   0/0     0            0           2y66d

$ helm uninstall mongodb-enterprise-operator -n mongodb
These resources were kept due to the resource policy:
[ClusterRoleBinding] braze-mongodb-enterprise-operator-webhook-binding
[ClusterRole] braze-mongodb-enterprise-operator-webhook
[StorageClass] mongodb-gp3-xfs
[NetworkPolicy] mongodb-operator

release "mongodb-enterprise-operator" uninstalled
```

Verify after — 2 releases remain, CRDs survive (Helm never deletes CRDs), data plane untouched:

```
$ helm list -n mongodb          -> mongodb-k8s-controller, mongodb-opsmanager
$ kubectl get crd | grep -c mongodb    -> 9
$ kubectl get mongodb -n mongodb-<env> -> all Running
```

**After this, rollback is no longer a scale** — it is a Jenkins redeploy of `mongodb-enterprise-operator`
(the app config still exists, dev pinned chart `0.11.0`). All RBAC, NetworkPolicy, StorageClass and
CRDs were retained, so that path remains viable.

---

## STEP G — transfer StorageClass ownership  (MANUAL — the only one left)

`helm uninstall` preserves the StorageClass but does **not** update its annotations, so it still
points at a release that no longer exists (Gotcha 9). Until transferred, STEP H fails with
`invalid ownership metadata`.

```
$ kubectl get sc mongodb-gp3-xfs \
  -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}'
mongodb-enterprise-operator

$ kubectl annotate storageclass mongodb-gp3-xfs \
  meta.helm.sh/release-name=mongodb-k8s-controller \
  meta.helm.sh/release-namespace=mongodb --overwrite
storageclass.storage.k8s.io/mongodb-gp3-xfs annotated

$ kubectl get sc mongodb-gp3-xfs \
  -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}'
mongodb-k8s-controller
```

**US-10: repeat for `mongodb-gp3-custom-kms`.**

Kept manual deliberately: Helm has no "hand this object to another release" operation, and this is
metadata-only and fails safe. Do **not** substitute `helm upgrade --take-ownership` — it disables
ownership checking for the *entire* release, not just this object.

---

## STEP H — flip `createStorageClasses: true`

PR against `apps/mongodb-k8s-controller/values/<env>/<region>/values.yaml`, then deploy
(`DRY_RUN=true` first, IMPACT/RISK **LOW** — metadata only).

### Expected diff — label churn, nothing else

The StorageClass **survives** the uninstall, so `helm diff` reports **`has changed`**, not
`has been added`. That is correct.

```
mongodb, mongodb-gp3-xfs, StorageClass (storage.k8s.io) has changed:
-     app.braze.com/product:      mongodb-enterprise-operator
+     app.braze.com/product:      mongodb-k8s-controller
-     app.kubernetes.io/instance: mongodb-enterprise-operator
+     app.kubernetes.io/instance: mongodb-kubernetes-operator
-     app.kubernetes.io/name:     mongodb-enterprise-operator
-     app.kubernetes.io/version:  1.33.0
-     helm.sh/chart:              mongodb-enterprise-operator-0.11.0
+     app.kubernetes.io/name:     mongodb-kubernetes-operator
+     app.kubernetes.io/version:  1.9.1
+     helm.sh/chart:              mongodb-k8s-controller-0.2.0
```

**🛑 STOP only if** a `+`/`-` line touches `parameters`, `provisioner`, `mountOptions`,
`reclaimPolicy`, `volumeBindingMode` or `allowVolumeExpansion`. Those are immutable and the apply
will fail. Label churn is expected. Exactly **one** resource should appear in the diff.

### Final verification

```
$ kubectl get sc mongodb-gp3-xfs -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}'
mongodb-k8s-controller

$ helm get manifest mongodb-k8s-controller -n mongodb | grep -c 'kind: StorageClass'
1

$ kubectl get sc mongodb-gp3-xfs -o jsonpath='{.provisioner} {.parameters} {.mountOptions}{"\n"}'
ebs.csi.aws.com {"csi.storage.k8s.io/fstype":"xfs","encrypted":"true","iops":"3000","type":"gp3"} ["noatime"]
   ^ immutable spec unchanged

$ helm list -n mongodb        -> mongodb-k8s-controller (rev 2), mongodb-opsmanager
$ kubectl get pods -n mongodb-<env> | grep -vc Running   -> 0
$ kubectl logs -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator --since=1h \
    | grep -c '"level":"error"'                          -> 0
```

---

## Rollback summary

| After | Revert | Cost |
|---|---|---|
| STEP A | `kubectl scale ... --replicas=1` | seconds, zero impact |
| STEP B | `helm uninstall mongodb-k8s-controller -n mongodb` + scale MEKO to 1 | near-zero; the 4 new CRDs remain (harmless, MEKO ignores them) |
| **STEP C** | scale MCK to 0, MEKO to 1; MEKO re-pushes its automation config | **expensive — a second full rolling restart** |
| STEP F | Jenkins redeploy of `mongodb-enterprise-operator` | fresh Helm install |
| STEP G/H | re-annotate / revert the PR | metadata only |

**Never at risk at any step:** PVC data, the MongoDB CRs (shared `mongodb.com/v1` — both operators
read them), CRDs, Ops Manager AppDB and automation history, per-cluster `<cluster>-state` ConfigMaps.

**⚠️ Untested:** rolling back *after* STEP C — MEKO reconciling CRs MCK has already touched — was
never exercised. The schema is shared so it should work, but it is unproven.

---

## Known-benign noise

| Symptom | Verdict |
|---|---|
| `level=error msg=failed sending metrics to datadog ... i/o timeout` | Jenkins→Datadog, unrelated |
| MongoDB CRs `Pending` during STEP C | normal in-flight state |
| Secret diffs on every `mongodb-opsmanager` diff | SOPS re-encryption drift |
| StorageClass `has changed` at STEP H | label churn only — see STEP H |

---

## Post-cutover follow-ups (not per-region)

1. **MCK chart has no CRD-upgrade path.** Helm applies `crds/` on install only. Live CRDs on
   un-migrated clusters are `generation=1` from 2024-06 — the entire MEKO 1.26→1.33 walk updated
   none. Only migrated clusters have current CRDs. A CRD drift check in CI is the cheapest first win;
   a 1.9.x → 2.x upgrade will hit this.
2. **`mongodb-opsmanager` 0.9.4** — `appVersion` is stale at `7.0.14` while every environment runs
   Ops Manager `7.0.23`; bundle with the missing `CHANGELOG.md`.

---

## Automated validation — `scripts/mck-validate.sh`

Read-only. Never mutates the cluster. Run the matching step before and after each stage; with
`--jira` the markdown report is posted as a comment on that region's sub-task.

```bash
./scripts/mck-validate.sh --context <kube-ctx> --ns-extra mongodb-<env> \
                          --step <step> [--jira MONGO-####]
```

| Step | When | What it proves |
|---|---|---|
| `pre-step0` | before OM 0.9.3 | MEKO 1.33, CR still on 0.8.0, VCTs carry the version labels, everything healthy. **Saves the baseline.** |
| `post-step0` | after 0.9.3 + orphan-deletes | version labels gone from CR *and* both VCTs, NP selector no longer MEKO-specific, **StatefulSet UIDs changed**, **pod UIDs unchanged** (adopted) |
| `pre-cutover` | before STEP A | STEP 0 actually done, NP admits MCK, MCK not yet installed, lists MEKO-owned StorageClasses. **Saves the baseline.** |
| `post-cutover` | after STEP C/D | MCK sole operator, 4 CRDs present, images flipped, **OM StatefulSet UIDs unchanged** (no surgery needed), webhook wired to MCK, no NEW MongoDBUser failures |
| `post-uninstall` | after STEP F | MEKO release gone, `resource-policy: keep` resources retained, CRDs survive |
| `final` | after STEP G/H | every `mongodb-gp3*` StorageClass owned by `mongodb-k8s-controller` and present in the release manifest |

Exit code is non-zero if any check fails, so it can gate a pipeline.

**Two checks worth calling out**, because both encode mistakes made during the olaf run:

- `post-cutover` asserts the OM StatefulSet UIDs are **unchanged**, while `post-step0` asserts they
  **changed**. The test inverts between the two stages — each is the wrong assertion for the other.
- The webhook check compares the Service selector and endpoint IP against the operator pod IP. It
  deliberately does **not** look for a Helm release annotation: the
  `ValidatingWebhookConfiguration` is created by the operator at runtime and is not Helm-owned, so
  an ownership check always reads as a false failure.

### Verifying MCK is genuinely reconciling

Deleting a mongod pod does **not** test MCK — the StatefulSet controller recreates it. Annotating a
CR does **not** either: MCK uses `GenerationChangedPredicate`, so metadata-only edits are correctly
ignored (annotations do not bump `metadata.generation`).

The valid test is to restart the operator, which forces a full list-and-reconcile of every watched
resource:

```bash
kubectl delete pod -n mongodb -l app.kubernetes.io/name=mongodb-kubernetes-operator
```

Expect, within ~60s: reconcile activity for every ShardedCluster, the AppDB, OpsManager and all
MongoDBUsers; shard topology echoed back into status; and zero error-level lines. Verified on olaf —
the operator returned in 8s and re-adopted all resources with the data plane untouched.
