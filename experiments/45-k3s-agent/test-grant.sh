#!/usr/bin/env bash
# Experiment 45: what 'ferry k3s grant' adds, and what it must not.
#
#   - a ferry-local claim made and used on the Mac;
#   - NodePort to a Mac pod, from the Mac and from the Linux node;
#   - NetworkPolicy compiled on the Mac and enforced in its pods;
#   - the Mac's node credential refused a PV that would reach a Linux node's
#     disk, and refused deleting a PV that is not its own;
#   - a hostPath to the Mac user's home refused.
#
#   K3S_KUBECONFIG=<admin> ./test-grant.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
export KUBECONFIG="${K3S_KUBECONFIG:-$HOME/.lima/ferry-k3s/copied-from-guest/kubeconfig.yaml}"
run="$("$root/ferry" profile 2>/dev/null | awk '/runtime/{print $2}')"
mac="$(cat "$run/node-name")"
node_conf="$run/kubelet.conf"
linux="$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')"
mac_ip="$(kubectl get node "$mac" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
ns=exp45
pass=0 fail=0
check() { # description command...
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  ok    $what"; pass=$((pass + 1))
  else echo "  FAIL  $what"; fail=$((fail + 1)); fi
}
refused() { ! "$@"; }

kubectl delete namespace "$ns" --ignore-not-found --wait >/dev/null
kubectl create namespace "$ns" >/dev/null
kubectl apply -n "$ns" -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data}
spec: {storageClassName: ferry-local, accessModes: [ReadWriteMany], resources: {requests: {storage: 1Gi}}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: disk}
spec: {storageClassName: ferry-local, accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: owner}
spec:
  nodeSelector: {kubernetes.io/hostname: $mac}
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  containers:
  - name: c
    image: busybox
    command: [sh, -c, "chown 1234:1234 /disk && sleep 3600"]
    volumeMounts: [{name: disk, mountPath: /disk}]
  volumes: [{name: disk, persistentVolumeClaim: {claimName: disk}}]
---
apiVersion: v1
kind: Pod
metadata: {name: web, labels: {app: web}}
spec:
  nodeSelector: {kubernetes.io/hostname: $mac}
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  containers:
  - name: web
    image: busybox
    command: [sh, -c, "echo persisted > /data/f && echo hello > /www/index.html && httpd -f -p 80 -h /www"]
    volumeMounts: [{name: data, mountPath: /data}, {name: www, mountPath: /www}]
  volumes:
  - {name: data, persistentVolumeClaim: {claimName: data}}
  - {name: www, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: web}
spec: {type: NodePort, selector: {app: web}, ports: [{port: 80, targetPort: 80}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  nodeSelector: {kubernetes.io/hostname: $linux}
  containers: [{name: c, image: busybox, command: [sleep, "3600"]}]
---
apiVersion: v1
kind: Pod
metadata: {name: home}
spec:
  nodeSelector: {kubernetes.io/hostname: $mac}
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  containers: [{name: c, image: busybox, command: [sleep, "3600"], volumeMounts: [{name: h, mountPath: /h}]}]
  volumes: [{name: h, hostPath: {path: $HOME}}]
EOF
kubectl -n "$ns" wait --for=condition=Ready pod/web pod/client pod/owner --timeout=240s >/dev/null
port="$(kubectl -n "$ns" get svc web -o jsonpath='{.spec.ports[0].nodePort}')"
web_ip="$(kubectl -n "$ns" get pod web -o jsonpath='{.status.podIP}')"

check "ferry-local claim bound on the Mac" \
  test "$(kubectl -n "$ns" get pvc data -o jsonpath='{.status.phase}')" = Bound
check "the pod wrote to it" kubectl -n "$ns" exec web -- cat /data/f
check "a ReadWriteOnce claim is a disk of its own" \
  bash -c "kubectl -n $ns exec owner -- mount | grep -q ' /disk type ext4'"
check "and keeps chown" \
  test "$(kubectl -n "$ns" exec owner -- stat -c %u /disk 2>/dev/null)" = 1234
check "NodePort from the Mac" curl -sf --max-time 5 "http://$mac_ip:$port/"
check "NodePort from the Linux node" kubectl -n "$ns" exec client -- wget -qO- -T 5 "http://$mac_ip:$port/"
check "linux pod -> mac pod before policy" kubectl -n "$ns" exec client -- wget -qO- -T 5 "http://$web_ip/"

kubectl apply -n "$ns" -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-ingress}
spec: {podSelector: {matchLabels: {app: web}}, policyTypes: [Ingress]}
EOF
sleep 5
check "linux pod -> mac pod refused by policy" refused kubectl -n "$ns" exec client -- wget -qO- -T 3 "http://$web_ip/"
kubectl delete -n "$ns" networkpolicy deny-ingress >/dev/null
sleep 5
check "and allowed again without it" kubectl -n "$ns" exec client -- wget -qO- -T 5 "http://$web_ip/"

# What the grant must not allow, asked as the Mac's own node.
evil() { # name path key value
  KUBECONFIG="$node_conf" kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: {name: $1}
spec:
  capacity: {storage: 1Gi}
  accessModes: [ReadWriteOnce]
  storageClassName: ferry-local
  hostPath: {path: "$2"}
  nodeAffinity: {required: {nodeSelectorTerms: [{matchExpressions: [{key: "$3", operator: In, values: ["$4"]}]}]}}
EOF
}
check "the Mac may not make a PV of / on the Linux node" \
  refused evil exp45-evil-root / kubernetes.io/hostname "$linux"
check "nor of its own volumes dir pinned to the Linux node" \
  refused evil exp45-evil-pin "$HOME/.ferry-k3s-agent/volumes/x" kubernetes.io/hostname "$linux"
check "nor of a path outside its volumes dir on itself" \
  refused evil exp45-evil-home "$HOME" ferry.dev/host "$mac"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolume
metadata: {name: exp45-someone-elses}
spec:
  capacity: {storage: 1Gi}
  accessModes: [ReadWriteOnce]
  hostPath: {path: /tmp/exp45}
EOF
check "nor delete a PV that is not its own" \
  refused env KUBECONFIG="$node_conf" kubectl delete pv exp45-someone-elses --wait=false
kubectl delete pv exp45-someone-elses --wait=false >/dev/null 2>&1

sleep 5
check "a hostPath to the Mac user's home is refused" \
  bash -c "kubectl -n $ns get events --field-selector involvedObject.name=home,reason=Failed -o jsonpath='{.items[*].message}' | grep -q 'not offered by this Mac'"

echo
echo "$pass passed, $fail failed"
kubectl delete namespace "$ns" --wait=false >/dev/null
[ "$fail" -eq 0 ]
