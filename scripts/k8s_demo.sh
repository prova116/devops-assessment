#!/usr/bin/env bash
# End-to-end Kubernetes demo on kind:
#   create cluster -> metrics-server + ingress-nginx -> deploy v0.1.0 ->
#   rolling update to v0.2.0 under continuous traffic (counts failed requests) ->
#   kubectl rollout undo -> verify.
# All output is tee'd to docs/evidence/k8s-rollout.txt for the README.
#
# Prerequisites: docker, kind, kubectl.  Usage: scripts/k8s_demo.sh [--keep]
set -euo pipefail

CLUSTER=devops-task
NS=devops-task
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EVIDENCE="$ROOT/docs/evidence/k8s-rollout.txt"
KEEP=false
[[ "${1:-}" == "--keep" ]] && KEEP=true

mkdir -p "$(dirname "$EVIDENCE")"
exec > >(tee "$EVIDENCE") 2>&1

step() { printf '\n\033[1m### %s\033[0m\n' "$*"; }
run() { printf '$ %s\n' "$*"; "$@"; }

for cmd in docker kind kubectl; do
  command -v "$cmd" >/dev/null || { echo "missing prerequisite: $cmd" >&2; exit 1; }
done

step "Build two app versions"
for v in 0.1.0 0.2.0; do
  run docker build -q --build-arg VERSION="$v" -t "devops-task:$v" "$ROOT"
done

step "Create kind cluster (1 control-plane + 2 workers)"
if ! grep -qx "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)"; then
  run kind create cluster --name "$CLUSTER" --config "$ROOT/k8s/kind-config.yaml" --wait 120s
fi
run kind load docker-image devops-task:0.1.0 devops-task:0.2.0 --name "$CLUSTER"

step "Install metrics-server (for the HPA) and ingress-nginx"
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1/components.yaml
# kind's kubelets use self-signed certs.
kubectl -n kube-system patch deployment metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' || true
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.15.1/deploy/static/provider/kind/deploy.yaml
kubectl -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=180s
# The admission webhook only accepts requests after its certificate jobs finish.
# The jobs delete themselves after completion (TTL), so "not found" is fine here;
# the retry loop around `kubectl apply` below covers any remaining delay.
kubectl -n ingress-nginx wait --for=condition=complete job --all --timeout=180s 2>/dev/null || true

step "Deploy v0.1.0"
# Retry: the ingress admission webhook can still refuse connections for a few seconds.
for attempt in 1 2 3 4 5 6; do
  if run kubectl apply -k "$ROOT/k8s"; then break; fi
  [[ $attempt -eq 6 ]] && { echo "kubectl apply failed after $attempt attempts" >&2; exit 1; }
  echo "retrying in 10s ($attempt/6)"; sleep 10
done
# The Secret is created out-of-band, never committed.
kubectl -n "$NS" create secret generic devops-task-secrets \
  --from-literal=ADMIN_TOKEN="$(openssl rand -hex 16)" --dry-run=client -o yaml | kubectl apply -f -
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=120s
run kubectl -n "$NS" get deploy,rs,pods,svc,ingress,hpa -o wide
printf '$ curl http://devops-task.localtest.me/\n'
curl -fsS http://devops-task.localtest.me/ || echo "(ingress not reachable from host; use port-forward)"

step "Start continuous in-cluster traffic (5 req/s) to measure downtime"
kubectl -n "$NS" delete pod loadgen --ignore-not-found --wait=true >/dev/null
# shellcheck disable=SC2016 # $(...) is meant to run inside the pod, not here
kubectl -n "$NS" run loadgen --image=curlimages/curl:8.23.0 --restart=Never \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":100,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"loadgen","image":"curlimages/curl:8.23.0","command":["sh","-c","while true; do c=$(curl -s -o /dev/null -w %{http_code} --max-time 2 http://devops-task/); echo \"$(date +%T) $c\"; sleep 0.2; done"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
kubectl -n "$NS" wait --for=condition=ready pod/loadgen --timeout=60s

step "Rolling update v0.1.0 -> v0.2.0"
run kubectl -n "$NS" set image deployment/devops-task app=devops-task:0.2.0
run kubectl -n "$NS" annotate deployment/devops-task kubernetes.io/change-cause="upgrade to 0.2.0" --overwrite
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=180s
run kubectl -n "$NS" rollout history deployment/devops-task
kubectl -n "$NS" exec deploy/devops-task -- /app healthcheck && echo "new pods healthy"

step "Rollback with kubectl rollout undo"
run kubectl -n "$NS" rollout undo deployment/devops-task
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=180s
run kubectl -n "$NS" rollout history deployment/devops-task
run kubectl -n "$NS" get deploy devops-task -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

step "Downtime report from load generator"
sleep 2
logs=$(kubectl -n "$NS" logs loadgen)
total=$(grep -c . <<<"$logs" || true)
failed=$(grep -vc ' 200$' <<<"$logs" || true)
echo "requests sent during update + rollback: $total, non-200 responses: $failed"
if [[ "$failed" -gt 0 ]]; then
  echo "failed requests (time, HTTP code; 000 = connection error/timeout):"
  grep -v ' 200$' <<<"$logs" | head -20
  echo "pod restarts / events:"
  kubectl -n "$NS" get pods -l app.kubernetes.io/name=devops-task
  kubectl -n "$NS" get events --sort-by=.lastTimestamp | grep -iE 'unhealthy|kill|probe|backoff' | tail -10 || true
fi
kubectl -n "$NS" delete pod loadgen --wait=false >/dev/null

step "HPA status"
run kubectl -n "$NS" get hpa devops-task

if [[ $KEEP == false ]]; then
  step "Cleanup (pass --keep to leave the cluster running)"
  run kind delete cluster --name "$CLUSTER"
fi
echo "Evidence written to $EVIDENCE"
