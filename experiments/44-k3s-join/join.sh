#!/usr/bin/env bash
# Experiment 44, step 2: join this Mac to the k3s cluster and put it on flannel.
#
# Runs from a ferry checkout (it uses that checkout's ./ferry and bin/), as
# that checkout's own profile. Everything k3s-specific is an environment
# variable here rather than something 'ferry join' works out; which of them it
# could work out is what FINDINGS.md is for.
#
#   K3S_KUBECONFIG=<admin> ./join.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
admin="${K3S_KUBECONFIG:-$HOME/.lima/ferry-k3s/copied-from-guest/kubeconfig.yaml}"
k() { KUBECONFIG="$admin" kubectl "$@"; }

server_ip="$(k get nodes -l node-role.kubernetes.io/control-plane \
  -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
# The Mac's own address on the network the k3s nodes are on: where they send
# VXLAN, and where the API server reaches the kubelet.
iface="$(route -n get "$server_ip" | awk '/interface:/{print $2}')"
# ipconfig getifaddr says nothing for a bridge, which is what vzNAT is.
mac_ip="$(ifconfig "$iface" | awk '/inet /{print $2; exit}')"
echo "k3s at $server_ip, this Mac at $mac_ip ($iface)"

token="$(KUBECONFIG="$admin" "$here/prepare.sh")"

eval "$("$root/ferry" profile 2>/dev/null | awk '/state/{print "state="$2} /runtime/{print "run="$2} /node name/{print "node="$3}')"
routes="$run/flannel-routes"
mkdir -p "$run"; : > "$routes"

# The VTEP MAC this node advertises. Locally administered; one per node.
vtep_mac="0e:fe:44:00:00:01"

export FERRY_CLUSTER_CIDR=10.42.0.0/16
export SERVICE_CIDR=10.43.0.0/16
export FERRY_CLUSTER_DNS="$(k -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')"
export FERRY_LAN_IP="$mac_ip"
export FERRY_SERVER_TLS_BOOTSTRAP=1
export FERRY_NODE_TAINTS="ferry.dev/mac=true:NoSchedule"
export FERRY_FLANNEL_PORT=8472
export FERRY_FLANNEL_BIND="$mac_ip"
export FERRY_FLANNEL_VTEP_MAC="$vtep_mac"
export FERRY_FLANNEL_ROUTES="$routes"

# Index 1, and so 10.42.1.0/24, because k3s's allocator hands the second node
# exactly that in a fresh cluster. Checked below rather than assumed.
"$root/ferry" join --server "$server_ip:6443" --token "$token" --node-index 1
# 'ferry join' names the node after the host, not after the profile.
node="$(cat "$run/node-name")"

# The kubelet asked for a serving certificate (serverTLSBootstrap), and
# nothing approves those on its own.
for _ in $(seq 1 30); do
  csr="$(k get csr -o jsonpath="{range .items[?(@.spec.signerName==\"kubernetes.io/kubelet-serving\")]}{.metadata.name} {.spec.username} {.status.conditions[0].type}{\"\\n\"}{end}" \
        | awk -v u="system:node:$node" '$2==u && $3=="" {print $1}' | head -1)"
  [ -n "$csr" ] && { k certificate approve "$csr" >/dev/null; echo "approved serving certificate $csr"; break; }
  sleep 1
done

want=10.42.1.0/24
got="$(k get node "$node" -o jsonpath='{.spec.podCIDR}')"
[ "$got" = "$want" ] || { echo "k3s gave $node $got, but its pods are on $want" >&2; exit 1; }
echo "podCIDR $got, matches the slice ferry-cri is on"

# Annotate as the node itself, to show NodeRestriction allows it.
KUBECONFIG="$run/kubelet.conf" kubectl annotate --overwrite node "$node" \
  flannel.alpha.coreos.com/backend-type=vxlan \
  flannel.alpha.coreos.com/backend-data="{\"VNI\":1,\"VtepMAC\":\"$vtep_mac\"}" \
  flannel.alpha.coreos.com/kube-subnet-manager=true \
  flannel.alpha.coreos.com/public-ip="$mac_ip" >/dev/null
echo "advertised to flannel: vtep $vtep_mac at $mac_ip"

# The other nodes, for ferry-cri's VXLAN endpoint. Also as the node: reading
# Node objects is something a kubelet's credential may do.
"$here/routes.sh" "$run/kubelet.conf" "$node" > "$routes"
cat "$routes"
