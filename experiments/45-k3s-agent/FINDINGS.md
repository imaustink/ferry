# k3s's own agent, built for darwin

[Experiment 44](../44-k3s-join/FINDINGS.md) joined a ferry Mac to k3s with
ferry's own join flow and found that it worked only after a server-side
change: k3s's API server reaches kubelets through its agents' tunnel, and a
ferry node had no agent. This experiment takes the approach ferry already
takes with the kubelet, building upstream for darwin with a small overlay, and
applies it to k3s's agent.

Against the same throwaway k3s v1.37.2, **stock this time** (egress selector
on its default, no RBAC, no `cluster-info`, nothing prepared), the Mac joins
with the server's ordinary node token:

```
FERRY_LAN_IP=192.168.64.1 \
  ./ferry join --k3s --server 192.168.64.188:6443 \
    --token "$(sudo cat /var/lib/rancher/k3s/server/node-token)"

  ✓ k3s's network: pods 10.42.0.0/16, Services 10.43.0.0/16; this node expects 10.42.1.0/24
  ✓ runtime on 10.42.1.0/24, flannel vxlan at 192.168.64.1:8472
  ✓ joined by k3s's agent (log: /tmp/ferry-run-k3s-agent/logs/k3s-agent.log)
  ✓ k3s gave this node 10.42.1.0/24, the slice its runtime is on
  ✓ Service rules rendered by kube-proxy v1.37.0
  ! NetworkPolicies NOT enforced on this node (k3s enforces them with kube-router, on Linux nodes)
```

and experiment 44's `test.sh` passes, 16 of 16, `logs` and `exec` included,
now through the tunnel. Run twice: once with the hand-built binary, once with
the one `build-k3s-agent.sh` produces from a fresh clone, with a `ferry down`
and a rejoin under the same name between (the stored node password was
accepted). After `ferry down` nothing is left running.

## What it took

k3s already runs on Windows, so every place the agent touches the OS is a
`_linux.go` / `_windows.go` pair. Asking `go list` which of the agent's 45
k3s packages would not build for darwin named two; past those, compiling
found the rest. The overlay is:

- **16 new files** in `patches/k3s-agent/`: a darwin file at each seam, the
  executor, and `cmd/ferry-k3s-agent`.
- **7 edits to upstream files**, made by `build-k3s-agent.sh` and refused if
  upstream has moved: six `//go:build !windows` narrowed to `linux` (so the
  Linux side and darwin's own file do not both build), and one condition
  widened so the node password is kept under the data dir.

About the size of the kubelet's overlay, and simpler: no signature shims.

The darwin files come from three places. Where the Linux version is plain
POSIX (crictl config, templates, CRI socket prefix, the load balancer's
`SO_REUSEPORT`), darwin uses it. Where it is Linux-specific (sysctls, cgroups,
rootless, `Pdeathsig`, proctitle), darwin uses the Windows stub. Where the
Windows version calls Windows APIs (ACLs, privilege checks, named pipes,
containerd's config), darwin has a short file of its own.

### The executor

k3s never calls the kubelet, the runtime or the network directly. It goes
through `executor.Executor`, whose only implementation (`pkg/executor/embed`)
exists for Linux and Windows. `cmd/agent` built alone links none of it: no
kubelet, flannel, kube-router or netlink. `pkg/executor/ferry` is ferry's
implementation:

| | k3s's embedded executor | ferry's |
|---|---|---|
| `Kubelet` | the kubelet, in-process | ferry's darwin kubelet as a child process, with k3s's arguments |
| `CRI` | waits for containerd | writes the cluster's network for ferry-cri (below), then waits for its socket |
| `CNI` | flannel and kube-router | waits for the pod CIDR, writes flannel's four annotations, keeps the other nodes' routes in the file ferry-cri's VXLAN endpoint reads |
| `KubeProxy` | kube-proxy, in-process | nothing; ferry starts ferry-proxyd with the kube-proxy credential k3s wrote |
| `Containerd`, server methods | | errors |

Everything above the executor is k3s's own code, unchanged: the join, node
passwords, certificates from the supervisor, the client-side load balancer,
and the tunnel.

### The network comes from k3s

ferry-cri's network is the node's pod CIDR, and k3s assigns that only after
the kubelet registers, which it does only once the runtime is up. The agent
breaks the circle: by its `CRI` step it has the server's config and a working
kubelet credential, so it writes `$FERRY_RUN/k3s-network` (the cluster and
Service CIDRs from the server, and this node's pod CIDR) before waiting for
the socket. `ferry join --k3s` starts the agent first and ferry-cri from that
file. No `--node-index`, no `FERRY_CLUSTER_CIDR`.

The pod CIDR is certain for a node that already exists (a rejoin keeps its
own) and predicted for a new one: the lowest /24 no node holds. The range
allocator does not always hand out the lowest: after a node is deleted it
carries on from where it was. Measured: with `.1` freed by deleting a node, a
new node was given `.2`. The node keeps what it was given, so `ferry` stops
and starts once more, and the second start predicts it exactly:

```
  ✓ runtime on 10.42.1.0/24, flannel vxlan at 192.168.64.1:8472
  ! k3s gave this node 10.42.2.0/24, not 10.42.1.0/24; starting again on 10.42.2.0/24
  ✓ k3s's network: pods 10.42.0.0/16, Services 10.43.0.0/16; this node expects 10.42.2.0/24
  ✓ runtime on 10.42.2.0/24, flannel vxlan at 192.168.64.1:8472
  ✓ k3s gave this node 10.42.2.0/24, the slice its runtime is on
```

`test.sh` passed 16 of 16 on both the rejoined node and the retried one, and
the retry left one of each process. ferry-cri numbers slices by the third
octet of a /16, so the agent refuses a cluster CIDR other than a /16 or pod
CIDRs other than /24s (k3s's defaults) with a message saying so, rather than
starting on the wrong network.

The VTEP's MAC is now derived from the node name, where it was from the index.

### Claims, NodePort, NetworkPolicy and the GPU

On k3s a node's own credential reads Services and EndpointSlices (measured with
`auth can-i` as `system:node:*`), so NodePort and LoadBalancer (ferry-proxy) and
the GPU advertisement need nothing more and start at every join. It cannot
create PersistentVolumes or read NetworkPolicies, pods or namespaces, which
ferry-storage and ferry-netpol need. On ferry's own clusters the control
plane's ferry-netpol serves each Mac its rules; k3s has none.

A Mac that joined holds no credential that could grant itself more, so
`ferry k3s grant <node>` prints what the cluster's admin applies: the
`ferry-local` StorageClass, a ClusterRole, and a binding to that one Mac's
node user, not to `system:nodes`. With it, `join` starts ferry-storage and
ferry-netpol (compiling rules on the Mac, from the API); without it, `join`
says what is missing and how to grant it.

**PV create is not a small grant.** A node that may create any PV may create
a hostPath PV of `/` pinned to a Linux node and read that node's disk through
a pod. So the grant carries a ValidatingAdmissionPolicy that holds this
Mac's node to its own kind of volume: class `ferry-local`, a hostPath beneath
its volumes directory with no `..`, pinned by `ferry.dev/host` or
`kubernetes.io/hostname` to this Mac and nothing else. The same check runs on
delete, against the old object, so it cannot remove another node's PV. The
join labels the node `ferry.dev/host=<name>`, which ferry-storage pins to.

`test-grant.sh`, 12 of 12:

```
  ok    ferry-local claim bound on the Mac
  ok    the pod wrote to it
  ok    NodePort from the Mac
  ok    NodePort from the Linux node
  ok    linux pod -> mac pod before policy
  ok    linux pod -> mac pod refused by policy
  ok    and allowed again without it
  ok    the Mac may not make a PV of / on the Linux node
  ok    nor of its own volumes dir pinned to the Linux node
  ok    nor of a path outside its volumes dir on itself
  ok    nor delete a PV that is not its own
  ok    a hostPath to the Mac user's home is refused
```

The refusals were checked to be the admission policy's, not RBAC's
(`auth can-i delete persistentvolumes` is `yes` for the node), and the claim
was reclaimed through the policy when its namespace was deleted. The hostPath
policy (fix/hostpath, PR #111) is applied to this branch and the k3s join
passes ferry-cri its flags.

What the grant still gives: ferry-netpol reads every pod and namespace, as
kube-router does on each Linux node.

### Joined means Ready

`join` used to return once the pieces were started. After a `ferry down`, a
rejoin then looked done while the API server still could not reach the
kubelet through the tunnel (`exec` was a 502) and the old pods still showed
Running while their VMs were made again: experiment 44's `test.sh`, run at
once, failed every check made from the Mac's client pod (9 of 16). `join` now
waits for the node's Ready condition with a heartbeat newer than the join (a
node rejoined within the node controller's grace period still carries the old
Ready). Two down-and-rejoin cycles since, with the suites run straight after:
16 of 16 and 12 of 12 each time.

### Living with it

What a node needs past its first join, each tried here:

- **Coming back.** A ferry worker cannot survive a reboot: its credentials
  are in `/tmp`. A k3s agent's are in its data dir, so `join --k3s` keeps the
  server, node name and token (`$FERRY_HOME/k3s-join`, and the token mode 600
  in `k3s/token`, passed as `--token-file` so it is not in `ps`), and
  `ferry up`, `ferry restart` and the login agent join again. Tried: down and
  up, restart, and the run directory moved away as a reboot would; 16 of 16
  after each.
- **Leaving.** `ferry down --purge` forgets the join, token and certificates.
  Joining again under the same name is then refused by k3s (the node password
  it recorded is gone) until the node is deleted, which also deletes k3s's
  password secret. `join` recognises that refusal, a token k3s cannot parse
  and a token it does not accept, each in about a second, where it had waited
  two minutes and printed a log tail. A node that still has its password does
  not need a valid token: k3s authenticates it by the password.
- **`ferry image build`** makes its builder pod with the person's kubeconfig
  for the cluster (`FERRY_K3S_KUBECONFIG`), pinned to the Mac through its
  taint; the image is loaded into the Mac's store and ran with
  `imagePullPolicy: Never`.
- **`ferry status`** says which cluster and agent, and what the grant gates.
- **`join` refuses what it cannot do**: an SSH session (as ferry's own join
  does), a missing agent binary, a node already running. It checks the
  version skew: kubelet not newer than the server nor three minors older,
  agent on the server's minor.
- **ReadWriteOnce claims** are a disk of their own, with `chown` kept, as on
  a ferry cluster (`test-grant.sh` is now 14 checks).
- `kubectl port-forward` to a Mac pod works.

ferry's kubelet settings (ports clear of other clusters on the Mac, no
cgroups, ferry's paths) go in as `50-ferry.conf` beside k3s's
`00-k3s-defaults.conf` in the kubelet's config directory.

## What this retires from experiment 44

| experiment 44 | here |
|---|---|
| `egress-selector-mode: disabled` on the server | not needed; the agent opens the tunnel |
| `prepare.sh`: bootstrap token, RBAC, `cluster-info` | not needed; the server's node token |
| CA from the TLS handshake, the separate client CA | k3s's agent does its own trust |
| approving the kubelet-serving CSR | the supervisor issues the serving certificate |
| `--node-ip`, cluster DNS, `serverTLSBootstrap` | k3s's arguments and defaults |
| `routes.sh`, run once | the executor keeps the routes current |
| annotating the node by hand | the executor does it as the node |

## Mistakes worth not repeating

- **The first pass at the seams was too broad.** It gave darwin the Windows
  version of every pair, including two that were POSIX code tagged
  `!windows`. The Windows signal handler catches only `os.Interrupt`, so the
  agent would have ignored `ferry down`'s SIGTERM. Caught by reading the
  derived files, before it showed up as a hang.
- **The kubelet outlived its agent.** `exec.CommandContext` kills the child
  only when the context is cancelled, the agent exited first, and macOS has no
  parent-death signal. The orphaned kubelet kept running against a load
  balancer port that had closed. The executor now records the kubelet's pid
  where `ferry down` looks for it (`$FERRY_RUN/kubelet.pid`) and sends it
  SIGTERM on cancel.
- **Copying a new binary over a running one** killed the next launch with
  `Killed: 9`, ferry's well-known trap. `build-k3s-agent.sh` installs by
  rename.

## Still open

Done since the first pass: the network taken from k3s (items 1 and 2),
NetworkPolicy, claims, NodePort and LoadBalancer, the GPU and hostPath (3 and
4), the MTU measured and left alone (5), the version skew checked at join (6),
and the agent cut to 100 MB (7). Each is above. What is left:

1. **The Pi cluster.** One Linux node, a VM, on the Mac's own vzNAT network,
   is all this has been tried against. Real flannel on arm64 hardware across
   a LAN is the test that matters, the MTU result above included.
2. **Releases: done.** A release carries an agent per k3s minor in
   `FERRY_RELEASE_K3S_VERSIONS` (v1.34 to v1.37), each a separate 26-28 MB
   download, and `release/build.sh` refuses one built from another overlay.
   The server's version is not readable before joining (anonymous auth is
   off), so the executor reports it from `CRI()`, before the kubelet
   registers, and `ferry` restarts on that minor's agent and kubelet if it
   started on another. Measured: pinned to v1.35 against the v1.37.2 server,
   the v1.35 agent read the version and ferry was on v1.37's within a second;
   both suites then passed (16 of 16, 14 of 14). The download was checked from
   an unpacked release against a local server, including the fallback to the
   newest agent for a newer server and the refusal for an older one. The stub
   of Spegel's `Config` is generated from each tag's own, since its fields
   change type between minors.
3. **ferry's registry.** Images loaded on the Mac stay on the Mac. The Linux
   nodes would need their containerd pointed at the Mac's registry
   (`registries.yaml` on each), and k3s's own mirror cannot help: it shares
   out of containerd.
4. **`ferry-local-block` and machines** on a k3s cluster: not attempted.
5. **IPv6, dual-stack, and other CIDR shapes**: refused by name at join.
6. **kine and etcd's server packages** are still linked (item 7 above).

## Files

```
build-k3s-agent.sh          clone k3s, narrow tags, overlay, build bin/k3s-agents/<minor>/ferry-k3s-agent
patches/k3s-agent/          the overlay
ferry                       'ferry join --k3s' (start_worker_k3s), 'ferry k3s grant', rejoin on 'ferry up',
                            status, purge, and image build on a k3s Mac
docs/K3S.md                 the user's view
experiments/44-k3s-join/    carried over: the VXLAN endpoint and test.sh this reuses
experiments/45-k3s-agent/test-grant.sh   claims, NodePort, policy, and what the grant must refuse
```
