#!/usr/bin/env bash
# MCK cutover validation — pre/post checks for each step of MCK-CUTOVER-RUNBOOK.md
#
#   ./mck-validate.sh --context <kube-ctx> --ns-extra <mongodb-XXXX> --step <step> [--jira MONGO-####]
#
# Steps (run in this order):
#   pre-step0        before deploying mongodb-opsmanager 0.9.3   (writes baseline)
#   post-step0       after 0.9.3 + the orphan-delete recreates   (compares baseline)
#   pre-cutover      before scaling MEKO to 0                    (writes baseline)
#   post-cutover     after MCK has reconciled everything         (compares baseline)
#   post-uninstall   after helm uninstall of MEKO
#   final            after StorageClass annotate + createStorageClasses:true
#
# Read-only. Never mutates the cluster. Baselines are kept in ./.mck-baselines/.
# With --jira, the markdown report is posted as a comment on that issue.
set -uo pipefail

CTX="" ; NS_EXTRA="" ; STEP="" ; JIRA="" ; NS="mongodb"
while [ $# -gt 0 ]; do
  case "$1" in
    --context) CTX="$2"; shift 2;;
    --ns-extra) NS_EXTRA="$2"; shift 2;;
    --step) STEP="$2"; shift 2;;
    --jira) JIRA="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done
[ -z "$CTX" ] && { echo "--context required" >&2; exit 2; }
[ -z "$STEP" ] && { echo "--step required" >&2; exit 2; }

K="kubectl --context=$CTX"
BASEDIR="$(cd "$(dirname "$0")" && pwd)/.mck-baselines"
mkdir -p "$BASEDIR"
SLUG=$(echo "$CTX" | tr -c 'a-zA-Z0-9' '-')
PASS=0; FAIL=0; WARN=0
OUT=$(mktemp)

say()  { printf '%s\n' "$*" >> "$OUT"; }
ok()   { PASS=$((PASS+1)); say "- ✅ **$1** — $2"; }
bad()  { FAIL=$((FAIL+1)); say "- ❌ **$1** — $2"; }
warn() { WARN=$((WARN+1)); say "- ⚠️ **$1** — $2"; }

# ---------- collectors ----------
om_json()   { $K -n $NS get opsmanager mdb-opsmgr -o json 2>/dev/null; }
sts_json()  { $K -n $NS get sts "$1" -o json 2>/dev/null; }

snapshot() {  # writes the comparable facts as JSON
  $K -n $NS get opsmanager mdb-opsmgr -o json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(json.dumps({'cr_labels': d['metadata'].get('labels',{})}))
" > "$BASEDIR/$SLUG.cr.json" 2>/dev/null
  for s in mdb-opsmgr-db mdb-opsmgr-backup-daemon; do
    sts_json "$s" | python3 -c "
import sys,json
try: d=json.load(sys.stdin)
except: sys.exit()
vct=(d['spec'].get('volumeClaimTemplates') or [{}])[0]
print(json.dumps({'uid':d['metadata']['uid'],'vct_labels':vct.get('metadata',{}).get('labels',{}),
                  'image':d['spec']['template']['spec']['containers'][0]['image']}))
" > "$BASEDIR/$SLUG.$s.json" 2>/dev/null
  done
  $K -n $NS get pods -o json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(json.dumps({i['metadata']['name']: i['metadata']['uid'] for i in d['items'] if i['metadata']['name'].startswith('mdb-opsmgr')}))
" > "$BASEDIR/$SLUG.pods.json" 2>/dev/null
  local nss="$NS"; [ -n "$NS_EXTRA" ] && nss="$NS $NS_EXTRA"
  for n in $nss; do $K -n "$n" get mongodbusers --no-headers 2>/dev/null | awk -v n="$n" '$2!="Updated"{print n"/"$1" "$2}'; done \
    | sort > "$BASEDIR/$SLUG.users.txt"
}

# ---------- shared checks ----------
chk_phases() {
  local j; j=$(om_json)
  local p; p=$(echo "$j" | python3 -c "
import sys,json
s=json.load(sys.stdin).get('status',{})
print('%s %s %s' % (s.get('opsManager',{}).get('phase'), s.get('applicationDatabase',{}).get('phase'), s.get('backup',{}).get('phase')))" 2>/dev/null)
  if [ "$p" = "Running Running Running" ]; then ok "Ops Manager phases" "OM / AppDB / Backup all \`Running\`"
  else bad "Ops Manager phases" "got \`$p\` (want \`Running Running Running\`)"; fi
}
chk_clusters() {
  [ -z "$NS_EXTRA" ] && return
  local bad_c; bad_c=$($K -n "$NS_EXTRA" get mongodb --no-headers 2>/dev/null | awk '$2!="Running"' | wc -l | tr -d ' ')
  local all; all=$($K -n "$NS_EXTRA" get mongodb --no-headers 2>/dev/null | awk '{printf "%s(%s) ",$1,$2}')
  if [ "$bad_c" = "0" ]; then ok "Sharded clusters" "all \`Running\` — $all"
  else bad "Sharded clusters" "$bad_c not Running — $all"; fi
}
chk_pods() {
  [ -z "$NS_EXTRA" ] && return
  local notready; notready=$($K -n "$NS_EXTRA" get pods --no-headers 2>/dev/null | awk '$3!="Running"' | wc -l | tr -d ' ')
  local total; total=$($K -n "$NS_EXTRA" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [ "$notready" = "0" ]; then ok "Data-plane pods" "$total/$total Running in \`$NS_EXTRA\`"
  else bad "Data-plane pods" "$notready of $total not Running"; fi
}
chk_operator_errors() {  # $1 = label value
  local n; n=$($K -n $NS logs -l app.kubernetes.io/name="$1" --since=30m 2>/dev/null | grep -c '"level":"error"')
  if [ "${n:-0}" = "0" ]; then ok "Operator errors (30m)" "0 error-level lines — \`$1\`"
  else warn "Operator errors (30m)" "$n error-level lines from \`$1\` — inspect before proceeding"; fi
}
chk_users_vs_baseline() {
  local base="$BASEDIR/$SLUG.users.txt"
  [ ! -f "$base" ] && { warn "MongoDBUsers" "no baseline to compare"; return; }
  local nss="$NS"; [ -n "$NS_EXTRA" ] && nss="$NS $NS_EXTRA"
  local now; now=$(mktemp)
  for n in $nss; do $K -n "$n" get mongodbusers --no-headers 2>/dev/null | awk -v n="$n" '$2!="Updated"{print n"/"$1" "$2}'; done | sort > "$now"
  local newly; newly=$(comm -13 "$base" "$now" | wc -l | tr -d ' ')
  local base_n; base_n=$(wc -l < "$base" | tr -d ' ')
  if [ "$newly" = "0" ]; then ok "MongoDBUsers" "no NEW failures vs baseline ($base_n pre-existing non-Updated)"
  else bad "MongoDBUsers" "$newly NEW non-Updated vs baseline:<br>\`$(comm -13 "$base" "$now" | tr '\n' ' ')\`"; fi
  rm -f "$now"
}
label_has() { echo "$1" | grep -q "$2" && echo yes || echo no; }

# ---------- steps ----------
case "$STEP" in

pre-step0)
  say "## Pre-checks — STEP 0 (Ops Manager chart 0.8.0 → 0.9.3)"; say ""
  img=$($K -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed 's|.*/||')
  rdy=$($K -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  case "$img" in *1.33.0) ok "MEKO version" "\`$img\`, ready=$rdy — Phase 0 complete";; *) bad "MEKO version" "\`$img\` (want 1.33.0) — Phase 0 prerequisite not met";; esac
  crl=$(om_json | python3 -c "import sys,json;print(json.dumps(json.load(sys.stdin)['metadata'].get('labels',{})))" 2>/dev/null)
  if [ "$(label_has "$crl" 'mongodb-opsmanager-0.8.0')" = yes ]; then ok "Chart baseline" "CR still on \`0.8.0\` — STEP 0 not yet applied"
  else warn "Chart baseline" "CR not on 0.8.0 — already migrated? labels: \`$crl\`"; fi
  npsel=$($K -n $NS get networkpolicy mdb-opsmgr-svc -o json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
out=[]
for r in d['spec'].get('ingress',[]):
    for f in r.get('from',[]) or []:
        ps=(f.get('podSelector') or {}).get('matchLabels') or {}
        if 'enterprise-operator' in json.dumps(ps): out.append(json.dumps(ps))
print(' '.join(out))" 2>/dev/null)
  if [ -n "$npsel" ]; then ok "NetworkPolicy baseline" "still MEKO-specific selector (expected pre-0.9.3)"
  else warn "NetworkPolicy baseline" "no MEKO-specific selector found — already on 0.9.3?"; fi
  for s in mdb-opsmgr-db mdb-opsmgr-backup-daemon; do
    l=$(sts_json "$s" | python3 -c "import sys,json;d=json.load(sys.stdin);print(json.dumps((d['spec']['volumeClaimTemplates'] or [{}])[0].get('metadata',{}).get('labels',{})))" 2>/dev/null)
    if [ "$(label_has "$l" 'helm.sh/chart')" = yes ]; then ok "VCT labels — $s" "carries the version labels STEP 0 removes"
    else warn "VCT labels — $s" "no chart label — recreate may already have happened"; fi
  done
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-enterprise-operator
  sc=$($K get sc mongodb-gp3-xfs -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null)
  [ "$sc" = "mongodb-enterprise-operator" ] && ok "StorageClass owner" "\`$sc\` (correct pre-cutover)" || warn "StorageClass owner" "\`$sc\`"
  snapshot
  say ""; say "_Baseline saved for post-step0 comparison (CR labels, StatefulSet UIDs, pod UIDs, MongoDBUser list)._"
  ;;

post-step0)
  say "## Post-checks — STEP 0 (chart 0.9.3 + StatefulSet recreate)"; say ""
  crl=$(om_json | python3 -c "import sys,json;print(json.dumps(json.load(sys.stdin)['metadata'].get('labels',{})))" 2>/dev/null)
  if [ "$(label_has "$crl" 'helm.sh/chart')" = no ] && [ "$(label_has "$crl" 'app.kubernetes.io/version')" = no ]; then
    ok "excludeChartVersionLabel" "both version labels removed from the CR"
  else bad "excludeChartVersionLabel" "version labels still on CR: \`$crl\`"; fi
  npok=$($K -n $NS get networkpolicy mdb-opsmgr-svc -o json 2>/dev/null | grep -c 'mongodb-enterprise-operator')
  [ "${npok:-1}" = "0" ] && ok "NetworkPolicy selector" "MEKO-specific lines gone — now \`component: controller\` only" \
                         || bad "NetworkPolicy selector" "still references mongodb-enterprise-operator — MCK would be locked out"
  for s in mdb-opsmgr-db mdb-opsmgr-backup-daemon; do
    base="$BASEDIR/$SLUG.$s.json"
    nowuid=$(sts_json "$s" | python3 -c "import sys,json;print(json.load(sys.stdin)['metadata']['uid'])" 2>/dev/null)
    if [ -f "$base" ]; then
      olduid=$(python3 -c "import json;print(json.load(open('$base'))['uid'])" 2>/dev/null)
      [ "$nowuid" != "$olduid" ] && ok "StatefulSet recreated — $s" "uid \`${olduid:0:8}\` → \`${nowuid:0:8}\`" \
                                 || bad "StatefulSet recreated — $s" "uid unchanged (\`${nowuid:0:8}\`) — orphan-delete not done yet"
    else warn "StatefulSet recreated — $s" "no baseline"; fi
    l=$(sts_json "$s" | python3 -c "import sys,json;d=json.load(sys.stdin);print(json.dumps((d['spec']['volumeClaimTemplates'] or [{}])[0].get('metadata',{}).get('labels',{})))" 2>/dev/null)
    [ "$(label_has "$l" 'helm.sh/chart')" = no ] && ok "VCT labels — $s" "version labels gone; future chart bumps update in place" \
                                                 || bad "VCT labels — $s" "still carries chart label: \`$l\`"
  done
  base="$BASEDIR/$SLUG.pods.json"
  if [ -f "$base" ]; then
    same=$($K -n $NS get pods -o json 2>/dev/null | python3 -c "
import sys,json
old=json.load(open('$base')); d=json.load(sys.stdin)
now={i['metadata']['name']:i['metadata']['uid'] for i in d['items'] if i['metadata']['name'].startswith('mdb-opsmgr')}
tot=len(old); keep=sum(1 for k,v in old.items() if now.get(k)==v)
print('%d %d' % (keep,tot))" 2>/dev/null)
    k=${same%% *}; t=${same##* }
    [ "$k" = "$t" ] && ok "Pods adopted" "$k/$t pod UIDs unchanged — rebuilt controllers, undisturbed pods" \
                    || warn "Pods adopted" "$k/$t UIDs unchanged — some pods were replaced (check whether intended)"
  fi
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-enterprise-operator; chk_users_vs_baseline
  ;;

pre-cutover)
  say "## Pre-checks — cutover (STEP A/B)"; say ""
  meko=$($K -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [ "${meko:-0}" = "1" ] && ok "MEKO running" "1/1 — scale to 0 is STEP A" || warn "MEKO running" "readyReplicas=${meko:-0}"
  mck=$($K -n $NS get deploy mongodb-kubernetes-operator --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$mck" = "0" ] && ok "MCK not yet installed" "clean first install ahead" || warn "MCK already present" "unexpected before STEP B"
  crl=$(om_json | python3 -c "import sys,json;print(json.dumps(json.load(sys.stdin)['metadata'].get('labels',{})))" 2>/dev/null)
  [ "$(label_has "$crl" 'helm.sh/chart')" = no ] && ok "STEP 0 complete" "CR carries no version labels" \
                                                 || bad "STEP 0 complete" "version labels still present — do STEP 0 first"
  npok=$($K -n $NS get networkpolicy mdb-opsmgr-svc -o json 2>/dev/null | grep -c 'mongodb-enterprise-operator')
  [ "${npok:-1}" = "0" ] && ok "NetworkPolicy admits MCK" "stable \`component: controller\` selector" \
                         || bad "NetworkPolicy admits MCK" "still MEKO-specific — MCK will lose Ops Manager on 8080"
  sc=$($K get sc -o json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(' '.join(i['metadata']['name'] for i in d['items'] if (i['metadata'].get('annotations') or {}).get('meta.helm.sh/release-name')=='mongodb-enterprise-operator'))" 2>/dev/null)
  say "- ℹ️ **MEKO-owned StorageClasses** — \`$sc\` (each needs a STEP G annotate)"
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-enterprise-operator
  snapshot
  say ""; say "_Baseline saved for post-cutover comparison._"
  ;;

post-cutover)
  say "## Post-checks — cutover (STEP C/D)"; say ""
  mck=$($K -n $NS get deploy mongodb-kubernetes-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [ "${mck:-0}" = "1" ] && ok "MCK operator" "1/1 Running" || bad "MCK operator" "readyReplicas=${mck:-0}"
  meko=$($K -n $NS get deploy mongodb-enterprise-operator -o jsonpath='{.spec.replicas}' 2>/dev/null)
  [ "${meko:-x}" = "0" ] && ok "MEKO scaled down" "replicas=0 (still installed — rollback is one \`kubectl scale\`)" \
                         || warn "MEKO scaled down" "replicas=${meko:-?}"
  crds=$($K get crd --no-headers 2>/dev/null | grep -cE 'clustermongodbroles|mongodbsearch|mongodbcommunity|voyageais')
  [ "${crds:-0}" -ge 4 ] && ok "MCK CRDs installed" "$crds/4 present (Helm applies crds/ on install)" || bad "MCK CRDs installed" "$crds/4"
  if [ -n "$NS_EXTRA" ]; then
    old=$($K -n "$NS_EXTRA" get sts -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null | grep -c 'mongodb-enterprise-database')
    new=$($K -n "$NS_EXTRA" get sts -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null | grep -c 'mongodb-kubernetes-database')
    [ "${old:-0}" = "0" ] && ok "Image rollout" "$new/$((old+new)) StatefulSets on \`mongodb-kubernetes-database\`" \
                          || warn "Image rollout" "$new on MCK, $old still on MEKO images — roll in progress"
  fi
  for s in mdb-opsmgr-db mdb-opsmgr-backup-daemon; do
    base="$BASEDIR/$SLUG.$s.json"; nowuid=$(sts_json "$s" | python3 -c "import sys,json;print(json.load(sys.stdin)['metadata']['uid'])" 2>/dev/null)
    if [ -f "$base" ]; then
      olduid=$(python3 -c "import json;print(json.load(open('$base'))['uid'])" 2>/dev/null)
      [ "$nowuid" = "$olduid" ] && ok "No surgery needed — $s" "uid unchanged \`${nowuid:0:8}\` — STEP 0 did its job" \
                               || warn "StatefulSet recreated — $s" "uid changed — unexpected if STEP 0 was done"
    fi
  done
  svcsel=$($K -n $NS get svc operator-webhook -o jsonpath='{.spec.selector.app\.kubernetes\.io/name}' 2>/dev/null)
  epip=$($K -n $NS get endpoints operator-webhook -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null)
  podip=$($K -n $NS get pods -l app.kubernetes.io/name=mongodb-kubernetes-operator -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)
  if [ "$svcsel" = "mongodb-kubernetes-operator" ] && [ -n "$epip" ] && [ "$epip" = "$podip" ]; then
    ok "Webhook wired to MCK" "Service selector + endpoint \`$epip\` = operator pod IP (it is NOT Helm-owned — do not check release annotations)"
  else bad "Webhook wired to MCK" "selector=\`$svcsel\` endpoint=\`$epip\` podIP=\`$podip\`"; fi
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-kubernetes-operator; chk_users_vs_baseline
  ;;

post-uninstall)
  say "## Post-checks — STEP F (helm uninstall MEKO)"; say ""
  rel=$($K -n $NS get secret -l owner=helm --no-headers 2>/dev/null | sed -E 's/sh\.helm\.release\.v1\.(.*)\.v[0-9]+.*/\1/' | sort -u | tr '\n' ' ')
  echo "$rel" | grep -q 'mongodb-enterprise-operator' && bad "MEKO release removed" "still present: \`$rel\`" \
                                                      || ok "MEKO release removed" "remaining: \`$rel\`"
  $K -n $NS get deploy mongodb-enterprise-operator >/dev/null 2>&1 && warn "MEKO deployment" "still exists" || ok "MEKO deployment" "gone"
  for r in "sc/mongodb-gp3-xfs" "networkpolicy/mongodb-operator"; do
    kind="${r%%/*}"; name="${r##*/}"
    if [ "$kind" = "sc" ]; then $K get sc "$name" >/dev/null 2>&1; else $K -n $NS get "$kind" "$name" >/dev/null 2>&1; fi
    [ $? -eq 0 ] && ok "Retained — $name" "survived via \`resource-policy: keep\`" || bad "Retained — $name" "MISSING after uninstall"
  done
  n=$($K get crd --no-headers 2>/dev/null | grep -cE 'mongodb|voyage')
  [ "${n:-0}" -ge 5 ] && ok "CRDs retained" "$n present (Helm never deletes CRDs)" || bad "CRDs retained" "only $n"
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-kubernetes-operator
  say ""; say "_Rollback is no longer a \`kubectl scale\` — it is a Jenkins redeploy of \`mongodb-enterprise-operator\`._"
  ;;

final)
  say "## Post-checks — STEP G/H (StorageClass ownership + createStorageClasses)"; say ""
  for sc in $($K get sc -o name 2>/dev/null | sed 's|storageclass.storage.k8s.io/||' | grep '^mongodb-gp3'); do
    own=$($K get sc "$sc" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null)
    [ "$own" = "mongodb-k8s-controller" ] && ok "StorageClass owner — $sc" "\`$own\`" || bad "StorageClass owner — $sc" "\`$own\` (want mongodb-k8s-controller)"
  done
  n=$(helm --kube-context="$CTX" get manifest mongodb-k8s-controller -n $NS 2>/dev/null | grep -c 'kind: StorageClass')
  [ "${n:-0}" -ge 1 ] && ok "In MCK release manifest" "$n StorageClass(es) managed by the release" || bad "In MCK release manifest" "0 — createStorageClasses still false?"
  chk_phases; chk_clusters; chk_pods; chk_operator_errors mongodb-kubernetes-operator
  ;;

*) echo "unknown --step: $STEP" >&2; exit 2;;
esac

# ---------- report ----------
HDR="### MCK validation — \`$STEP\`
**Cluster:** \`$CTX\` · **Namespaces:** \`$NS\`$([ -n "$NS_EXTRA" ] && echo ", \`$NS_EXTRA\`") · **Run:** $(date -u +%Y-%m-%dT%H:%M:%SZ)

**Result: $PASS passed, $FAIL failed, $WARN warnings**
"
REPORT=$(printf '%s\n%s\n' "$HDR" "$(cat "$OUT")")
rm -f "$OUT"
printf '%s\n' "$REPORT"

if [ -n "$JIRA" ]; then
  TMP=$(mktemp); printf '%s\n' "$REPORT" > "$TMP"
  if atlassian-cli jira comment "$JIRA" --body-file "$TMP" >/dev/null 2>&1; then
    echo; echo "posted to $JIRA"
  else
    echo; echo "WARN: could not post to $JIRA (check 'atlassian-cli jira comment --help')" >&2
  fi
  rm -f "$TMP"
fi
[ "$FAIL" -gt 0 ] && exit 1 || exit 0
