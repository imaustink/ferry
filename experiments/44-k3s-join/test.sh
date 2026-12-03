#!/usr/bin/env bash
# Experiment 44, step 3: what works across the join.
#
# One server pod and one client pod on each side, then every direction that
# matters: pod to pod by address, through a ClusterIP Service, by DNS name,
# and the API server calling the Mac's kubelet (logs and exec).
#
#   K3S_KUBECONFIG=<admin> ./test.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
export KUBECONFIG="${K3S_KUBECONFIG:-$HOME/.lima/ferry-k3s/copied-from-guest/kubeconfig.yaml}"
# The name 'ferry join' registered, which is the host's, not the profile's.
mac="$(cat "$("$root/ferry" profile 2>/dev/null | awk '/runtime/{print $2}')/node-name")"
linux="$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')"
ns=exp44

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for side in mac linux; do
  node="$mac"; [ "$side" = linux ] && node="$linux"
  kubectl -n "$ns" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: web-$side, labels: {app: web-$side}}
spec:
  nodeName: $node
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  containers:
  - name: web
    image: registry.k8s.io/e2e-test-images/agnhost:2.53
    imagePullPolicy: IfNotPresent
    args: [netexec, --http-port=8080]
---
apiVersion: v1
kind: Service
metadata: {name: web-$side}
spec:
  selector: {app: web-$side}
  ports: [{port: 80, targetPort: 8080}]
---
apiVersion: v1
kind: Pod
metadata: {name: client-$side}
spec:
  nodeName: $node
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  containers:
  - name: client
    image: docker.io/library/busybox:1.36
    imagePullPolicy: IfNotPresent
    command: [sleep, "86400"]
EOF
done
kubectl -n "$ns" wait --for=condition=Ready pod --all --timeout=240s >/dev/null \
  || { kubectl -n "$ns" get pods -o wide; exit 1; }
kubectl -n "$ns" get pods -o wide

ip() { kubectl -n "$ns" get pod "$1" -o jsonpath='{.status.podIP}'; }
pass=0 fail=0
check() { # label command...
  local label="$1"; shift
  if out="$("$@" 2>&1)"; then echo "  ok    $label"; pass=$((pass+1))
  else echo "  FAIL  $label"; echo "$out" | tail -2 | sed 's/^/          /'; fail=$((fail+1)); fi
}
get() { # from-pod url
  kubectl -n "$ns" exec "$1" -- wget -q -T 5 -O - "$2"
}

echo
for from in mac linux; do
  for to in mac linux; do
    check "$from -> $to pod address  $(ip web-$to)" get "client-$from" "http://$(ip web-$to):8080/hostname"
    check "$from -> $to ClusterIP" get "client-$from" "http://$(kubectl -n "$ns" get svc web-$to -o jsonpath='{.spec.clusterIP}')/hostname"
    check "$from -> $to by DNS name" get "client-$from" "http://web-$to.$ns.svc.cluster.local/hostname"
  done
  check "$from -> the internet" kubectl -n "$ns" exec "client-$from" -- wget -q -T 5 --spider http://example.com
done
check "kubectl logs on the Mac" kubectl -n "$ns" logs web-mac
check "kubectl exec on the Mac" kubectl -n "$ns" exec client-mac -- true
echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
