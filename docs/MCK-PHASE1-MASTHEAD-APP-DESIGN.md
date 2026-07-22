# MCK Phase 1 — Masthead App Design

**JIRA:** MONGO-1690 (MEKO 1.33 to MCK Migration)
**Date:** 2026-07-20
**Target:** Braze wrapper chart `0.2.0` / MCK **1.9.1**
**Status:** Approved design — proceed to PoC on test-003

---

## 1. Purpose

Create the MCK masthead app `braze-deployments/apps/mongodb-k8s-controller/` so MCK can be
deployed through the standard masthead + Jenkins path, and validate it on test-003.

This is Phase 1 prerequisite #2. Prerequisite #1 (ECR) is complete for the five production
regions (MONGO-1745).

---

## 2. Findings that shaped this design

### 2.1 Version target: MCK 1.9.1, not 1.8.0 or 1.9.0

| Version | Released | Notes |
|---|---|---|
| 1.8.0 | 1 Apr 2026 | What the original test-003 pilot ran |
| 1.8.1 | 21 May 2026 | Pilot already behind the 1.8.x line |
| 1.9.0 | 30 Jun 2026 | Locally vendored in `feat/mck-1.9.0-migration` |
| **1.9.1** | **2 Jul 2026** | **Target** |

Going to 1.8.0 now would mean a second fleet-wide operator walk later; MongoDB mandates
sequential operator upgrades, so the rollout cost would be paid twice.

1.9.1 is preferred over 1.9.0 because its two fixes land squarely in Braze's blast radius:

1. `401 TOO_MANY_GROUP_TAGS` — the operator tagged the Ops Manager project with the namespace
   of every MongoDBUser. Braze runs many MongoDBUser resources across namespaces.
2. `automation-agent-stderr.log` could grow unbounded and fill the PVC — production-severity
   on large sharded clusters.

A third 1.9.1 change (MongoDBSearch requiring Ops Manager >= 8.0.25) does not apply — Braze
does not use Search and runs Ops Manager 7.0.x.

### 2.2 The 1.8.0 -> 1.9.x delta is additive; the pilot mostly still holds

No values key was renamed or removed. Additions only: `voyageai`, `operator.clusterIdentity.clusterName`,
`multiCluster.memberClusterRequiredHealthyStreak`, OpenTelemetry `0.64.0 -> 1.70.1` plus a new
`search.metricsForwarderImage`, and image version bumps. Operator Deployment changes are additive
env vars, each conditional. RBAC adds only `ai.mongodb.com/voyageais`.

**The one behavioural delta is `securityContext` hardening** on the operator pod:
`seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`.
This is the specific thing the test-003 PoC must exercise.

Existing pilot findings (dual reconciliation, StorageClass annotation, backup-daemon STS
immutability, Ops Manager role mismatches) are orthogonal to the delta and remain valid.

### 2.3 Sample TLS template — resolved, no gate needed

Prerequisite #4 is closed by inspection. The subchart default is:

```yaml
community:
  resource:
    tls:
      enabled: false
      useCertManager: true
```

and `mongodbcommunity_cr_with_tls.yaml` is guarded by
`{{- if and .Values.community.resource.tls.enabled .Values.community.resource.tls.useCertManager }}`.
With `enabled: false` the sample `Issuer`, `Certificate`, and `MongoDBCommunity` resources do not
render. No values gate is required — only an assertion that this stays true.

### 2.4 Defect: wrapper `watchedResources` is dead config

`charts/mongodb-k8s-controller/values.yaml:43` defines a **top-level** `watchedResources`, but no
template consumes it and it is not nested under the `mongodb-kubernetes:` subchart block. The
subchart's real key is `mongodb-kubernetes.operator.watchedResources`, which in 1.9.x defaults to:

```
mongodb, opsmanagers, mongodbusers, mongodbcommunity, mongodbsearch, voyageais
```

So the operator would watch three resource types the wrapper comment claims it does not.
Fix in the chart PR by moving the key under the subchart block.

### 2.5 Registry key delta: MCK drops `initAppDb` / `appDb`

| Registry key | MEKO | MCK 1.9 |
|---|---|---|
| `operator`, `database`, `initDatabase`, `initOpsManager`, `opsManager`, `agent` | yes | yes |
| `initAppDb`, `appDb` | yes | **removed** |
| `versionUpgradeHook`, `readinessProbe` | no | added (Community reconciler only) |

`registry.opsManager` and `registry.initOpsManager` **are** present in MCK and are consumed by
`operator.yaml` (lines 185, 187, 258, 265). MCK manages Ops Manager images; after cutover MCK owns
all CRs including OpsManager.

AppDB images are no longer configured via dedicated registry keys. They resolve from the `mongodb:`
block instead:

```yaml
mongodb:
  name: mongodb-enterprise-server
  repo: quay.io/mongodb        # overridden per-region to the ECR path
  appdbAssumeOldFormat: false
```

**Consequence:** do not carry MEKO's `initAppDb` / `appDb` into the MCK values files. They are
unknown keys in MCK and would be silently ignored — the file would look correct while AppDB
silently fell back to the public `quay.io/mongodb` registry instead of ECR. `mongodb.repo` is
load-bearing for AppDB, not just for database images.

**Pre-flight check:** `quay/mongodb/mongodb-enterprise-server` must exist in each spoke ECR.
Confirmed present in the hub account (us-east-1, us-west-2); verify per production region before
the rollout PRs.

### 2.6 `operatorLabels` — resolved, plus a pre-cutover hazard

The Phase 1 `operatorLabels` question is answered by `K8S-OBJECT-IMPACT-MATRIX.md` §3c and
TDR-v2 §1.3, with three corrections from checking live state.

**(a) The v0.9.3 NetworkPolicy fix is not deployed, and is not on master.**
`origin/master` has `mongodb-opsmanager` at **0.9.2**. Version 0.9.3 — which makes the operator
pod selector values-driven — exists only on the unmerged MCK branches (commit `f3b921a4`, the same
commit that adds the MCK wrapper chart). braze-deployments pins the app to **0.8.0** globally, with
no per-environment overrides.

The TDR-v2 pre-flight checklist item *"`mongodb-opsmanager` chart v0.9.3 is deployed (NetworkPolicy
fix)"* is therefore **unmet**. v0.9.3 ships as part of this work, not as a completed prerequisite.

**(b) HAZARD: the v0.9.3 default is MCK-forward, and nothing overrides it.**

```yaml
# charts/mongodb-opsmanager/values.yaml (0.9.3)
operatorLabels:
  name: mongodb-kubernetes-operator
  instance: mongodb-kubernetes-operator
```

No values file in braze-deployments overrides `operatorLabels`. So bumping `mongodb-opsmanager`
from 0.8.0 to 0.9.3 **before** the MCK cutover would immediately point the NetworkPolicy at MCK
operator labels while **MEKO is still the live operator** — MEKO loses port 8080 ingress to
Ops Manager and every reconcile in that region fails. A routine-looking chart bump becomes a
regional outage.

Guard: pin `operatorLabels` to MEKO values explicitly in the per-environment values files until
each region cuts over, then flip forward as Phase 1 step E. Relying on a default that is correct
only *after* a future migration is the failure mode to avoid.

**(c) Only 1 of 3 NetworkPolicies uses `operatorLabels`, not 3.**
`K8S-OBJECT-IMPACT-MATRIX.md` §3a marks `mdb-opsmgr-svc`, `mdb-opsmgr-appdb`, and
`mdb-opsmgr-backup-daemon` as all requiring the selector update. In
`templates/networkpolicy.yaml`, `operatorLabels` appears only twice — both inside the `-svc`
policy's single `podSelector`. The other two select Ops Manager's own components
(`app: mdb-opsmgr-db-svc`, `app: mdb-opsmgr-svc`), not operator pods. The cutover surface is one
policy. §3a of the impact matrix should be corrected.

---

## 3. Approach

**Scaffold everything; pin only test.**

`app.yaml` and all `values/` files are created for every environment in one PR — these are static
facts (ECR account, `watchNamespace`, labels) that do not change between operator versions.
`config/` version overlays are created **only for test**. Production and development overlays are
added per-region at rollout time, each under its own JIRA.

Rationale: this mirrors the MEKO precedent, where the app was built once (braze-deployments #25775)
and each of six subsequent operator steps was a one-line chart version bump:

| Chart | Operator | test PR | prod PR |
|---|---|---|---|
| 0.7.0 | MEKO 1.29 | #25859 | #25861 |
| 0.8.0 | MEKO 1.30 | #25879 | #25883 |
| 0.9.0 | MEKO 1.31 | #25911 | #25913 |
| 0.10.0 | MEKO 1.32 | #25950 | #25952 |
| 0.11.0 | MEKO 1.33 | #26283 | #26285 |

The masthead app is the vehicle, not the payload. A values file with no corresponding `config/`
overlay is inert, so no production region can deploy until someone deliberately adds its overlay.

---

## 4. File layout

```
apps/mongodb-k8s-controller/
├── app.yaml
├── config/
│   ├── config.yaml                 # default chart version
│   └── test/config.yaml            # 0.2.0  <- ONLY pinned environment
└── values/
    ├── values.yaml                 # empty (matches MEKO)
    ├── test/us-west-2/values.yaml
    ├── development/us-east-1/values.yaml
    └── production/
        ├── ap-northeast-1/values.yaml
        ├── ap-northeast-2/values.yaml
        ├── ap-southeast-2/values.yaml
        ├── ap-southeast-3/values.yaml
        └── us-east-1/k8s.cluster-010.p-use-1.braze.com/values.yaml
```

`config/production/*` and `config/development/` are intentionally absent.

---

## 5. `app.yaml`

Mirrors `mongodb-enterprise-operator/app.yaml` exactly, changing only the chart reference:

- `chart: braze/mongodb-k8s-controller`
- `version: { type: config, template: helm.chart.version }`
- `namespace: mongodb`
- `config.tagHierarchy: [environment, region]`
- `values: { perCluster: true, type: tagHierarchy, filenames: [values.yaml, secrets.yaml] }`
- Same 7 targets: test, development, production-id-01, production-aus-01, production-us-east-10,
  production-jp-01, production-kr-01

Note: the ap-southeast-2 target is named `production-aus-01` while its watched namespace is
`mongodb-au01`. This mismatch is inherited from the MEKO app and is reproduced deliberately —
do not "correct" either name.

---

## 6. Values files

Top-level subchart key is **`mongodb-kubernetes:`** (MEKO used `enterprise-operator:`).

| Environment | `watchNamespace` | ECR account |
|---|---|---|
| test / us-west-2 | not set — inherits wrapper default `*` | 585170621372 (hub, us-west-2) |
| development / us-east-1 | `mongodb,mongodb-us01` | 585170621372 (hub, us-east-1) |
| production / us-east-1 | `mongodb,mongodb-us10` | 296062576336 |
| production / ap-northeast-1 | `mongodb,mongodb-jp01` | 411960113580 |
| production / ap-northeast-2 | `mongodb,mongodb-kr01` | 531472035254 |
| production / ap-southeast-2 | `mongodb,mongodb-au01` | 127214160896 |
| production / ap-southeast-3 | `mongodb,mongodb-id01` | 767397912633 |

Each values file sets:

- `registry.{operator,database,initDatabase,initOpsManager,opsManager,agent}` -> that account's
  `<acct>.dkr.ecr.<region>.amazonaws.com/quay/mongodb`
- `mongodb.repo` -> same path (load-bearing for AppDB; see 2.5)
- **not** `initAppDb` / `appDb`
- `brazeLabels.deploymentEnv` and `brazeLabels.costCenter` copied from the MEKO equivalents
- US-10 only: the two `storageClasses` entries with its KMS key ARN

---

## 7. helm-charts PR

1. Re-vendor `1.9.0 -> 1.9.1`: `Chart.yaml` dependency version, `Chart.lock`, dependency tarball,
   `appVersion: "1.9.1"`. Wrapper chart version `0.2.0`.
2. Fix `watchedResources` (2.4): move under `mongodb-kubernetes.operator.watchedResources`, scoped
   to `mongodb, opsmanagers, mongodbusers`.
3. Add the TLS render assertion (2.3): `helm template` must emit zero `MongoDBCommunity`, `Issuer`,
   and `Certificate` objects.

Note: branch `feat/mck-1.9.0-migration` is local-only. Remote branches
`feat/mck-operator-migration` and `rc-mck-operator-migration` carry chart `0.1.0` / MCK 1.8.0 from
2026-04-09. The chart has never been merged to master.

---

## 8. Validation — PoC on test-003

1. `helm template` diff of rendered manifests, 1.8.0 pilot vs 1.9.1.
2. Assert zero `MongoDBCommunity` / `Issuer` / `Certificate` objects.
3. Assert the operator watches only `mongodb`, `opsmanagers`, `mongodbusers`.
4. Deploy to test-003 and verify the **`securityContext` hardening** — the only behavioural delta.
5. Confirm images pull from hub us-west-2 ECR. Those repos are `IMMUTABLE`, which is fine:
   immutability only blocks re-importing an existing tag, and 1.9.1 is a new tag.
6. Re-check the known pilot findings: dual reconciliation, StorageClass annotation ownership,
   backup daemon STS, Ops Manager role mismatches.

---

## 9. Out of scope

- **MCK Jenkins jobs** for dev/prod (prerequisite #3) — separate ticket.
- **ECR gap in hub us-east-1** — the development cluster's registry (585170621372, us-east-1) has
  all eight MEKO repos but **zero** `mongodb-kubernetes*` repos. MONGO-1745 covered only the five
  production spokes. This blocks MCK on development only. Separate ticket, same
  `ecr-repository` module pattern.
- **Per-region production rollout** — each region gets its own JIRA and its own `config/` overlay.
- **Cutover mechanics** (scale MEKO to 0, then install MCK) — covered by the TDR.

---

## 10. Risks

| Risk | Severity | Mitigation |
|---|---|---|
| Dual reconciliation during coexistence | High | Scale MEKO to 0 as soon as the MCK pod is Running. Not exercised by this PR (config only). |
| `securityContext` hardening breaks the operator pod | Medium | The specific target of the test-003 PoC. |
| `watchedResources` fix changes behaviour vs. the 1.8.0 pilot | Medium | Covered by PoC step 3. |
| MEKO's `initAppDb`/`appDb` copied into MCK values | Medium | Silently ignored -> AppDB falls back to public quay.io. Called out explicitly in the PR description so reviewers diffing against MEKO do not think they were dropped by mistake. |
| `mongodb-enterprise-server` missing from a spoke ECR | Low | Pre-flight check per region before rollout PRs. |
| Production values land before production is validated | Low | No `config/` overlay means no deployable version. |
| **`mongodb-opsmanager` bumped to 0.9.3 before MCK cutover** | **High** | Its MCK-forward `operatorLabels` default would cut live MEKO off from Ops Manager port 8080 → all reconciles fail in that region. Pin `operatorLabels` to MEKO values per environment until cutover. See 2.6(b). |

---

## 11. Open items

- Confirm `quay/mongodb/mongodb-enterprise-server` exists in all five production spoke ECRs.
- File the follow-up ticket for the hub us-east-1 ECR gap.
- Correct `K8S-OBJECT-IMPACT-MATRIX.md` §3a: one NetworkPolicy uses `operatorLabels`, not three
  (see 2.6c).
- Decide where the MEKO `operatorLabels` pin lives — per-environment values in braze-deployments
  (preferred) or a chart default change (see 2.6b).

`operatorLabels` lockstep is otherwise **resolved** — see 2.6.

---

## 12. PoC Results — test-003 cutover executed (2026-07-21)

The full MEKO→MCK cutover was executed on test-003 with MCK **1.9.1**. It succeeded. The sharded
data cluster migrated with **zero manual intervention**; all manual steps were on the OpsManager
side and every one traced to a Braze-wrapper defect with a fix, not to MCK.

### Sequence run

1. Scale MEKO to 0.
2. Deploy `mongodb-opsmanager` 0.9.3-rc with `operatorLabels` flipped to MCK (NetworkPolicy admits
   MCK operator on port 8080). No-op diff except the label.
3. Install MCK (`0.2.0-rc`, `createStorageClasses: false`).
4. MCK reconciled: `srb-test` rolled StatefulSet-by-StatefulSet onto
   `mongodb-kubernetes-database:1.9.1`, PVCs preserved.

### Outcome

| Component | Result |
|---|---|
| `srb-test` sharded cluster | Running under MCK; in-place image roll, **no deletes** |
| AppDB, backup daemon | Required StatefulSet recreate (see below); then Running |
| OpsManager app | Running throughout |
| Data | Preserved (all PVCs/EBS untouched) |

### Findings (all captured in the runbook gotchas)

1. **`watchedResources` must not be scoped** on 1.9.x — the MongoDB reconciler needs
   `mongodbsearch`. Reverted to subchart default. (Runbook Gotcha 10.)
2. **AppDB + backup-daemon StatefulSet immutable error** — root cause is the `mongodb-opsmanager`
   chart stamping version-bearing labels onto the CR, which propagate to the immutable
   `volumeClaimTemplates`. Permanent fix ported from `mongodb-platform-clusters`
   (`excludeChartVersionLabel`); the sharded-cluster chart already had it, which is why the data
   cluster migrated cleanly. (Runbook Gotcha 8.)

### What remains wrapper-induced friction (design work, not MCK limitations)

- **StorageClass ownership** — both operator wrappers Helm-manage the same cluster-scoped
  `mongodb-gp3-xfs`. Recommend extracting it to a dedicated infra chart / Terraform so neither
  operator owns it.
- **NetworkPolicy `operatorLabels`** — the OM NetworkPolicy gates on the operator's pod-name label,
  which changes at cutover. Recommend gating on a stable label or namespace so no flip is needed.

The official MongoDB migration guide (`/tutorial/migrate-to-mck/`) requires none of these steps —
they are entirely artifacts of the Braze Helm-wrapper owning/renaming resources MCK leaves alone.
