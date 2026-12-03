# Joining a k3s cluster

**Status: experimental.** A Mac joins a k3s cluster as a node, with k3s's own
agent built for macOS, and runs its pods the way ferry always does: one VM
each. Tested against a stock k3s v1.37.2 server, on one Linux node in a VM
on the Mac's own network. It has not yet been tested across a LAN or on
other hardware. How it works, and how it was measured, is
[experiment 45](../experiments/45-k3s-agent/FINDINGS.md).

```sh
ferry join --k3s --server <host>:6443 --token <the server's node-token>
```

The token is the one every k3s agent joins with, on the server at
`/var/lib/rancher/k3s/server/node-token`. Nothing needs to be prepared on
the server first. The Mac registers as a node named after it (`--node-name`
to choose), tainted `ferry.dev/mac=true:NoSchedule`, so only pods that
tolerate the taint land on it:

```yaml
spec:
  tolerations: [{key: ferry.dev/mac, operator: Exists}]
  nodeSelector: {kubernetes.io/hostname: <the Mac's node>}
```

`FERRY_NODE_TAINT` sets another taint (`key=value:Effect`); an empty value
keeps the default.

## What works

- **The join itself, by k3s's code:** the node token, node passwords,
  certificates from k3s's supervisor, its client-side load balancer, and the
  tunnel k3s's API server reaches kubelets through, so `kubectl logs`,
  `exec` and `port-forward` work against the Mac.
- **Pod networking** on k3s's flannel VXLAN: the Mac's pods take the pod CIDR
  k3s assigns, reach and are reached by pods on Linux nodes, ClusterIPs, and
  cluster DNS.
- **Services**, rendered on the Mac by kube-proxy's own code (ferry-proxyd).
- **NodePort and LoadBalancer** on the Mac's address.
- **The GPU**, offered as `ferry.dev/gpu` ([GPU.md](GPU.md)).
- **`ferry image build`** and **`ferry image load`**, into the Mac's own image
  store. A build needs a kubeconfig for the cluster that may create a pod in
  `kube-system`: `FERRY_K3S_KUBECONFIG`, or kubectl's usual one.
- **Coming back:** the join is kept, so `ferry up`, `ferry restart` and the
  login agent join again as the same node.
- **hostPath** from the directories the Mac offers (`hostPathRoots` in
  [INSTALL.md](INSTALL.md)), as on any ferry node.

### Claims and NetworkPolicy need a grant

On k3s a node's own credential may not create PersistentVolumes or read
NetworkPolicies, and the Mac holds no other. So the cluster's admin grants
them, once per Mac:

```sh
ferry k3s grant <node>          # on the Mac: prints the manifest
kubectl apply -f <that>         # by the cluster's admin
ferry restart                   # on the Mac
```

It is a `ferry-local` StorageClass, a ClusterRole bound to that one Mac's node
(not to every node), and a ValidatingAdmissionPolicy. The policy is there
because creating PersistentVolumes is a bigger grant than it sounds: a node
that may create any PV could make a hostPath PV of `/` on a Linux node and
read that node's disk. The policy holds the Mac to its own volumes, under its
volumes directory and pinned to itself, for create, update and delete. The
manifest can also go in `/var/lib/rancher/k3s/server/manifests/`.

With it, `ferry-local` claims are made on the Mac (a disk of their own for
ReadWriteOnce, with `chown` kept), and NetworkPolicies are enforced in the
Mac's pods. Without it, `join` and `ferry status` say they are off and why.
The grant also lets the Mac read every pod and namespace, which policy
enforcement needs, as kube-router does on each Linux node.

## Versions

k3s expects its agents on the server's own minor, so ferry carries one agent
per k3s minor it supports (v1.34 to v1.37 today, pinned in `lib/versions.sh`),
the way it carries a kubelet per Kubernetes minor. A release downloads the one
it needs on first use; a checkout builds them with `./build-k3s-agent.sh
<minor>` (or `all`).

The server's version is not readable before joining, so `join` starts with the
newest agent, which reports the server's version once it has authenticated.
If the server is on another minor, ferry stops it before the node registers and
starts that minor's agent and the matching kubelet instead, and remembers the
minor for the next time. Against a server newer than every agent offered, the
newest is used and `join` says so. ferry's kubelet is never newer than the
server, and at most three minors older; `join` checks both.

## Leaving

```sh
ferry down --purge
```

forgets the join, the token and the agent's certificates. The node stays in
the cluster until its admin runs `kubectl delete node <node>`, and until then
k3s refuses the Mac under that name: it no longer has the node password k3s
recorded. `join` recognises that refusal, and a token k3s does not accept,
and says what to do instead of waiting.

## Not yet

- **ferry's registry** for images loaded on the Mac. Linux nodes cannot pull
  them, and k3s's embedded mirror (Spegel) shares images out of containerd,
  which the Mac does not run.
- **`ferry-local-block`** and machines (mode 2) on a k3s cluster.
- **IPv6 and dual-stack**, and cluster CIDRs other than k3s's default shape
  (a /16 with a /24 per node). `join` refuses them by name.
