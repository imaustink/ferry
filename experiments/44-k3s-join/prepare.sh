#!/usr/bin/env bash
# Experiment 44, step 1: make a k3s cluster joinable by 'ferry join'.
#
# What 'ferry token create' does on ferry's own control plane, done from the
# outside with the k3s admin kubeconfig: a bootstrap token, the RBAC that lets
# it ask for (and get) a node certificate, and cluster-info. Two differences
# from ferry's own:
#
#   - cluster-info also carries client-ca.crt. k3s signs client certificates
#     with a different CA than the one it serves with, and the kubelet needs
#     that one to accept the API server when it calls in for logs and exec.
#   - No anonymous read of cluster-info. k3s runs with --anonymous-auth=false,
#     so 'ferry join' takes the CA from the TLS handshake instead, and reads
#     client-ca.crt with the token only once the connection is verified.
#
# Prints the 'ferry join' token on stdout.
#
#   KUBECONFIG=<k3s admin> ./prepare.sh
set -euo pipefail
: "${KUBECONFIG:?point KUBECONFIG at the k3s admin kubeconfig}"

# Hex is a subset of the [a-z0-9] a bootstrap token allows, and openssl avoids
# tr|head, which dies of SIGPIPE under pipefail.
id="$(openssl rand -hex 3)"
secret="$(openssl rand -hex 8)"
kubectl create -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: bootstrap-token-$id
  namespace: kube-system
type: bootstrap.kubernetes.io/token
stringData:
  token-id: "$id"
  token-secret: "$secret"
  expiration: "$(date -u -v+24H '+%Y-%m-%dT%H:%M:%SZ')"
  usage-bootstrap-authentication: "true"
  usage-bootstrap-signing: "true"
  auth-extra-groups: system:bootstrappers:ferry
EOF

# The same bindings 'ferry token create' makes. --dry-run|apply so a rerun is
# not an error.
bind() { kubectl create clusterrolebinding "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
bind ferry-bootstrap --clusterrole=system:node-bootstrapper --group=system:bootstrappers:ferry
bind ferry-autoapprove --clusterrole=system:certificates.k8s.io:certificatesigningrequests:nodeclient --group=system:bootstrappers:ferry
bind ferry-autorenew --clusterrole=system:certificates.k8s.io:certificatesigningrequests:selfnodeclient --group=system:nodes
bind ferry-node-proxier --clusterrole=system:node-proxier --group=system:nodes
kubectl create clusterrole ferry-node-index --verb=list --resource=nodes --dry-run=client -o yaml | kubectl apply -f - >/dev/null
bind ferry-node-index --clusterrole=ferry-node-index --group=system:bootstrappers:ferry

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
  | base64 -d > "$tmp/ca.crt"
# The API server's client CA, as it tells extension API servers.
kubectl -n kube-system get configmap extension-apiserver-authentication \
  -o jsonpath='{.data.client-ca-file}' > "$tmp/client-ca.crt"
kubectl -n kube-public create configmap cluster-info \
  --from-file=ca.crt="$tmp/ca.crt" --from-file=client-ca.crt="$tmp/client-ca.crt" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Readable by a bootstrapping node rather than by anyone: the cluster has
# anonymous auth off, and the read happens after the CA is pinned.
kubectl -n kube-public create role ferry-cluster-info --verb=get \
  --resource=configmaps --resource-name=cluster-info --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n kube-public create rolebinding ferry-cluster-info --role=ferry-cluster-info \
  --group=system:bootstrappers:ferry --dry-run=client -o yaml | kubectl apply -f - >/dev/null

hash="$(openssl x509 -pubkey -in "$tmp/ca.crt" | openssl pkey -pubin -outform der 2>/dev/null \
        | openssl dgst -sha256 -hex | awk '{print $NF}')"
printf 'F10%s::%s.%s\n' "$hash" "$id" "$secret"
