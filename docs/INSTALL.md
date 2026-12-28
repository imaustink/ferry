# Installing ferry

```sh
curl -sfL https://get.ferry.kurpuis.com | sh -
```

One line, no `sudo`, no toolchain. This is deliberately the k3s shape, because
it is the shape people already know. The alternative is to clone, install Swift
6.4, install Go, compile a kubelet from a patched Kubernetes tree and build a
guest kernel under Docker. That is a reasonable thing to ask of someone changing
ferry and an unreasonable thing to ask of someone trying it.

## What it does

1. Checks the Mac can run ferry at all: Apple silicon, macOS 26 or newer. This
   happens before anything is downloaded, so a Mac that cannot run pods learns
   it in a line rather than after 300 MB.
2. Resolves the latest published release and downloads its tarball and checksum
   from GitHub Releases.
3. Verifies the checksum, unpacks into `~/.ferry-dist/versions/ferry-<version>`,
   and points `~/.ferry-dist/current` at it.
4. Links `ferry` into the first writable of `/usr/local/bin` then
   `~/.local/bin`, and says so if that directory is not on your `PATH`.
5. Installs a matching `kubectl` there if you do not already have one.
6. Runs `ferry up`, or `ferry join` if `FERRY_URL` and `FERRY_TOKEN` are set.
7. Registers a LaunchAgent so the cluster starts at login, only if you ask
   (`FERRY_SERVICE=1`), if this Mac is joining a cluster, or if an earlier
   install already registered one. Otherwise nothing starts unless you run it.

## The install paths

Every way in, and what each is for.

### Install and run

```sh
curl -sfL https://get.ferry.kurpuis.com | sh -
```

The default. Downloads the latest release, verifies it, links `ferry` and
`kubectl`, and starts a cluster. To have it come back at every login as well:

```sh
curl -sfL https://get.ferry.kurpuis.com | FERRY_SERVICE=1 sh -
```

### Install without starting anything

```sh
curl -sfL https://get.ferry.kurpuis.com | FERRY_SKIP_START=1 sh -
```

Nothing binds a port, claims a vmnet subnet, or touches `~/.ferry`. Useful on a
Mac that already runs a cluster from a checkout, or to check before starting
anything: `ferry doctor` afterwards says whether this machine can run it.

### A particular version

```sh
curl -sfL https://get.ferry.kurpuis.com | FERRY_VERSION=v0.1.0 sh -
```

Releases are listed at
[github.com/imaustink/ferry/releases](https://github.com/imaustink/ferry/releases).
Without this the installer asks the API for the latest **published** release.
It asks the API rather than following the `/latest` redirect on purpose, so a
draft the maintainer has not finished is never installed.

### From a mirror, an air-gapped copy, or a release you built

```sh
FERRY_VERSION=v0.1.0 \
  FERRY_DOWNLOAD_BASE="file://$PWD/dist" \
  sh install.sh
```

`FERRY_DOWNLOAD_BASE` replaces the GitHub URL the tarball and its checksum come
from; a `file://` URL works. It needs `FERRY_VERSION`, because there is no
releases API behind it to ask which version to take. The checksum is still
verified.

### Join a cluster on another Mac

```sh
curl -sfL https://get.ferry.kurpuis.com | \
  FERRY_URL=mac1.local:6443 FERRY_TOKEN=F10… sh -
```

Installs, then joins instead of starting a cluster of its own. See
[Adding nodes](#adding-nodes). Run it from a Terminal window on that Mac, not
over SSH.

### Homebrew

```sh
brew install imaustink/ferry/ferry
ferry up
```

The same release tarball, installed under Homebrew's prefix with shell
completion for zsh, bash and fish, and `kubectl` from `kubernetes-cli`. It
starts nothing: `ferry up` is the next step, and `ferry service install` makes
the cluster start at every login. `brew upgrade ferry` is the upgrade.
Homebrew 7 asks you to trust a third-party tap before it uses it; naming the
formula in full, as above, is enough.

`bin/ferry` is a two-line script that runs
`$(brew --prefix)/opt/ferry/libexec/ferry` rather than a symlink into the
versioned Cellar, so the login agent keeps working across `brew upgrade`. Use
one install method per Mac: both put a `ferry` on the `PATH`, and the first one
wins.

### Build from source

For changing ferry. Needs Swift 6.4, Go 1.26+, and `buildctl`
(`brew install buildkit`) for the guest kernel and the mode 2 node image --
both build themselves with `ferry image build`, against a running cluster.

```sh
git clone https://github.com/imaustink/ferry && cd ferry
./ferry doctor        # checks the toolchain, not just the machine
./ferry build         # kubelet, runtime, daemons, control plane, CNI
./ferry up            # a cluster to build the rest against
./ferry kernel        # guest kernel with NAT support (slow, needs 'ferry up' first)
./ferry restart       # so this and every pod after it boots on the new kernel --
                       # ferry-cri only reads the kernel path at its own startup
./ferry node-image    # mode 2 node image (slow, needs 'ferry up' first)
```

`ferry build` alone is enough for mode 1 with Services routed through a host
proxy. `ferry kernel` is what lets Services route inside pods without root.

A checkout and an installed release can coexist: a checkout in a git worktree
gets its own profile, and so its own state, ports and pod network. See
[PROFILES.md](PROFILES.md).

### Upgrade

Run the installer again. It unpacks beside the old release and moves
`~/.ferry-dist/current`, so every launcher and the login agent follow without
being relinked. The previous version stays on disk.

This also moves **Kubernetes**, because a release carries one. See
[Upgrading ferry](#upgrading-ferry).

### Uninstall

```sh
ferry uninstall             # stop, deregister, unlink; keep the cluster's data
ferry uninstall --purge     # and delete ~/.ferry
```

## Adding nodes

Three different things get called "adding a node". They are not
interchangeable.

| | what it adds | isolation |
|---|---|---|
| `ferry node add` | another kubelet on **this** Mac | a VM per pod |
| `ferry join` | **another Mac** | a VM per pod |
| a `Machine` | a Linux node VM on this Mac | pods share its kernel |

### Another node on the same Mac

```sh
ferry node add worker-1
ferry node ls
ferry node rm worker-1
```

Each gets its own runtime, streamer and kubelet, its own `/24` of the cluster
CIDR, and ports offset from the first node's. It is one Mac's memory either
way, so this is for testing scheduling and multi-node behaviour rather than for
capacity.

**Each node has its own credential.** `ferry node add` signs the node a kubelet
client certificate with the cluster CA, `CN=system:node:<name>` in
`O=system:nodes`, kept in `~/.ferry/pki/nodes/<name>.{crt,key,conf}`. A Mac
that joined gets its node's certificate the Kubernetes way, from a bootstrap
token and a CSR the control plane approves. Either way the Node authorizer and
the NodeRestriction admission plugin give a node its own Node, its own pods and
what they mount, and nothing of anyone else's. As any node,
`kubectl auth can-i list secrets -A` and `list pods -A` both say `no`, and
changing another node or deleting its pods is refused. Nodes can read the Node
list, Services and EndpointSlices (upstream's `system:node-proxier`, bound as
`ferry-node-proxier`), which is how each Mac renders its own Service rules.

A cluster made before this bound the whole `system:node` role to every node
(`ferry:system-nodes`), because added nodes all ran on the first node's
certificate. The next `ferry up` or `ferry upgrade apply` deletes that binding.
First it restarts the kubelet of any added node still on the first node's
certificate onto one of its own; its runtime and pods stay up. `ferry node rm`
deletes the node's key.

### Another Mac

On the Mac already running the cluster:

```sh
ferry token create
```

It prints the exact line to run on the other Mac. That is the installer with
`FERRY_URL` and `FERRY_TOKEN` set, or `ferry join` if that Mac already has
ferry:

```sh
ferry join --server mac1.local:6443 --token F10…
```

Both Macs need to reach each other on the LAN. The token is good for **24
hours** and is reusable.

**The token is one string.**

```
F10<64 hex of the CA's public key>::<id>.<secret>
```

The hash is not a secret. It is a fingerprint of a public key, published in
`kube-public` for anyone to read. The token carries it because the joining Mac
fetches the CA over a connection it cannot yet verify, and has to pin what it
gets against something. A token that carries the pin cannot be used without it.
This is kubeadm's discovery, and k3s' token shape, for the same reasons.

A truncated paste does not parse. If it did, the pin would be checked against a
short hash, fail, and report a CA mismatch: a security error for a
copy-and-paste mistake.

The older three-flag form still works, for a token minted by an older ferry:

```sh
ferry join --server host:6443 --token <id.secret> --ca-hash sha256:<hash>
```

**Pod network slices.** Every node owns one `/24` of the cluster CIDR, chosen by
its node index, and two nodes on the same index hand out the same pod addresses.
A joining Mac picks a free one itself by reading the other nodes'
`ferry.dev/node-index` labels. A kubelet only registers that label when it
*creates* the Node object, so nodes from a cluster built before the label
existed never carry one. With more than one such node, ferry declines to guess
and asks for `--node-index`:

```sh
kubectl get nodes -L ferry.dev/node-index
ferry join --server host:6443 --token F10… --node-index 3
```

**Not over SSH.** macOS grants local network access per session, and a node
started from a session that ends loses the network about twenty seconds later.
It fails with "no route to host" against an address that answers ping. `ferry
join` refuses an SSH session and explains why. `FERRY_ALLOW_SSH_JOIN=1`
overrides it, knowing the node will stop working when the session closes.

**Removing a Mac.** Run `ferry down` on it, then `kubectl delete node <name>`
from the cluster. `ferry down` stops processes; it does not leave the cluster.

**A joined Mac does not come back on its own after a reboot.** A worker's
kubelet certificate and kubeconfig live under `/tmp`, so rejoin it with a fresh
token. See [Starting at login](#starting-at-login).

### A mode 2 machine

```sh
ferry machines enable
kubectl apply -f - <<'EOF'
apiVersion: ferry.dev/v1alpha1
kind: Machine
metadata: {name: worker-0}
spec: {cpus: 2, memory: 2Gi}
EOF
```

A node VM on this Mac whose pods are ordinary Linux containers sharing its
kernel. `kubectl delete machine worker-0` takes it away: it stops the VM,
removes the Node and cleans up the disk. See [Mode 2 machines](#mode-2-machines).

## Configuration

What a cluster is meant to be lives in one file beside its state,
`~/.ferry<-profile>/config.yaml`, shaped like the configuration files
Kubernetes components read:

```yaml
apiVersion: ferry.dev/v1alpha1
kind: FerryConfig
purpose: dev              # dev | ci | node -- recorded, not acted on
durability: power-loss    # power-loss | process-crash
machines: true                # whether mode 2 runs
defaultRuntime: ferry-shared  # ferry-shared | ferry-vm | none
```

`ferry init` asks what the cluster is for and writes it. Each purpose supplies
default answers, and `ferry init` still asks about every one:

| purpose | machines | durability | defaultRuntime | for |
|---|---|---|---|---|
| `dev` | on, where available | `power-loss` | `ferry-shared` | a laptop you develop on |
| `ci` | on, where available | `process-crash` | `ferry-shared` | clusters a script creates and deletes |
| `node` | on, where available | `power-loss` | `ferry-shared` | an always-on node holding what you would rebuild by hand |

With no `ferry init` at all, a new cluster gets the same: machines on wherever
the release carries a node image, and `ferry-shared`. A cluster that already
existed before `ferry-shared` became the default keeps what it had, machines
off and `none` unless it had turned machines on. ferry writes that into its
config file the first time a newer ferry runs, so `ferry config` shows it.
`ferry config set defaultRuntime ferry-shared` and `ferry machines enable` move
it across. A cluster counts as existing while it has etcd data, so after
`ferry down --purge`, which takes back what ferry wrote for the old cluster,
the next `ferry up` is a new cluster with the new defaults, unless you set
them yourself in its config file. A new cluster's defaults are not written
into its file: a checkout that runs `ferry up` before `ferry node-image` gets
machines once the node image is built.

`ferry init --purpose ci --yes` answers from flags alone, for a script.

```sh
ferry config                         # every setting, its value, and where it came from
ferry config set durability process-crash
ferry config unset podMemoryMiB      # back to the default
```

The precedence is the usual one: a flag, for this run; a `FERRY_*` variable,
for this run; the file; the default. A flag that is meant to be remembered,
such as `ferry up --durability` or `ferry machines enable`, writes the file.
`ferry up` names the file every time it starts, so a setting is never somewhere
you cannot see it. `ferry down --purge` deletes the cluster's data and keeps its
config, which is the point of having one; `ferry init --force` starts again.

**`defaultRuntime`** is where a pod that names no RuntimeClass runs, and
`ferry-shared` unless the file says otherwise. With `none`, which is what every
cluster from before `ferry-shared` became the default has, such a pod goes
wherever it fits: a ten-replica Deployment was measured splitting 5/5
between the Mac and a machine. `ferry-vm` keeps it on the Mac. `ferry-shared`
sends it to a machine, and waits for machines to be on and up before it does
anything: if they or their provisioner fail to start, `ferry up` warns and such
pods run on the Mac until the next `ferry up` brings machines up. It is applied as a taint on the other kind of node, the machines for
`ferry-vm` and the Macs for `ferry-shared`. Each RuntimeClass tolerates that
taint, so `runtimeClassName` always gets a pod what it names. A pod that picks
by `nodeSelector` alone does not carry the toleration, and needs the
RuntimeClass once a default is set. `ferry config set defaultRuntime …` applies
to a running cluster at once. Switching to or from `ferry-vm` changes
Karpenter's NodePool, so Karpenter replaces provisioned machines with ones made
under the new default.

It reaches the cluster as `kube-system/ferry-config`, a copy of the file that
`ferry up` and `ferry config set` rewrite. `ferry-machined` reads it to taint
machines as they are made and Macs as they join. The file is the source: an
edit to the ConfigMap lasts until the next rewrite.

**`machineDurability`** is what a machine's disk survives, for a Machine
whose spec does not say. A disk has one level more than the cluster: `os-crash`
is an `fsync(2)`, which reaches the SSD without flushing its cache, so it
survives the Mac crashing but not losing power. Unset, it follows the cluster:
`os-crash` for `power-loss`, which is what machines always had, and
`process-crash` for `process-crash`. One machine can choose its own:

```yaml
apiVersion: ferry.dev/v1alpha1
kind: Machine
metadata: {name: db-0}
spec: {cpus: 2, memory: 4Gi, durability: power-loss}
```

Besides the settings above, the file takes a few that are one
environment variable each: `podMemoryMiB` (`FERRY_POD_MEMORY_MIB`), `podCPUs`
(`FERRY_POD_CPUS`), `maxPods` (`FERRY_MAX_PODS`), `machineLimitCPUs`
(`FERRY_MACHINE_LIMIT_CPUS`), `machineLimitMemoryGi`
(`FERRY_MACHINE_LIMIT_MEMORY_GI`), `machineDiskGi` (`FERRY_MACHINE_DISK_GI`)
and `hostPathRoots` (`FERRY_HOST_PATH_ROOTS`).

**`machineDiskGi`** is the disk each machine Karpenter makes gets for its
images, containers and pod storage, in GiB. It is a second disk beside the
root one, sparse, so the Mac pays only for what the node writes. The node
formats it at first boot and reports it as its `ephemeral-storage`, and
Karpenter offers it, so a pod that requests more than the root disk holds gets
a machine with room for it. Unset, all of that shares the root disk, which is
the node image's 8 GiB. A machine declared by hand asks with `spec.disk`.
Changing it replaces provisioned machines, the way a changed node image does;
unsetting it leaves the ones already made as they are.

**`hostPathRoots`** is the Mac directories a pod may mount with `hostPath`,
separated by `:`, and by default there are none. A pod's mounts are virtiofs
shares served as your user, so a directory offered here can be read and
written by any pod that names it, in any namespace. Offer the directories a
workload needs. A directory that holds ferry's own state, or is inside it,
is refused, since it holds the cluster's keys and the kubelet's credentials:
not your home directory, `/tmp` or `/`. A pod's own volumes (ServiceAccount
tokens, ConfigMaps, Secrets, emptyDir) and its namespace's
PersistentVolumeClaims need nothing here. A hostPath that is not offered fails
the container with `hostPath … is not offered by this Mac`. It takes effect at
the next `ferry restart`.

```sh
ferry config set hostPathRoots ~/src/myapp/fixtures:/Volumes/datasets
```

**Before this file** the same choices were two marker files in `~/.ferry`,
`durability` and `machines-enabled`, written by flags and read back without a
word. They are still read, and the first `ferry up`, `ferry config set` or
`ferry machines` moves them into the file and removes them. A ferry from before
this change does not read the file, so going back to one loses those two
settings.

## Parameters

Everything below is an environment variable. `install.sh` reads the
installer's at install time. `ferry` reads the rest every time it runs, so they
belong in the shell that runs `ferry up`, `ferry join` or the login agent, not
in the installer.

### Installing

| | default | |
|---|---|---|
| `FERRY_VERSION` | latest published | the release to install |
| `FERRY_URL` | unset | an existing cluster's API server; makes this a join |
| `FERRY_TOKEN` | unset | the token from `ferry token create` |
| `FERRY_NODE_NAME` | the Mac's short hostname | what to call this node |
| `FERRY_INSTALL_DIR` | `~/.ferry-dist` | where releases are unpacked |
| `FERRY_BIN_DIR` | `/usr/local/bin`, else `~/.local/bin` | where `ferry` is linked |
| `FERRY_SKIP_START` | unset | `1` to install without starting a cluster |
| `FERRY_SERVICE` | off; on for a join; kept on upgrade | `1` to register the login agent that starts the cluster at login, `0` never to. `ferry service install` does the same later |
| `FERRY_SKIP_SERVICE` | unset | `1`, the older spelling of `FERRY_SERVICE=0` |
| `FERRY_SKIP_KUBECTL` | unset | `1` to not install kubectl even if missing |
| `FERRY_DOWNLOAD_BASE` | the release's GitHub URL | where to fetch the tarball; needs `FERRY_VERSION` |
| `FERRY_REPO` | `imaustink/ferry` | which repository to install from |

### Which cluster, and where it lives

| | default | |
|---|---|---|
| `FERRY_PROFILE` | `default`, or the worktree's name | which cluster this is; decides ports, state and pod network |
| `FERRY_HOME` | `~/.ferry<-profile>` | etcd, PKI, kubeconfigs and logs, which survive a restart |
| `FERRY_CONFIG` | `$FERRY_HOME/config.yaml` | this cluster's settings; see [Configuration](#configuration) |
| `FERRY_RUN` | `/tmp/ferry-run<-profile>` | sockets, pid files, per-run state. Under `/tmp` because macOS caps a unix socket path near 104 bytes |
| `FERRY_PROFILES` | `~/.ferry-profiles` | the register mapping profile names to index numbers |
| `FERRY_NODE_NAME` | `ferry-mac<-profile>` | this node's name |
| `FERRY_LAN_IP` | `en0`, else `en7`, else loopback | the address other Macs reach this one on |

### Pods

| | default | |
|---|---|---|
| `FERRY_POD_CPUS` | `2` | cpus per pod VM |
| `FERRY_POD_MEMORY_MIB` | `512` | memory per pod VM |
| `FERRY_POD_READAHEAD_KB` | `1024` | read-ahead, in KiB, of a pod's image disks, scratch disk, disk emptyDirs and block claims. The guest agent's own disk always stays at 128 KiB. A pod can ask for its own with the annotation `ferry.dev/read-ahead-kb`. Higher streams large files faster and costs a pod with one large binary more memory: node is 17 MiB more at 1024, 48 at 8192 ([experiment 36](../experiments/32-pod-memory-footprint/FINDINGS.md#read-ahead-on-the-pods-own-disks-experiment-36)) |
| `FERRY_MAX_PODS` | derived from RAM, capped at 110 | how many pods this Mac advertises. An idle pod VM costs ~133 MiB whatever the workload does, so half of memory is budgeted for that |
| `FERRY_EVICTION_DISK` | `4Gi` | free disk below which pods stop scheduling |
| `FERRY_EVICTION_MEMORY` | `500Mi` | free memory below which the kubelet evicts |
| `FERRY_INSECURE_REGISTRIES` | unset | registries pods may pull from over plain HTTP, comma separated, `host` or `host:port`. Loopback and this Mac's own addresses always are, which is what makes `ferry addons enable registry`'s `localhost:5001` work; everything else is HTTPS. Read by `ferry-cri` when ferry starts |

### Addons

| | default | |
|---|---|---|
| `FERRY_ADDON_CACHE` | `$FERRY_HOME/cache/addons` | where pinned upstream manifests are kept, by sha256, so an addon enabled once enables again with no network |
| `FERRY_ADDON_TIMEOUT` | the addon's own, else `300` | seconds `ferry addons enable` waits for rollouts and checks |

### Durability and speed

`ferry up --disposable` (durability `process-crash`) sets the first two together
and is the supported way in. The rest are listed because the code reads them,
and are worth knowing when one of them is the thing you want to change on its
own.

| | default | |
|---|---|---|
| `FERRY_DURABILITY` | `power-loss` | `process-crash` to acknowledge writes before they reach the disk: a crashed process loses nothing, a power loss or kernel panic can. Overrides what the cluster was created with, for one run, without changing it. `ferry up --durability` is the same choice, remembered. `full` and `relaxed`, the old names, still work |
| `FERRY_ETCD_NO_FSYNC` | unset | `1` to start etcd with `--unsafe-no-fsync`. Set for you by `process-crash`. On macOS Go's `os.File.Sync()` is `fcntl(F_FULLFSYNC)`, a flush of the drive's own write cache: 3.96ms here against 0.031ms for plain `fsync(2)`, and every pod status update is an etcd write |
| `FERRY_NODE_DISK_SYNC` | `fsync` | `none` to drop the barrier on a machine's virtual disk, `full` for the strictest. Set for you from `machineDurability`, or from the cluster's durability when that is unset; a Machine's own `spec.durability` overrides it for that machine |
| `FERRY_BUILDER_CPUS` | half the Mac's cores, at least 2 | CPUs for the `ferry image build` builder pod. buildkit on the pod default of 2 is roughly half the speed of 8 |
| `FERRY_BUILDER_MEMORY_GIB` | a quarter of the Mac's memory, 2–8 | memory for the builder pod |
| `FERRY_BUILDER_POD` | `ferry-builder` | the builder pod's name |
| `FERRY_BUILDER_NS` | `kube-system` | the namespace it runs in |
| `FERRY_BUILDKIT_IMAGE` | `moby/buildkit:v0.29.0` | the buildkit image it runs |
| `FERRY_BUILDER_SUBNET` | `192.168.70.1/24` | the network the builder runs on when no cluster is up, so it never holds the cluster's |
| `FERRY_BUILDER_IDLE_MINUTES` | `30` | how long the builder that runs with no cluster up may sit idle before it stops itself; `0` keeps it up until `ferry image build --stop`. Its cache survives either way; `--prune` deletes it |
| `FERRY_BUILDER_CN` | `ferry-builder` | the name in the builder's TLS certificate, which `buildctl --tlsservername` verifies against |
| `FERRY_NODE_USB` | set by ferry | `1` boots machines with a USB controller and attaches the disk images listed in `<machines-dir>/<name>.usb`, which `ferry-machined` writes for `ferry-local-block` claims. ferry sets it when the kernel carries usb-storage (every kernel `ferry kernel` builds now does); see `experiments/33-cluster-images-and-volumes` |
| `FERRY_BLOCK_CLASS` | `ferry-local-block` | the StorageClass whose ReadWriteOnce claims are disks on machines too, attached over USB after boot so `chown` works, rather than directories in the virtiofs share. Offered only when the kernel carries usb-storage, and needs a node image with its `ferry.dev/block` driver (`ferry node-image`). Synced small writes are about a third as fast as the share's |
| `FERRY_KUBE_API_QPS` | `500` | how fast a kubelet may talk to the API server. Upstream's 50 paces a 20-pod burst at 40ms a pod, with every container already running |
| `FERRY_KUBE_API_BURST` | `1000` | the burst that goes with it |
| `FERRY_KUBELET_V` | `2` | klog level for both kubelets. At `4` the kubelet logs its own per-pod phase boundaries, which is what `experiments/24-benchmark-harness/syncphases.py` reads |
| `FERRY_VOLUME_RECONCILE_MS` | `10` | the volume manager's reconciler period, patched into the kubelet at build time. Upstream is 100 |
| `FERRY_VOLUME_POPULATE_MS` | `10` | its desired-state populator period. Upstream is 100 |
| `FERRY_VOLUME_RETRY_MS` | `20` | how often `WaitForAttachAndMount` re-checks. Upstream is 300. Together these three were ~290ms of sleeping on the critical path of every pod start |
| `FERRY_CRI_TRACE` | unset | `1` makes `ferry-cri` log how long each CreateContainer and StartContainer took, and each pod VM boot by phase, to the ferry-cri log. What `experiments/31-restart-in-place` measures with |

### Networking

| | default | |
|---|---|---|
| `FERRY_CLUSTER_CIDR` | `10.244.0.0/16`, or `10.<150+index>.0.0/16` | the pod network every node slices. Empty returns to vmnet addressing and a single node |
| `FERRY_POD_SUBNET` | `192.168.66.1/24` | the vmnet subnet pods get their interface on |
| `FERRY_CLUSTER_DOMAIN` | `cluster.local` | the cluster's DNS domain |
| `FERRY_COREDNS_IMAGE` | `docker.io/coredns/coredns:1.11.3` | the CoreDNS mode 1 runs, and mode 2's machines run |
| `FERRY_NODE_INDEX` | `0` | which `/24` of the cluster CIDR this node owns |
| `FERRY_RELAY_PORT` | `8472` + profile shift | udp port the pod switch uses between Macs. The base of a range, not one port: node N added with `ferry node add` uses this plus N, up to 99 |
| `FERRY_NETPOL_PEER_PORT` | `6444` + profile shift | on the control plane's Mac: the TLS port its ferry-netpol serves the other Macs' nodes their own pods' NetworkPolicy rules on. Only a kubelet client certificate the cluster CA signed, in `system:nodes`, is answered, and only with that node's pods |
| `FERRY_NETPOL_UPSTREAM` | the join address's host, its port + 1 | on a joined Mac: where to follow the control plane's ferry-netpol, for a control plane whose peer port is not one above its API server's |
| `FERRY_PEERS` | read from `$FERRY_HOME/peers` | the other Macs' relay endpoints |
| `FERRY_ALLOW_OFF_SLICE` | unset | `1` to start when vmnet will not give this node its slice. Other nodes will not reach these pods; without it ferry refuses rather than partition silently |
| `FERRY_HOST_CLUSTER_IPS` | `false` | `true` to bind ClusterIPs on the Mac too, so the API server reaches aggregated APIs. Needs sudo |
| `FERRY_STREAM_ADDR` | `127.0.0.1:10350` + shift | where the streaming server listens |
| `FERRY_CNI_CONFLIST` | ferry's own | a CNI conflist to use instead |
| `SERVICE_CIDR` | `10.96.0.0/16` | the Service network. Read by `control-plane/up.sh` |

### Machines

| | default | |
|---|---|---|
| `FERRY_NODE_IMAGE` | `<root>/node-image/oci` | the OCI layout machines are built from |
| `FERRY_NODE_DISK` | `$FERRY_HOME/node.ext4` | the disk unpacked from it, cloned per machine |
| `FERRY_MAC_IMAGE` | — | **override** for the golden **macOS** VM bundle cloned for `spec.os: darwin` machines — what makes [macOS pods](RUNTIMES.md#macos-pods) schedulable. Normally you don't set this: `ferry mac-image bake` (or `ferry machines enable --mac-image`) caches the bundle at `$FERRY_HOME/mac-image/golden-node` and ferry finds it automatically. Set it only to point at a bundle kept elsewhere. `ferry mac-image status` shows what is in use. Building the bundle is [experiment 39](../experiments/39-macos-pods/FINDINGS.md), and [RUNTIMES.md](RUNTIMES.md#building-the-image) has the steps |
| `FERRY_MACHINE_SUBNET` | `192.168.<200+index>.0/24` | the one vmnet network every machine sits on |
| `FERRY_MACHINE_DURABILITY` | the config file's `machineDurability` | what a machine's disk survives, for a Machine whose spec does not say: `power-loss`, `os-crash` or `process-crash`. Unset follows the cluster's durability. Also what provisioned machines carry, as the FerryNodeClass's `durability` |
| `FERRY_MERGE_KUBECONFIG` | the config file's `mergeKubeconfig`, else on | `0` to stop `ferry up` merging into `~/.kube/config` for this run. See [kubeconfig](#kubeconfig) |
| `FERRY_NO_UPDATE_CHECK` | unset | `1` to stop `ferry up` and `ferry status` saying when a newer release is out. It is never said off a terminal. The check is one anonymous request to GitHub's releases API, made in the background at most once a day |
| `FERRY_UPDATE_CACHE` | `~/.ferry-dist/latest-release` | where that check keeps the latest version it saw |
| `FERRY_DEFAULT_RUNTIME` | the config file's `defaultRuntime`, else `ferry-shared` | where a pod that names no RuntimeClass runs, for this run: `ferry-vm`, `ferry-shared` or `none`. See [Configuration](#configuration) |
| `FERRY_MACHINE_DNS_IP` | `10.96.0.10` | the ClusterIP machines resolve through |
| `FERRY_KUBE_PROXY_IMAGE` | `registry.k8s.io/kube-proxy:v1.34.11` | kube-proxy inside machines |
| `FERRY_MACHINE_LIMIT_CPUS` | half the Mac's cores | total cpus the provisioner may commit to machines |
| `FERRY_MACHINE_LIMIT_MEMORY_GI` | a quarter of the Mac's memory | total memory it may commit. Past this, a pod stays `Pending` with a reason rather than the Mac swapping. It is also held to what the Mac's own pods leave: machines and pod VMs share one ledger, and the Mac node advertises its memory minus what machines hold ([MACHINES.md](MACHINES.md#the-host-budget-is-the-real-constraint)) |
| `FERRY_MACHINE_MIN_CPUS` / `FERRY_MACHINE_MAX_CPUS` | `2` / `8` | how small and how large one provisioned machine may be |
| `FERRY_MACHINE_MIN_MEMORY_GI` / `FERRY_MACHINE_MAX_MEMORY_GI` | `2` / the total memory limit | the same for memory. The max is held to the total by default, since one machine cannot exceed what every machine may be |
| `FERRY_MACHINE_RELAY_PORT` | `8700` + profile shift | where machines join ferry's pod network. `ferry-node` holds this end of the switch and `ferry-cri` the other, both on loopback, so machines and mode 1 pods land on one segment. Clear of `FERRY_RELAY_PORT`, which is a range rather than a port: node N's switch is `FERRY_RELAY_PORT` + N |
| `FERRY_MACHINE_MAX_PODS` | `110` | pods a provisioned machine advertises. Kubernetes' own default, not mode 1's memory-derived number: pods in a machine share its kernel |
| `FERRY_MACHINE_IMAGE` | unset | node disk for provisioned machines, if it should differ from `FERRY_NODE_DISK`. Rarely wanted |
| `FERRY_NODE_VERBOSE` | unset | set to print a machine's whole console, kernel included, into `ferry logs ferry-node`. The first thing to reach for when a machine never goes Ready |
| `FERRY_NODE_NO_CONFIG` | unset | set to boot a machine without its generated config disk. For debugging the image itself |
| `FERRY_BUILD_JOBS` | unset | `1` makes `ferry build` (in a checkout) compile its components one at a time, printing as it goes. By default they build at once, each into its own log, printed whole as it finishes |
| `FERRY_SWIFT_BUILD_TRIES` | `12` | How many times `ferry build` asks `swift build` again when it plans with the other of the Command Line Tools' two toolchain names, which would recompile a whole Swift package for nothing ([swift-build#1861](https://github.com/swiftlang/swift-build/issues/1861)). `1` builds with whatever it draws |
| `FERRY_NODE_MAC_DEBUG` | unset | `1` to honour the runtime's `ferry.dev/debug-*` annotations on the macOS machines this ferry-node boots. Each lets a pod remove its own isolation, so leave it off outside debugging |
| `FERRY_MACHINE_REGISTRY` | `1` | `0` to stop sharing loaded images between nodes. With it on, `ferry-registry` keeps what `ferry image load` and `ferry image build` load in `$FERRY_HOME/registry` and serves it read-only to every node that is not the one it was loaded on: `ferry-cri` on every node of this Mac asks it before the real registry, every machine's containerd does the same at the machine network's gateway, and it asks the other Macs' registries for any name it does not hold. Anything not stored falls through to the real registry. `ferry image load` also loads into the other nodes on this Mac, so `imagePullPolicy: Never` works on them; machines and other Macs need `IfNotPresent` |
| `FERRY_MACHINE_REGISTRY_PORT` | `5050` + profile shift | the port it serves this Mac on: loopback and the machine network only. Not 5000, which macOS's AirPlay receiver holds |
| `FERRY_REGISTRY_PEER_PORT` | `5051` + profile shift | the port it serves the cluster's other Macs on, over TLS. Both ends present their node's kubelet certificate, and only a certificate the cluster CA signed in group `system:nodes` is answered, so the LAN and pods are refused. The same number on every Mac of a cluster: each works out the others' from its own |
| `FERRY_NODE_REGISTRY_PORT` | set by ferry | what `ferry-node` reads to put `ferry.registry=<port>` on a machine's command line. ferry sets it from the two above, and blanks it when the registry is off; not meant to be set by hand |

The two `MIN`/`MAX` pairs bound one machine; the two `LIMIT`s bound all of them
together. They are separate numbers on purpose. Collapsing them gives either a
single machine that can take the whole budget, or a budget that silently caps
how large any one machine can be. Between them they decide the shapes the
provisioner offers: powers of two within the cpu range, each with memory at 1×,
2× and 4× its cores, clipped to the memory range.

The machine range is also the only sizing decision left. Nothing declares a
machine in the ordinary case: a pod that fits no existing node produces one, and
an empty machine is reclaimed about a minute later.

### GPU

| | default | |
|---|---|---|
| `FERRY_GPU_CAPACITY` | `1` | how many pods may hold the GPU at once |
| `FERRY_GPU_SLICE` | `0.5` | how long one request holds it before a waiting pod gets a turn |

### Versions and building

| | default | |
|---|---|---|
| `K8S_VERSION` | what is built, else `v1.37.0` | the Kubernetes to build |
| `K8S_CONTROL_PLANE_VERSION` | pinned per minor | the darwin control plane build, when ferry's pin is not published |
| `ETCD_VERSION` | paired with the Kubernetes | the etcd to fetch |
| `K8S_SRC` | under `$TMPDIR` | where the Kubernetes source tree is checked out |
| `FERRY_REBUILD` | unset | `1` to rebuild rather than reuse what is built |

### Upgrades and joining

| | default | |
|---|---|---|
| `FERRY_KUBECONFIG` | the admin one | admin credentials, for upgrading a Mac that joined and so has only its kubelet's certificate |
| `FERRY_DRAIN_TIMEOUT` | `300s` | how long to wait for a node to drain |
| `FERRY_SKIP_SNAPSHOT` | unset | `1` to skip the etcd snapshot an upgrade takes first. Do not |
| `FERRY_ALLOW_REMOVED_APIS` | unset | `1` to upgrade although something is still asking for an API the target removes |
| `FERRY_RECORD_SIGNATURES` | unset | `1` to have `build-kubelet.sh` record the constructors a newly ported `patches/kubelet-vX.Y/` is written against |
| `FERRY_WATCH_GRACE` | `2s` | how long a stopping API server gives its watches to end before it exits |
| `FERRY_KEEP_ETCD`, `FERRY_HANDOVER`, `FERRY_HANDOVER_BIN` | set by `upgrade` | how `control-plane/up.sh` replaces a running control plane: keep etcd, and hold the API server's port with `bin/ferry-handover` while one API server hands over to the next |
| `FERRY_ALLOW_SSH_JOIN` | unset | `1` to join over SSH, knowing the node loses the network when the session ends |
| `FERRY_INSTALL_URL` | `https://get.ferry.kurpuis.com` | the installer URL ferry prints in `token create` |

### Internal

Derived from the profile, and overridable, but changing one without changing
the rest is how a cluster half-talks to itself. The profile is the supported
way to move them all at once, and `ferry profile` prints what this one resolved
to.

`FERRY_SOCK`, `FERRY_EXEC_SOCK`, `FERRY_STREAMER_SOCK`, `FERRY_PROXYD_SOCK`,
`FERRY_NETPOL_SOCK`, `FERRY_GPUD_SOCK`, `FERRY_NETD_SOCK`, `FERRY_GPU_DIR`, `FERRY_ROOT`,
`FERRY_CONTAINER_LOGS_DIR`, `ETCD_CLIENT_PORT`, `ETCD_PEER_PORT`,
`SERVICE_NODE_PORT_RANGE`.

### Keeping this list honest

These are not all read in the same place, which is why the list drifted before.
`ferry` and `install.sh` read most of them in shell, `control-plane/up.sh` reads
`SERVICE_CIDR` and the etcd ports, and the Swift binaries read
`FERRY_ALLOW_OFF_SLICE`, `FERRY_CRI_TRACE`, `FERRY_NODE_VERBOSE`,
`FERRY_NODE_NO_CONFIG` and `FERRY_NODE_MAC_DEBUG` through `ProcessInfo.environment`, where grepping the
shell does not find them.

To check nothing has been added without being written down:

```sh
grep -rhoE '\$\{(FERRY|K8S|ETCD|SERVICE)_[A-Z0-9_]+' ferry install.sh lib control-plane \
  | sed 's/.*{//' | sort -u
grep -rhoE 'environment\["[A-Z0-9_]+"\]' ferry-cri/Sources experiments/18-node-image/Sources \
  | sed 's/environment\["//; s/"\]//' | sort -u
```

## Starting at login

```sh
ferry service status
ferry service install
ferry service uninstall
```

The installer registers this only when asked (`FERRY_SERVICE=1`), when the Mac
joins a cluster, or when it was registered already. It is a LaunchAgent, not a LaunchDaemon,
for two reasons:

- `Virtualization.framework` will not create a VM from a process outside a user
  session, so a daemon running before login could not start a pod.
- macOS grants local network access per session, and an agent lives in the login
  session, which is a session that stays.

So the cluster comes up at **login**, not at boot. On a Mac that is logged in and
stays logged in, the difference is invisible. On one that reboots to the login
window, the cluster waits there. That is better than a daemon that starts and
then cannot make a VM.

`launchd` restarts the cluster if it falls over, and does not restart one that
was stopped on purpose. It cannot tell those apart by itself, since both end
with the processes gone, so `ferry down` leaves a marker in `~/.ferry/stopped`
and `ferry up` clears it. Without that, `ferry down` stopped the cluster and
launchd started it again five seconds later, and there was no way to turn ferry
off at all while the agent was registered.

The marker means *this session*, not forever: after a reboot the agent starts
the cluster again.

Registering the agent starts the cluster too, because of `RunAtLoad`, so
`ferry service install` on a Mac with a cluster already up holds the one that is
running rather than starting a second.

The agent's log is `~/.ferry/logs/service.log`.

**A Mac that joined another cluster does not come back on its own.** A worker's
kubelet certificate and kubeconfig live under `/tmp`, and they have to: macOS
caps a unix socket path near 104 bytes, and the kubelet builds its podresources
socket beneath `--root-dir`. Those do not survive a reboot, so the agent says
what happened and leaves it alone rather than starting a control plane on a
machine that is meant to be a worker. Rejoin with a fresh token.

## Mode 2 machines

A release carries mode 2, where the node is the VM and pods inside it are
ordinary Linux containers sharing its kernel ([MACHINES.md](MACHINES.md)). It is
**on by default** for a new cluster, and a pod that names no RuntimeClass runs
on a machine. Machines are made for pods as they need them, so there is nothing
to declare. A machine can still be declared by hand:

```sh
ferry machines enable     # only for a cluster that has them off
kubectl apply -f - <<'EOF'
apiVersion: ferry.dev/v1alpha1
kind: Machine
metadata: {name: worker-0}
spec: {cpus: 2, memory: 2Gi, node: {labels: {ferry.dev/mode: shared}}}
EOF
kubectl get machines
```

Mode 2 is built through milestone 6: a `Machine` becomes a node, a pod that fits
no node provisions a machine and consolidation reclaims it, and pods reach each
other across both modes. It is the default because provisioning removed the
reason it was not: a machine is made to fit the pods waiting for it, so
nothing is sized up front, and an empty one is taken away. It does start three
more daemons and hold a vmnet network on every cluster, which `ferry machines
disable` (or `machines: false`) avoids for a cluster that will never run one.
Clusters made before it was the default keep machines off, so upgrading does
not change where their pods land. The choice is remembered per cluster, so
`ferry up` and the login agent bring machines back.

The release ships the node image as an **OCI layout**, not as a disk. The first
`ferry machines enable` unpacks it to `~/.ferry/node.ext4` (~400 MB) with
`ferry-node`'s own unpacker, so the installing Mac does not need anything
beyond what a release already carries. It unpacks again whenever the layout
changes: on every upgrade to a release with a different node image, and after
any `ferry node-image`. The ~400 MB is paid once per node image rather than
once per Mac. Machines that already exist keep the disk they were given;
delete and re-apply a `Machine` to move it onto a new image. A running
cluster is only needed to *create* the layout, which happens on the machine
cutting the release:

```sh
./ferry build         # adds ferry-machined, ferry-karpenter and ferry-node
./ferry up             # 'ferry node-image' builds itself with 'ferry image build'
./ferry node-image    # the node image itself (slow, needs 'ferry up' first)
```

A release can be built without it (`release/build.sh --without-node-image`); its
`VERSION` records that, and `ferry machines` says so rather than failing on a
missing directory. Mode 1 is unaffected either way.

### Choosing a mode

[RUNTIMES.md](RUNTIMES.md) is the guide: workload examples, defaults, and what
to do when a pod will not start. In short, a pod picks with a RuntimeClass, the
way it would pick Kata or gVisor:

```yaml
runtimeClassName: ferry-shared   # dense, one kernel for many pods
runtimeClassName: ferry-vm       # a kernel each
```

Each class is a node selector underneath, on the label `kubectl get nodes`
already shows, so the older spelling still works and places a pod identically:

```sh
kubectl get nodes -L ferry.dev/mode
```

```yaml
nodeSelector: {ferry.dev/mode: shared}       # same as ferry-shared
nodeSelector: {ferry.dev/mode: vm-per-pod}   # same as ferry-vm
```

The Mac node sets `vm-per-pod` on its own kubelet; `ferry-machined` labels each
machine `shared` once its node registers. `ferry up` installs both classes
(`manifests/runtimeclasses.yaml`). ferry-cri refuses a sandbox whose handler is
not its own, so a `ferry-shared` pod that somehow reaches the Mac fails with a
reason rather than quietly becoming a VM.

A pod that names neither goes wherever it fits unless the cluster has a
default; see `defaultRuntime` under [Configuration](#configuration).

`ferry-vm` also carries a pod overhead: the ~133 MiB a pod VM costs before its
workload does anything, counted by the scheduler on top of the pod's requests.
Only a pod that names the class is charged it, because Kubernetes has no
default RuntimeClass to charge the rest. The memory-derived `maxPods` stays as
the ceiling for pods that do not.

### Cluster DNS inside machines

Machines resolve through their own CoreDNS, behind `kube-dns` at `10.96.0.10`,
with kube-proxy running on each machine to answer that address. `ferry machines
enable` installs both as DaemonSets pinned to `ferry.dev/mode: shared`, so they
run no pods until a machine exists.

Mode 1's CoreDNS is a `ferry-cri` pod on the Mac. Machines once had no route to
it; since milestone 6 they do, and the split stays by choice: DNS on each
machine answers locally and keeps working when no other node is up
([MACHINES.md](MACHINES.md#cluster-dns-is-per-mode-for-now)). Nothing here
changes mode 1: its kubelet is told CoreDNS's pod address directly and never
consults this Service.

`FERRY_MACHINE_DNS_IP` moves the address. A `kube-dns` Service that already
exists somewhere else is reported rather than applied over, because a ClusterIP
cannot be changed once set.

## kubeconfig

```sh
ferry kubeconfig            # prints the path
ferry kubeconfig --merge    # adds it to ~/.kube/config as context "ferry"
```

`ferry up` merges for you, so `kubectl` works as soon as it returns, the way
it does after `kind create cluster`. Each profile gets its own cluster, user
and context name (`ferry-e2e` for the `e2e` profile), so two clusters on one
Mac cannot end up sharing one API server's entry.

It switches kubectl to the new context only when that cannot take you off
something that matters:

| current context before `ferry up` | after |
|---|---|
| none, or one that no longer exists | ferry's |
| another ferry profile's | ferry's |
| anything else (a cloud cluster, kind, minikube) | unchanged; `ferry up` prints the `use-context` line |

The first merge backs `~/.kube/config` up as `config.before-ferry.<time>`; a
plain `ferry kubeconfig --merge` backs it up every time. Merging uses kubectl's
own merge. To leave `~/.kube/config` alone entirely:

```sh
ferry config set mergeKubeconfig false     # or FERRY_MERGE_KUBECONFIG=0 for one run
export KUBECONFIG=$(ferry kubeconfig)
```

## Upgrading ferry

Run the installer again. It unpacks the new release beside the old one and moves
`~/.ferry-dist/current`, so every launcher and the LaunchAgent follow without
being relinked. That is why `current` exists, and why ferry stops resolving
symlinks there rather than pinning itself to the version directory.

A cluster that is up while you upgrade keeps running the old release until it
restarts. `ferry up` and `ferry status` say so, and name the release it is on.
Restart it to finish the upgrade; workloads, volumes and the cluster's state
are kept:

```sh
ferry down && ferry up
```

A cluster keeps the Kubernetes it was created with across a ferry upgrade.
If the new release does not carry that version in its tarball, it downloads it
the first time the cluster starts, as long as the release still offers it.
New clusters start at the version the new release carries.

`ferry upgrade apply`, which moves a running cluster to another Kubernetes
while keeping its data, needs a checkout. It compiles a kubelet from a patched
Kubernetes tree, and a release carries neither the tree nor a toolchain. In a
release, `ferry upgrade` says so and stops, rather than finding out several
minutes in. To try a cluster on another version, create one beside it:
`ferry -p next up --kubernetes-version v1.37`.

## Choosing the Kubernetes version

```sh
ferry version                                   # what this ferry offers
ferry up --kubernetes-version v1.35             # a new cluster at v1.35
ferry -p old up --kubernetes-version v1.34      # another, beside the first
```

A minor (`v1.35`) picks the newest patch offered for it. The version is
chosen when a cluster is created and recorded beside its data. Every later
`ferry up` starts it at that version, and asking an existing cluster for a
different one is refused rather than silently ignored. A release carries one
Kubernetes in its tarball and publishes each other version it offers as a
separate download (about 150 MB), fetched and checksummed the first time a
cluster asks for it. A checkout builds the version instead, which takes
minutes because the kubelet compiles from source.

`kubectl` warns when it is more than one minor away from the server. That is
upstream's skew policy, not ferry's, and is harmless for most commands.

In a checkout, where any version is a build input,
`ferry upgrade plan|apply|nodes|rollback` works as documented in
[UPGRADES.md](UPGRADES.md).

## Uninstalling

```sh
ferry uninstall             # stop the cluster, remove the agent, unlink the CLI
ferry uninstall --purge     # and delete ~/.ferry: etcd, the PKI, every object
```

Without `--purge` the cluster's state is kept, so reinstalling brings the same
cluster back. With it, there is no undo and no backup taken; it asks you to type
`yes` unless given `--yes`.

The release directory itself is left for you to `rm -rf`, because ferry is
executing out of it at the time.

## Where get.ferry.kurpuis.com comes from

GitHub Pages, published from `main` by
[`.github/workflows/pages.yml`](../.github/workflows/pages.yml) whenever
`install.sh`, `CNAME` or the workflow changes. The script is served at `/` and
at `/install.sh`. The workflow runs `sh -n` on it first, because a syntax error
here is a broken install command for every new user, on a path no test of ferry
would catch.

Publishing from `main` rather than keeping a copy on a `gh-pages` branch is the
point: a copy drifts, and the installer people run would slowly stop being the
one in this repository with nothing saying so.

**One-time setup**, which is DNS and a repository setting rather than anything
in this tree:

1. **DNS.** A `CNAME` record for `get.ferry.kurpuis.com` pointing at
   `imaustink.github.io`. Not an `A` record and not the apex: a nested
   subdomain as a `CNAME` is the case GitHub supports. This one is declared
   in the homelab repository as an ExternalName Service that ExternalDNS turns
   into the record.
2. **Pages source.** In the repository's Settings → Pages, set the source to
   **GitHub Actions**. The workflow cannot set this itself: `configure-pages`
   fails with *"Get Pages site failed… verify that the repository has Pages
   enabled"* until it is set.
3. Push to `main`, or run the workflow by hand.
4. Once DNS resolves, tick **Enforce HTTPS**. GitHub issues a Let's Encrypt
   certificate for the subdomain automatically. It cannot do that until the
   `CNAME` record is in place, so this step comes last.

### The domain is two files that have to agree

The [`CNAME`](../CNAME) file at the root of this repository holds the domain,
and the workflow copies it into the published site. That copy is what binds the
domain on GitHub's side, and it has to match the DNS record pointing at Pages.

The domain is in a tracked file rather than in a workflow step so that losing it
takes deleting something on purpose. It does **not** remove the dependency on
the workflow: with the Pages source set to GitHub Actions, the published site is
only what the job uploads, so nothing in this repository is served by itself. A
deployment whose artifact lacks `CNAME` resets the domain to
`imaustink.github.io`, and the site stays up while every install command in
these docs stops working. That is why a test asserts the file exists, names the
same host as `install.sh`, and is copied into `_site`.

Serving the file directly, with no workflow at all, would mean switching Pages
to *Deploy from a branch*. That also needs the served content committed, an
`index.html` holding a second copy of `install.sh`, which is the drift this
arrangement exists to avoid.

Until all of that is done, the installer still works by naming the release
directly:

```sh
FERRY_VERSION=v0.1.0 \
  FERRY_DOWNLOAD_BASE=https://github.com/imaustink/ferry/releases/download/v0.1.0 \
  sh install.sh
```

`FERRY_INSTALL_URL` overrides the hostname ferry prints in `ferry token create`
and in its release-guard messages, for anyone serving the installer elsewhere.

## Notes

**Gatekeeper.** `curl` does not set `com.apple.quarantine`, so a piped install is
not blocked. A browser does, so the installer clears the flag anyway. A
quarantined binary is killed at launch with nothing useful said about why.

**Size.** The tarball is a few hundred megabytes. It carries a kubelet, three
control plane binaries, etcd, a Swift runtime, seven Go daemons, the CNI plugins
for two architectures, and a Linux kernel. Nothing is stripped: `strip`
invalidates the ad-hoc signature the Go linker puts on every arm64 binary, and
macOS answers an invalid signature with a bare `Killed: 9`.

**Where things are.**

```
~/.ferry-dist/versions/ferry-<version>/   the release
~/.ferry-dist/current                     -> the one in use
~/.ferry/                                 the cluster: etcd, PKI, kubeconfigs, logs
~/.ferry/logs/service.log                 what the login agent did
~/Library/LaunchAgents/dev.ferry.default.plist
```

A worktree gets its own profile, its own state directory, its own ports and its
own agent; see [PROFILES.md](PROFILES.md). An installed release is always the
`default` profile, since there is one per Mac.
