#!/usr/bin/env bash
# Prints "cidr vtep-mac public-ip" for every flannel node but this one: the
# routes ferry-cri's VXLAN endpoint reads from FERRY_FLANNEL_ROUTES.
#
#   routes.sh <kubeconfig> <this node's name>
set -euo pipefail
KUBECONFIG="$1" kubectl get nodes -o json | python3 -c '
import json, sys
me = sys.argv[1]
for n in json.load(sys.stdin)["items"]:
    a = n["metadata"].get("annotations", {})
    if n["metadata"]["name"] == me or a.get("flannel.alpha.coreos.com/backend-type") != "vxlan":
        continue
    data = json.loads(a["flannel.alpha.coreos.com/backend-data"])
    print(n["spec"]["podCIDR"], data["VtepMAC"], a["flannel.alpha.coreos.com/public-ip"])
' "$2"
