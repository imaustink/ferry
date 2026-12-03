# Joining a k3s cluster

> **Superseded by [experiment 45](../45-k3s-agent/FINDINGS.md)**, which joins
> with k3s's own agent and needs no change on the server. The VXLAN endpoint
> built here (`FlannelVTEP.swift`) and `test.sh` are what 45 kept. This
> experiment's changes to `ferry join` itself (the CA from the TLS handshake,
> the client CA from `cluster-info`, `FERRY_CLUSTER_DNS`,
> `FERRY_SERVER_TLS_BOOTSTRAP`, `FERRY_NODE_TAINTS`, `--node-ip`) were taken
> out again, so ferry's own join is as it was; `join.sh` here no longer runs.

Can a ferry Mac be a node in a k3s cluster, alongside Linux nodes running
flannel? Yes. Against a stock single-node k3s v1.37.2 in a Lima VM, a ferry
worker joined, got its pod CIDR from k3s, and passed every check:

```
  ok    mac -> mac pod address  10.42.1.5
  ok    mac -> mac ClusterIP
  ok    mac -> mac by DNS name
  ok    mac -> linux pod address  10.42.0.14
  ok    mac -> linux ClusterIP
  ok    mac -> linux by DNS name
  ok    mac -> the internet
  ok    linux -> mac pod address  10.42.1.5
  ok    linux -> mac ClusterIP
  ok    linux -> mac by DNS name
  ok    linux -> linux pod address  10.42.0.14
  ok    linux -> linux ClusterIP
  ok    linux -> linux by DNS name
  ok    linux -> the internet
  ok    kubectl logs on the Mac
  ok    kubectl exec on the Mac

16 passed, 0 failed
```

plus 5 MB transferred intact in each direction between a Mac pod and a Linux
pod.

The cluster needed one setting changed, `egress-selector-mode: disabled`, and
that is the main open question. Everything else was stock.

```
k3s.yaml     the throwaway k3s (limactl start --name ferry-k3s k3s.yaml)
prepare.sh   what 'ferry token create' does, done against k3s with its admin kubeconfig
join.sh      'ferry join' with the k3s-specific settings, then the flannel wiring
routes.sh    the other nodes' flannel routes, for ferry-cri's VXLAN endpoint
test.sh      the checks above
```

## The pod network: a VXLAN endpoint on ferry's switch

`ferry-cri/Sources/ferry-cri/FlannelVTEP.swift`, about 200 lines, off unless
`FERRY_FLANNEL_PORT` is set.

flannel's VXLAN backend is routed: each node owns a /24, has one VTEP MAC, and
reaches another node's /24 by sending to that node's VTEP MAC inside VXLAN to
its public IP. ferry's network is a flat L2 network: a pod's eth1 holds the
whole /16 on-link and ARPs for every peer. The endpoint is a small router
between the two:

- a pod ARPs for an address in another node's /24, and gets the VTEP MAC as
  the answer;
- a frame to the VTEP MAC has its MACs rewritten to the remote VTEP's and its
  own, gets wrapped in VXLAN (VNI 1), and goes to the remote node's
  `public-ip:8472`;
- VXLAN that arrives is unwrapped, given the local pod's MAC (from the
  switch's existing IP-to-MAC table, ARPing first if the pod has not been
  heard from), and handed to the switch.

The switch already had the IP-to-MAC table, the MAC rewrite and the ARP
generator, all built for `MacServiceNAT`. Its own relay protocol is not
touched.

The Linux side needed nothing. Four annotations on the Mac's Node, written
with the node's own credential (NodeRestriction allows it), were enough for
flannel to program the route, the neighbour entry and the FDB entry:

```
10.42.1.0/24 via 10.42.1.0 dev flannel.1 onlink
10.42.1.0 lladdr 0e:fe:44:00:00:01 PERMANENT
0e:fe:44:00:00:01 dst 192.168.64.1 self permanent
```

### MTU

ferry's eth1 is 1500, and flannel's is 1450. A Mac pod's full-size frame
becomes a 1550-byte VXLAN packet, which macOS fragments and Linux
reassembles. It works, as the 5 MB transfers show, but every full-size
segment costs two packets. In flannel mode eth1 should be 1450
(`SwitchInterface.swift` hard-codes 1500).

### Port 8472

flannel always sends to 8472, and another ferry cluster on this Mac already
holds `*:8472` for its own switch. The endpoint binds the specific address
the flannel nodes send to (`FERRY_FLANNEL_BIND`), which is more specific than
the wildcard, so their datagrams go to it. In a real version a Mac joined to
flannel has no ferry peers, and the endpoint could take the relay port's
place.

## What else 'ferry join' had to learn

| | ferry's control plane | k3s | in this experiment |
|---|---|---|---|
| reading the CA to pin | anonymous read of `cluster-info` | `--anonymous-auth=false`, 401 | taken from the TLS handshake (k3s sends its CA in the chain), then pinned against the token's hash as before. **In `cmd_join`.** |
| client CA | the same as the serving CA | a separate `client-ca` | published in `cluster-info` beside `ca.crt`, and read with the token once the connection is verified. The kubelet's `clientCAFile` uses it. **In `cmd_join`.** |
| kubelet serving cert | self-signed, not checked | `--kubelet-certificate-authority` set, so checked | `serverTLSBootstrap: true`, with the CSR approved by `join.sh`. Nothing approves `kubelet-serving` CSRs on its own. |
| node address | the Mac's LAN address | needs the address the k3s nodes can reach | `--node-ip` set to the advertised address. Without it the kubelet registered 192.168.1.29, which the VM cannot reach. |
| pod CIDR | from `--node-index` | assigned by k3s's controller-manager after the node registers | `--node-index 1`, which k3s happens to give the second node in a fresh cluster. Checked after the join, not assumed. |
| DNS | `.2` of index 0's slice | the `kube-dns` Service, 10.43.0.10 | `FERRY_CLUSTER_DNS` |
| Service CIDR | 10.96.0.0/16 | 10.43.0.0/16 | `SERVICE_CIDR` |
| NetworkPolicy | the control plane's ferry-netpol | none; kube-router on each Linux node | not enforced on the Mac. `join` warns and carries on. |
| kubelet version | the same store | v1.37.2 | v1.37.0, not newer, so fine |

Confirmed on k3s's command lines: `--enable-bootstrap-token-auth=true`, and
the controller-manager signs `kubelet-client` and `kubelet-serving` CSRs. So
ferry's existing bootstrap-token flow works against k3s unchanged. Speaking
k3s's own agent protocol (K10 tokens, the supervisor's `/v1-k3s/` endpoints,
node passwords) is not needed.

## The open question: k3s's egress selector

By default k3s's API server reaches kubelets through its agent tunnel
(`egress-selector-mode: agent`). A ferry node has no k3s agent and so no
tunnel, and every `logs` and `exec` failed:

```
error dialing backend: proxy error from 127.0.0.1:6443 while dialing 192.168.64.1:17250, code 502
```

with the kubelet answering a direct `curl` from the VM. With
`egress-selector-mode: disabled` the API server dials kubelets directly, and
`logs` and `exec` work. Pod traffic does not go through the egress selector,
so it worked either way.

There are two ways forward:

1. Document it: a k3s cluster that takes ferry nodes sets
   `egress-selector-mode: disabled` (or `pod`, untested). It is one line, but
   it is on the server, and it changes how the API server reaches every node.
2. Have ferry open the tunnel itself: k3s's remotedialer, a websocket to
   `/v1-k3s/connect` authenticated as the node. That needs no server change,
   but ties ferry to a k3s-internal protocol.

## Mistakes worth not repeating

- k3s does honour `--flannel-conf`. It looked like it did not because Lima
  runs the base template's provisioning, which starts k3s, before the
  instance's own. A config written in the instance's provisioning is read
  only on the next restart, and flannel keeps an existing `flannel.1` with its
  old port until the device is deleted.
- `ferry join` names the node after the host (`mac`), not after the profile.
  A pod pinned to the profile's node name is bound to a node that does not
  exist, and the pod garbage collector deletes it without an event.
- `ipconfig getifaddr` prints nothing for a bridge, which is what vzNAT is.

## What a real version needs

In rough order:

1. `ferry-cri` takes its slice from the kubelet (`UpdateRuntimeConfig`
   carries the node's pod CIDR) instead of `--node-index`, and reports
   `NetworkReady=false` until it has one.
2. ferry-streamer publishes the flannel annotations and keeps the routes
   current, as it already does for `ferry.dev/relay-endpoint`. The routes
   file was written once here, and a Linux node that recreates `flannel.1`
   with a new MAC would break it.
3. `ferry join` learns the cluster's DNS address and Service CIDR, uses
   `--node-ip`, and turns on `serverTLSBootstrap` when the server checks
   kubelet certificates.
4. Something approves the kubelet-serving CSR: the prepare step's admin
   access, or a small approver that checks the CSR's IPs against the node's.
5. eth1 at 1450 in flannel mode.
6. The egress selector, one way or the other.
7. A taint on the Mac node by default (`ferry.dev/mac:NoSchedule` here), so
   the cluster's DaemonSets do not land on it.
