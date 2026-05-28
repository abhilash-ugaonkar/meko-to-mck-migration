# MEKO Chart Packaging Guide

Step-by-step recipe for bumping the `mongodb-enterprise-operator` wrapper chart to a new MEKO version and publishing it. Use this for every step of the 1.26 → 1.33 sequential walk (and any future MEKO bump).

**Working copy:** `~/Documents/GIT-BRAZE/helm-charts`

---

## Workflow doctrine (read first)

- **RCs are validated on test-003 only.** Push to an `rc-*` branch → CI publishes `0.<X>.0-rc<BUILD_NUMBER>` → deploy to test-003 → run the 5-check playbook (see `MEKO-POST-UPGRADE-VALIDATION.md`).
- **dev and prod never consume RC charts.** They only ever receive the stable version.
- **Finalize means master merge.** When test-003 RC is clean, open a non-`rc-` PR off master with `Chart.yaml` still at the clean target version (e.g., `0.5.0`). Merge → CI publishes clean `0.5.0` → roll to test-003 → dev → prod.
- **If a `braze-deployments` PR pins dev or prod to a `-rc<N>` chart, reject it.** That's workflow drift.

---

## Prerequisites

```bash
helm version   # any v3
helm repo list | grep -E "(mongodb|braze-helm)"
# Expect both:
#   mongodb     https://mongodb.github.io/helm-charts
#   braze-helm  https://artifactory.infra.braze.com/artifactory/braze-helm
```

If missing:
```bash
helm repo add mongodb https://mongodb.github.io/helm-charts
helm repo add braze-helm https://artifactory.infra.braze.com/artifactory/braze-helm
```

---

## Versioning rule (read once, internalize)

`Chart.yaml` `version:` always carries the **target stable version** (e.g., `0.5.0`). Never put `-rcN` in `Chart.yaml`.

Why: Jenkins auto-appends `-rc${BUILD_NUMBER}` on any non-master branch (`Jenkinsfile` lines 119-124). So:
- Push to `rc-meko-1.27-walk` with Chart.yaml `0.5.0` → Artifactory publishes `0.5.0-rc1` (build #1), `0.5.0-rc2` (build #2), etc.
- Merge to `master` with Chart.yaml `0.5.0` → Artifactory publishes clean `0.5.0`.

If you put `0.5.0-rc1` in Chart.yaml, you get `0.5.0-rc1-rc<BUILD>` (double-rc). Don't.

---

## Step 1 — Branch off master

```bash
cd ~/Documents/GIT-BRAZE/helm-charts
git checkout master
git pull --ff-only
git checkout -b rc-meko-<target>-walk     # e.g., rc-meko-1.27-walk
```

The `rc-` prefix is meaningful — it tells Jenkins to publish RC artifacts and skip version-check.

---

## Step 2 — Swap the subchart tarball

```bash
helm repo update mongodb

cd charts/mongodb-enterprise-operator/charts/
rm enterprise-operator-<old-version>.tgz
helm pull mongodb/enterprise-operator --version <new-version>
ls -la
# Expect:
#   braze-common-0.1.1.tgz
#   enterprise-operator-<new-version>.tgz
```

Verify size is reasonable (~30-50 KB; not zero):
```bash
ls -la enterprise-operator-<new-version>.tgz
```

---

## Step 3 — Update Chart.yaml

Edit `charts/mongodb-enterprise-operator/Chart.yaml`:

```yaml
version: 0.<X>.0                    # target stable; bump per walk step (no -rcN)
appVersion: "<new-MEKO-version>"    # e.g., "1.27.0"
dependencies:
  - name: enterprise-operator
    version: "<new-MEKO-version>"   # match appVersion
    repository: https://mongodb.github.io/helm-charts
  - name: braze-common
    version: 0.1.1                  # do not change
    repository: https://artifactory.infra.braze.com/artifactory/braze-helm
```

Walk-step version map: 1.27 → `0.5.0`, 1.28 → `0.6.0`, 1.29 → `0.7.0`, 1.30 → `0.8.0`, 1.31 → `0.9.0`, 1.32 → `0.10.0`, 1.33 → `0.11.0`.

---

## Step 4 — Regenerate Chart.lock

```bash
cd ~/Documents/GIT-BRAZE/helm-charts
helm dependency update charts/mongodb-enterprise-operator/
```

Expected output ends with:
```
Saving 2 charts
Downloading enterprise-operator from repo https://mongodb.github.io/helm-charts
Downloading braze-common from repo https://artifactory.infra.braze.com/artifactory/braze-helm
Deleting outdated charts
```

What this does: re-resolves declared dependencies, re-downloads both tgz files (yes, even braze-common refreshes on disk), regenerates `Chart.lock` with new digest and timestamp.

Verify Chart.lock:
```bash
cat charts/mongodb-enterprise-operator/Chart.lock
# Confirm enterprise-operator version matches what you set
# Confirm braze-common version is still 0.1.1
```

---

## Step 5 — Append CHANGELOG entry

Edit `charts/mongodb-enterprise-operator/CHANGELOG.md`, add at top under the title block:

```markdown
## [0.<X>.0] - YYYY-MM-DD

### Changed
- Bumped `enterprise-operator` subchart from `<old>` to `<new>`. Wrapper `appVersion` updated to `<new>`.

### Why
Step <N> of the MEKO 1.26 → 1.33 sequential walk (Phase 0 of MEKO→MCK migration). See `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` for per-version impact.

### References
- Change analysis: `MEKO-1.26-TO-1.33-CHANGE-ANALYSIS.md` § Version <new>
- MEKO release notes: https://www.mongodb.com/docs/kubernetes-operator/v<new>/release-notes/
```

---

## Step 6 — Local validation (before pushing)

```bash
cd ~/Documents/GIT-BRAZE/helm-charts

# Lint
helm lint charts/mongodb-enterprise-operator/
# Expect: "1 chart(s) linted, 0 chart(s) failed" (icon-is-recommended INFO is OK)

# Verify only expected files changed
git status --short charts/mongodb-enterprise-operator/
# Expect:
#  M Chart.yaml
#  M Chart.lock
#  M CHANGELOG.md
#  D charts/enterprise-operator-<old>.tgz
#  A charts/enterprise-operator-<new>.tgz
```

Optional: render diff against the previous chart version to confirm nothing surprising changed in the rendered output (use a real env's values from `braze-deployments/apps/mongodb-enterprise-operator/values/`).

---

## Step 7 — Commit and push

```bash
git add charts/mongodb-enterprise-operator/Chart.yaml \
        charts/mongodb-enterprise-operator/Chart.lock \
        charts/mongodb-enterprise-operator/CHANGELOG.md \
        charts/mongodb-enterprise-operator/charts/enterprise-operator-<old>.tgz \
        charts/mongodb-enterprise-operator/charts/enterprise-operator-<new>.tgz

git commit -m "[mongodb-enterprise-operator] bump enterprise-operator subchart <old> -> <new> (0.<X>.0)"

git push -u origin rc-meko-<target>-walk
```

CI runs. ~5 minutes later, Artifactory has `mongodb-enterprise-operator-0.<X>.0-rc1.tgz` (or `-rc<N>` if it's a later build on the same branch).

Verify publish:
```bash
helm repo update braze-helm
helm search repo braze-helm/mongodb-enterprise-operator --versions --devel | head -3
# Expect the new -rcN version listed at top
```

---

## If RC validation fails on test-003

The workflow is iterate-on-rc-branch:

1. Fix the issue in `helm-charts` on the same `rc-*` branch (edit templates / values / subchart tgz as needed).
2. Commit + push. CI publishes the next `-rc<BUILD_NUMBER>` (e.g., `-rc2`).
3. Trigger Jenkins test-deploy on test-003 with the new RC version.
4. Re-run the 5-check playbook from `MEKO-POST-UPGRADE-VALIDATION.md`.
5. Repeat until clean.

Each RC push is an Artifactory write (immutable). With the SemVer-correct version-check (K8SCORE-1598), these no longer burn the stable slot, but they accumulate — keep iteration count reasonable.

**Do not touch dev/prod during RC iteration.** They stay at the previous stable.

## Promoting RC to stable (test-003 RC validated, ready to ship)

After test-003 RC validation passes and the 12h soak is clean:

1. Create a NEW branch off master (no `rc-` prefix), e.g., `feat/meko-<target>-walk`.
2. Apply the same Chart.yaml / Chart.lock / CHANGELOG / tgz changes (cherry-pick the commit from the rc branch, or redo from a clean base).
3. `Chart.yaml` MUST be clean target version (e.g., `0.5.0` — NOT `0.5.0-rcN`).
4. Add a `## [0.<X>.0] - YYYY-MM-DD` CHANGELOG section consolidating the RC notes.
5. Open PR. CI runs `version-check.sh` and helm tests on a real cluster.
6. Merge → master pipeline publishes clean `mongodb-enterprise-operator-0.<X>.0.tgz`.
7. Roll the stable across clusters in order: **test-003 (cleanup) → dev → us-east-10 → jp-01 → kr-01 → aus-01 → id-01**. Each cluster: trigger Jenkins (or merge a `braze-deployments` pinning PR for non-test envs) → 5-check playbook → soak (12h test-003, 24h dev + per prod region).

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `helm pull` returns `chart "enterprise-operator" matching <ver> not found` | Run `helm repo update mongodb` first. If still missing, the version isn't published upstream — check https://github.com/mongodb/helm-charts |
| `helm dep update` says "Deleting outdated charts" but leaves old tgz | Pre-existing tgz files outside the declared dep list get removed. If you see a missing tgz, declare it in Chart.yaml or live without it. |
| CI publishes `0.5.0-rc1-rc<N>` (double-rc) | You put `-rcN` in Chart.yaml. Remove it — Chart.yaml should be the clean target version. |
| `version-check.sh` blocks a stable PR with "version cannot be deployed" | Likely a published `-rcN` that's higher under `sort -V`. Confirm with `helm search repo braze-helm/<chart> --versions --devel`. The SemVer-correct version-check (K8SCORE-1598) should handle this; if it still fails, ping core-platform. |
| Local `helm lint` warns about icon | Cosmetic INFO; ignore. |
