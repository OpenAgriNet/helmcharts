#!/usr/bin/env bash
#
# Tests for scripts/deploy.sh against a fake kubectl (no cluster needed):
#   1. openbao off: the run fails before any apply or prune
#   2. converge restarts only this environment's pod that reads the mirrored
#      Secret; two unrelated failing pods in the same namespace are untouched,
#      and unresolved mirrors/databases are listed with exit 1
#   3. another environment's failing CNPG Cluster and Database are neither
#      annotated nor reported, and alone they do not fail the run
#
#   ./scripts/test-deploy.sh      (needs bash, helm and yq)
set -euo pipefail

cd "$(dirname "$0")/.."
repo="$PWD"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; failed=1; }

# A copy of the repo layout deploy.sh needs, with a stub secrets.sh.
mkdir -p "$work/repo/scripts" "$work/repo/config/test" "$work/repo/secrets" "$work/bin"
cp "$repo/scripts/deploy.sh" "$work/repo/scripts/"
cp -R "$repo/config/Chart.yaml" "$repo/config/values.yaml" "$repo/config/templates" "$work/repo/config/"
cat >"$work/repo/scripts/secrets.sh" <<'EOF'
#!/usr/bin/env bash
echo "secrets.sh $*" >>"$KUBECTL_LOG"
EOF
chmod +x "$work/repo/scripts/secrets.sh"
touch "$work/repo/secrets/secrets-test.yaml"
cat >"$work/repo/config/test/global-values.yaml" <<'EOF'
global:
  environment: &environment test
EOF
cat >"$work/repo/config/test/service-values.yaml" <<'EOF'
openbao:
  chart: charts/openbao
  namespace: openbao
app:
  chart: charts/app
  namespace: app
EOF

# Fake kubectl: logs every call, answers from fixtures.
cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$KUBECTL_LOG"
case "$*" in
  "config current-context") echo test ;;
  "get crd"*) exit 0 ;;
  "-n argocd get application openbao") exit 0 ;;
  "wait externalsecret"*) exit 0 ;;
  "get externalsecret -A -o json") cat <<'J'
{"items":[{"metadata":{"name":"app-env","namespace":"external-secrets"},
  "spec":{"target":{"name":"app-env","template":{"metadata":{"annotations":
  {"reflector.v1.k8s.emberstack.com/reflection-auto-namespaces":"app"}}}}}}]}
J
  ;;
  "get ns -o jsonpath"*) echo "app openbao argocd" ;;
  "-n app get secret app-env") exit 0 ;;
  # Another environment's Cluster and Database (other-env) are always failing;
  # ours (app, instance label "app") fail unless SCENARIO=clean.
  "get cluster -A -o json")
    ours_roles='{"cannotReconcile":{"app":["password missing"]}}'
    [[ "${SCENARIO:-}" == clean ]] && ours_roles='{}'
    cat <<J
{"items":[
 {"metadata":{"namespace":"app","name":"appdb","labels":{"app.kubernetes.io/instance":"app"}},"status":{"managedRolesStatus":$ours_roles}},
 {"metadata":{"namespace":"other-env","name":"otherdb","labels":{"app.kubernetes.io/instance":"other"}},"status":{"managedRolesStatus":{"cannotReconcile":{"x":["boom"]}}}}
]}
J
  ;;
  "get database -A -o json")
    ours_applied=false
    [[ "${SCENARIO:-}" == clean ]] && ours_applied=true
    cat <<J
{"items":[
 {"metadata":{"namespace":"app","name":"appdb","annotations":{"argocd.argoproj.io/tracking-id":"app:postgresql.cnpg.io/Database:app/appdb"}},"status":{"applied":$ours_applied}},
 {"metadata":{"namespace":"other-env","name":"otherdb","annotations":{"argocd.argoproj.io/tracking-id":"other:postgresql.cnpg.io/Database:other-env/otherdb"}},"status":{"applied":false}}
]}
J
  ;;
  "get pods -n app -o json")
    [[ "${SCENARIO:-}" == clean ]] && { echo '{"items":[]}'; exit 0; }
    cat <<'J'
{"items":[
 {"metadata":{"name":"ours-stuck","labels":{"app.kubernetes.io/instance":"app"},"ownerReferences":[{"kind":"ReplicaSet"}]},
  "spec":{"containers":[{"envFrom":[{"secretRef":{"name":"app-env"}}]}]},
  "status":{"containerStatuses":[{"state":{"waiting":{"reason":"CreateContainerConfigError"}}}]}},
 {"metadata":{"name":"unrelated-crash","labels":{"app.kubernetes.io/instance":"other"},"ownerReferences":[{"kind":"ReplicaSet"}]},
  "spec":{"containers":[{"env":[{"name":"X","value":"y"}]}]},
  "status":{"containerStatuses":[{"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
 {"metadata":{"name":"unrelated-pull","labels":{"app.kubernetes.io/instance":"app"},"ownerReferences":[{"kind":"ReplicaSet"}]},
  "spec":{"containers":[{"envFrom":[{"secretRef":{"name":"app-env-other"}}]}]},
  "status":{"containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff"}}}]}},
 {"metadata":{"name":"foreign-reader","labels":{"app.kubernetes.io/instance":"other"},"ownerReferences":[{"kind":"ReplicaSet"}]},
  "spec":{"volumes":[{"secret":{"secretName":"app-env"}}]},
  "status":{"containerStatuses":[{"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}}
]}
J
  ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$work/bin/kubectl"

run() {
  export SCENARIO="${SCENARIO:-}"
  : >"$KUBECTL_LOG"
  set +e
  PATH="$work/bin:$PATH" "$work/repo/scripts/deploy.sh" -e test -y --skip-seed --timeout 1 >"$work/out" 2>&1
  status=$?
  set -e
}
export KUBECTL_LOG="$work/calls"

# 1. openbao off: no mutation at all
cat >"$work/repo/config/test/argocd.yaml" <<'EOF'
environment: test
applications:
  openbao: false
EOF
run
if (( status != 0 )) && grep -q "openbao is off" "$work/out"; then pass "openbao off: run fails"; else fail "openbao off: expected failure (status $status)"; cat "$work/out"; fi
if grep -Eq "kubectl (.* )?(apply|delete|annotate)" "$KUBECTL_LOG"; then fail "openbao off: cluster was changed"; grep -E "apply|delete|annotate" "$KUBECTL_LOG"; else pass "openbao off: no apply, prune, delete or annotate"; fi

# 2. converge on a namespace with unrelated failing pods
cat >"$work/repo/config/test/argocd.yaml" <<'EOF'
environment: test
EOF
run
if grep -q "delete pod ours-stuck" "$KUBECTL_LOG"; then pass "restarts this environment's pod that reads the Secret"; else fail "ours-stuck was not restarted"; fi
for pod in unrelated-crash unrelated-pull foreign-reader; do
  if grep -q "delete pod $pod" "$KUBECTL_LOG"; then fail "$pod was deleted"; else pass "$pod untouched"; fi
done
if (( status == 1 )); then pass "exits 1 when not converged"; else fail "expected exit 1, got $status"; fi
if sed -n '/NOT CONVERGED/,$p' "$work/out" | grep -q "app/appdb" && sed -n '/NOT CONVERGED/,$p' "$work/out" | grep -q "foreign-reader"; then
  pass "final status lists our failing roles/database and the pod left for an operator"
else
  fail "final status incomplete"; cat "$work/out"
fi
if grep -q "annotate cluster appdb" "$KUBECTL_LOG" && grep -q "annotate database appdb" "$KUBECTL_LOG"; then
  pass "re-reconciles our Cluster and Database"
else
  fail "our Cluster/Database were not re-reconciled"
fi
if grep -q "otherdb" "$KUBECTL_LOG" "$work/out"; then fail "another environment's Cluster/Database was touched or reported"; else pass "another environment's Cluster/Database untouched and unreported"; fi

# 3. only another environment's CNPG resources are failing
SCENARIO=clean run
if (( status == 0 )); then pass "clean run exits 0 despite another environment's failures"; else fail "clean run exited $status"; cat "$work/out"; fi
if grep -Eq "annotate (cluster|database)" "$KUBECTL_LOG"; then fail "clean run nudged a Cluster or Database"; grep annotate "$KUBECTL_LOG"; else pass "clean run nudges no Cluster or Database"; fi

exit "$failed"
