<img src="assets/ferry.svg" alt="" width="72">

# ferry

**Kubernetes on the Mac, faster and leaner than a Linux VM running Docker
running Kubernetes, and working toward production grade.**

Most ways to run Kubernetes on a Mac stack three layers: a Linux VM sized
before you start, Docker inside it, and a cluster inside Docker. ferry removes
the layers. etcd, the API server, the controller manager and the scheduler run
as native macOS processes, and so does the Mac's own kubelet. Workloads run on
Apple's Virtualization framework directly, with nothing nested and no Docker
Desktop anywhere.

On the same Mac, against kind and minikube on the same Kubernetes
([how it was measured](#how-it-compares)):

| | ferry | kind | minikube |
|:--|--:|--:|--:|
| a usable cluster | **12.4 s** | 25.8 s | 29.4 s |
| idle memory on the Mac | **432 MiB** | 4,148 MiB | 3,632 MiB |
| idle CPU | **2.7%** | 29.4% | 27.8% |
| memory you size before the first pod | **none** | Docker's VM | Docker's VM |
| etcd writes survive power loss | **yes** | no | no |

These ferry figures were measured with machines off, pods as VMs of their own.
A new cluster now runs machines by default, which adds ferry-machined,
ferry-node and Karpenter: the `mode 2` column [below](#how-it-compares) is
closer to that, and these will be re-measured.

Speed is half the point. The other half is a cluster you can keep: writes are
durable by default, the control plane upgrades in place without dropping a
request, NetworkPolicy is enforced, and more than one Mac can join one cluster.
The goal is **production-grade Kubernetes on macOS**. ferry is not there yet,
and [the road to production](#the-road-to-production) lists what is missing.

### How it runs a pod

A pod runs one of three ways, chosen with `runtimeClassName`
([docs/RUNTIMES.md](docs/RUNTIMES.md)):

| runtime class | a pod is | for |
|:--|:--|:--|
| `ferry-shared` | a container on a Linux node VM, a *machine*, sharing its kernel | density: about 14 MiB a pod |
| `ferry-vm` | a virtual machine of its own, with its own kernel | isolation: about 133 MiB an idle pod, booted in a third of a second |
| `ferry-macos-vm` | a macOS VM of its own | Darwin workloads |

Nothing is sized up front. Machines are made by Karpenter, with
ferry as its cloud provider, to fit the pods waiting for them, and taken away
when they are empty ([docs/MACHINES.md](docs/MACHINES.md)). Pod VMs are lazily
backed: 128 of them configured with 512 MiB each used 1.6 GiB of the Mac.

A pod that names no RuntimeClass runs as `ferry-shared`, and isolation is
`runtimeClassName: ferry-vm` away. A cluster made before `ferry-shared` became
the default keeps what it had. The docs call the two *mode 2* (machines) and
*mode 1* (a VM per pod).

## Quick start

Apple silicon and macOS 26 are the only requirements. No Docker, no `sudo`.

```sh
curl -sfL https://get.ferry.kurpuis.com | sh -    # installs ferry and kubectl, starts a cluster

kubectl create deployment web --image=nginx --replicas=3
kubectl expose deployment web --port=80 --type=LoadBalancer
curl http://localhost                               # served by one of the three pods

ferry down                                          # stop it; 'ferry up' brings it back
```

The first pod waits while a machine is made for it, a matter of seconds
(a machine is Ready in about 16), and the pods after it start in under a
second. `ferry up` merges its credentials into `~/.kube/config`, so `kubectl`
works the moment it returns. It switches your current context only when that loses
nothing: when there is none, or it is another ferry cluster's.

### Coming from kind or minikube

| you want to | kind | minikube | ferry |
|:--|:--|:--|:--|
| start a cluster | `kind create cluster` | `minikube start` | `ferry up` |
| a second, named one | `kind create cluster --name x` | `minikube start -p x` | `ferry -p x up` |
| list them | `kind get clusters` | `minikube profile list` | `ferry profile ls` |
| stop it, keeping its data | — | `minikube stop` | `ferry down` |
| delete it | `kind delete cluster` | `minikube delete` | `ferry down --purge` |
| pick the Kubernetes version | `--image kindest/node:v1.x` | `--kubernetes-version` | `ferry up --kubernetes-version v1.35`, for a new cluster; `ferry version` lists what is offered |
| use a local image | `kind load docker-image x` | `minikube image load x` | `ferry image load x` |
| build one, with no Docker | — | `minikube image build` | `ferry image build -t x .` |
| list and remove images | `crictl` in the node | `minikube image ls`, `minikube image rm x` | `ferry image ls`, `ferry image rm x`, `ferry image prune -a` |
| tag, export, pre-pull | — | `minikube image tag`, `image save`, `image pull` | `ferry image tag a b`, `ferry image save -o x.tar x`, `ferry image pull x` |
| what is using the disk | — | — | `ferry system df`, then `ferry system prune` |
| delete clusters left empty | — | — | `ferry profile prune` |
| turn on an addon | — | `minikube addons enable x` | `ferry addons enable x` |
| reach a LoadBalancer | extra port mappings | `minikube tunnel` | nothing to do: it is on `localhost` and the LAN |
| more nodes | config file | `minikube node add` | `ferry node add x`, or another Mac with `ferry join` |
| logs for a bug report | `kind export logs` | `minikube logs --file` | `ferry logs --bundle` |
| shell completion | `kind completion zsh` | `minikube completion zsh` | `ferry completion zsh` |
| what is wrong with this machine | — | — | `ferry doctor` |

## Install, in more detail

```sh
curl -sfL https://get.ferry.kurpuis.com | sh -
```

That downloads a release, puts `ferry` and a matching `kubectl` on your PATH,
and starts a cluster. `ferry service install` makes it come back at every login.
It needs no Swift, no Go, no Kubernetes source tree, and no `sudo`. The release
carries the kubelet, the control plane, etcd, the runtime and the guest kernel
already built.

Adding a second Mac is one line from the first Mac's `ferry token create`:

```sh
curl -sfL https://get.ferry.kurpuis.com | FERRY_URL=mac1.local:6443 FERRY_TOKEN=F10… sh -
```

A release carries both ways of running a pod. By default a pod runs on a
machine, a Linux node VM whose pods share its kernel
([docs/MACHINES.md](docs/MACHINES.md)), and a pod that asks for `ferry-vm`
gets a VM of its own.

Not sure which setup you want? `ferry init` asks what the cluster is for and
writes the answers to a config file that `ferry config` explains and every
`ferry up` names. The choices are a laptop you develop on, clusters a script
creates and deletes, or an always-on node. See
[Configuration](docs/INSTALL.md#configuration).

Shell completion: `source <(ferry completion zsh)` in `~/.zshrc` (or `bash`,
`fish`). When something goes wrong, `ferry doctor` checks the Mac and
`ferry logs --bundle` collects everything an issue needs into one file.

Details, the environment variables, and how to uninstall are in
[docs/INSTALL.md](docs/INSTALL.md). To build ferry instead of installing it, see
[Building from source](#building-from-source).

## Try it

```sh
kubectl run demo --image=ghcr.io/linuxcontainers/alpine:3.20 --restart=Never \
  --command -- /bin/sh -c "echo hello from ferry; sleep 3600"

kubectl get pods -o wide          # each pod has its own routable address
kubectl logs demo
ping "$(kubectl get pod demo -o jsonpath='{.status.podIP}')"

# Services, routed with kube-proxy's own rules
kubectl run web --image=busybox --restart=Never \
  --command -- sh -c "echo hi from a Service > /tmp/index.html; httpd -f -p 8080 -h /tmp"
kubectl expose pod web --port 80 --target-port 8080
kubectl run probe --image=busybox --restart=Never --command -- sleep 3600
kubectl exec probe -- wget -qO- http://web

ferry status
ferry down
```

A pod chooses between a container on a shared kernel, the default, and its
own VM with `runtimeClassName`:

```sh
kubectl run isolated --image=busybox --restart=Never \
  --overrides='{"spec":{"runtimeClassName":"ferry-vm"}}' -- sleep 3600
kubectl run dense --image=busybox --restart=Never \
  --overrides='{"spec":{"runtimeClassName":"ferry-shared"}}' -- sleep 3600

kubectl get pods -o wide              # isolated on the Mac, dense on a machine
kubectl get nodes -L ferry.dev/mode   # the machine was made for it
```

[docs/RUNTIMES.md](docs/RUNTIMES.md) is how to choose for Deployments and
Jobs, what a pod that names neither gets, and what to do when one will not
start. It also covers [native macOS pods](docs/RUNTIMES.md#macos-pods) —
`ferry-macos-vm`, a Darwin workload in a macOS VM of its own.

`ferry doctor` explains what is missing if the machine is not ready.

### Building an image, without Docker

```sh
ferry image build -t myapp:dev .      # buildkit in a pod; nothing else needed
kubectl run myapp --image=myapp:dev --image-pull-policy=IfNotPresent
```

The builder is buildkit running as an ordinary pod. It has its own kernel, so it
gets the namespaces and the overlayfs it wants without relaxing anything on the
Mac. The client is `buildctl`, which talks to the pod at the address Kubernetes
knows it by, because the Mac is on that subnet already. Nothing is forwarded and
nothing is proxied. The result goes straight into the image store pods are
served from, so there is no registry in the loop.

That store is one node's, so every image loaded or built is also kept by
`ferry-registry` and served read-only to every other node in the cluster. The
other nodes on this Mac ask it before the real registry, and mode 2 machines ask
it at their gateway. For anything it does not hold, it asks the other Macs'
registries over TLS, and those answer only the cluster's nodes. The image
reference does not change. Use `imagePullPolicy: IfNotPresent`. `Never` works
on this Mac's nodes, which a load fills directly. See `FERRY_MACHINE_REGISTRY`
in [docs/INSTALL.md](docs/INSTALL.md).

It needs `buildctl` (`brew install buildkit`) and nothing else. Docker Desktop
does not have to be installed, let alone running.

A tag per build adds up, and the kubelet collects images only once the disk is
85% full. `ferry image ls` shows what every node on this Mac holds, each image's
size and the pods using it, and what each machine's kubelet reports. `ferry image rm x`
removes an image from every node on this Mac, every machine and `ferry-registry`.
A machine has no SSH, so it is reached from a short-lived pod on it that runs
the machine's own `ctr`. `ferry image prune` gives back disk that no image
needs, and `-a` also removes every image nothing in the cluster references: no
pod on any node or machine, and no workload template (a Deployment's old
revisions, kept for rollback, do not count). Both ask the API server what is
referenced, and refuse when it does not answer, so neither removes an image a
machine is still running.

`ferry image tag a b` names an image again on every node, and in ferry-registry
when that holds `a` (machines pull from it; otherwise an older `b` there is
removed and ferry says machines do not get it), `ferry image
save -o x.tar x` writes an OCI archive any of `ferry image load`, `docker load`
and `skopeo` reads, and `ferry image pull x` pulls onto every node before a pod
asks. `ferry image cache` shows the builder's cache and `ferry image cache
prune` clears it without stopping the builder.

Images are one part of the disk a cluster uses. `ferry system df` adds up the
rest (ferry-registry, machines' disks, build cache, volumes, pod data,
Kubernetes versions, logs, and profiles with no cluster left in them) and what
each prune command would give back. `ferry system prune` clears images with no
name, image data nothing refers to, build cache unused for a day and
Kubernetes versions no cluster uses; `-a` also takes every image the cluster
does not reference and all build cache. `ferry profile prune` deletes the
profiles that `ferry down --purge` left empty.

The builder speaks mutual TLS, because it has to listen on the pod's real
address, the only path the Mac has to it, and that address is on a network
every pod shares. A privileged build daemon anything could drive would be a way
to run as root in a VM holding your whole build cache. ferry issues a CA, a
server certificate and one client certificate into `~/.ferry/pki/builder` on
the first build. The daemon requires the client certificate and the Mac has the
only copy. A NetworkPolicy denying every pod goes on as well, though that one
is enforced only on a kernel built by `ferry kernel`, since the stock guest
kernel has no nftables to enforce it with.

Against the workflow it replaces, `docker buildx build` and then `kind load
docker-image`, both warm, from an edited file to a cluster that can run it:

| | `ferry image build` | docker + `kind load` |
|:--|--:|--:|
| alpine, one COPY | **0.47 s** | 1.02 s |
| node app, 92 MB | **1.34 s** | 2.08 s |
| python app, 449 MB | **5.37 s** | 6.69 s |

The builder stays up between builds, because its layer cache is what makes the
second build fast, and it costs about 330 MiB of lazily-backed guest memory to
keep. Docker Desktop's VM occupies 1,741 MiB before it has built anything.
`ferry image build --stop` ends it. Measured in
[experiment 25](experiments/25-build-without-docker/FINDINGS.md).

For an image that also has to run somewhere other than Apple silicon, name the
platforms the way `docker buildx` does:

```sh
ferry image build --platform linux/amd64,linux/arm64 -t myapp:dev .
ferry image build --platform linux/amd64 --no-load --export myapp-amd64.tar .
```

buildkit builds each platform into one image index. The builder VM is arm64,
so `RUN` steps for any other architecture run under the QEMU emulators the
buildkit image ships. Nothing is installed for that, but those steps are
several times slower than native ones. The cluster loads the `linux/arm64`
manifest, and `ferry-registry` keeps the whole index. A build with no
`linux/arm64` manifest has nothing to run here, so it is refused unless it
says `--no-load`, usually alongside `--export`.
`--platform darwin/arm64` is the same as `--os darwin`
([docs/RUNTIMES.md](docs/RUNTIMES.md#building-the-image)). A linux and a darwin
image come from different Dockerfiles, so they are separate builds.

### Addons

```sh
ferry addons list
ferry addons enable registry          # localhost:5001, for the Mac and for pods
crane copy busybox:1.36 localhost:5001/busybox:1.36
kubectl run hi --image=localhost:5001/busybox:1.36 --restart=Never -- echo hi
```

There are eleven, each pinned to a version that has been run here and checked
for what it is for, not only for its pods going Ready: metrics-server,
ingress-nginx and Traefik, a registry, the Kubernetes Dashboard and Headlamp,
cert-manager, the Gateway API CRDs and Envoy Gateway, kube-state-metrics and a
single Prometheus. `enable` waits until the addon works and says why when it
does not. `disable` removes exactly what was applied. Upstream manifests are
fetched by sha256 and cached, so a second enable needs no network. A pod VM
costs roughly 300 MiB, so the addons are the lean variants, and
[addons/README.md](addons/README.md) lists each one's pods and measured memory.

### Limits worth knowing

- **A volume that arrives after boot has slower synced writes until the pod's
  VM is rebuilt.** A pod VM cannot be given a disk once it is running, but
  nothing that arrives late costs it the VM any more. An image -- a main
  container's pulled after its sidecar started, or a `kubectl debug`
  container's -- is mounted into the running VM in about 40 ms, and a claim
  or emptyDir in 2-50 ms, and the container joins in place
  ([experiment 42](experiments/42-late-disks/FINDINGS.md)). A late volume's
  flush is a host `fsync()`, as a boot volume disk's is, but costs about twice
  as much (166 µs against 82).
- **The cluster starts at login, not at boot.** `Virtualization.framework` will
  not make a VM from a process outside a user session, so the login agent is a
  LaunchAgent rather than a LaunchDaemon. A Mac that reboots to the login window
  holds the cluster there until somebody logs in. A Mac that *joined* another
  cluster does not come back at all, because a worker's credentials live under
  `/tmp`. Rejoin it with a fresh token.
- **Services** route inside each pod using kube-proxy's own rules and need no
  privilege on the Mac. The release ships the guest kernel that makes this
  work. A checkout has to `ferry kernel` first, or ferry falls back to a host
  proxy that does need root. Conntrack is not reconciled. TCP and UDP are
  verified end to end. SCTP works inside the cluster only, since macOS has no
  SCTP for a NodePort or LoadBalancer to be served with
  ([experiment 27](experiments/27-edge-policy-sctp/FINDINGS.md)).
- `logs` (including `--previous`), `exec`, `port-forward`, `attach` and `cp`
  all work. Attach needs the pod to set `stdin: true` to accept input, since
  the stream has to be wired in when the container is created.
- **Memory can decide how many pods fit, before the 128-VM ceiling does.** An
  idle pod VM costs **133 MiB** of host memory before its workload does
  anything, flat at 20 and 60 pods. It was 226 MiB until
  [experiment 32](experiments/32-pod-memory-footprint/FINDINGS.md) found most of
  that was read-ahead into the guest agent's binaries and a kernel carrying
  drivers no VM has. Only the guest agent's own disk keeps the small
  read-ahead that saving came from. A pod's image and volume disks read ahead
  1 MiB, which triples a 64 KiB-block read of a large file (4.8 to 14.4 GB/s)
  for 0-4 MiB on alpine, nginx or python, and 17 MiB on node, whose 120 MiB
  binary is paged in by the window. Set `FERRY_POD_READAHEAD_KB` for the node,
  or the `ferry.dev/read-ahead-kb` annotation for one pod. A bigger VM costs
  about 21 MiB more per GiB it is given.
  ferry sets `maxPods` from the machine's memory, budgeting half of it for that
  overhead: 110 from 32 GiB up, 61 on a 16 GiB Mac, overridable with
  `FERRY_MAX_PODS`. The hypervisor's 128-VM ceiling is still shared. Every
  other VM, Docker Desktop included, takes one of ferry's slots. See also
  [experiments/13-shared-kernel-cost](experiments/13-shared-kernel-cost/FINDINGS.md).
- **A ferry-cri that dies keeps its pod network.** vmnet holds a subnet long
  after the process that created it dies with VMs attached -- fifteen minutes
  and more in [experiment 41](experiments/41-vmnet-owner/FINDINGS.md) -- so the
  next start used to land on another subnet, changing every pod address, and a
  Mac joined to others refused to start at all. `ferry-netd` now creates and
  holds the network and outlives a ferry-cri that did not stop cleanly, so the
  next start gets the same subnet. A clean `ferry down` releases it at once, as
  it has since [experiment 22](experiments/22-vmnet-lifecycle/FINDINGS.md). If
  ferry-netd itself dies, ferry-cri stops rather than leave pods nothing can
  reach, and the cluster comes back on a new subnet. vmnet allows 32 networks
  across the whole Mac.
- **`ferry down` leaves the cluster's objects in etcd.** It stops processes and
  deletes nothing. Pods come back on the next `ferry up`.

## Requirements

To **run** ferry, which is what `curl -sfL https://get.ferry.kurpuis.com | sh -` does:

- Apple silicon, macOS 26 (Tahoe)

That is the whole list. The release is built binaries, ad-hoc signed. The
signature carries the `com.apple.security.virtualization` entitlement
`ferry-cri` needs, and an ad-hoc signature is a hash of the binary itself, so
it survives the trip to another Mac.

## How it compares

### Against kind and minikube, on one Mac

Every stack ran on **Kubernetes v1.37.0**, one after another, each on a machine
with the others shut down. Docker Desktop was stopped for ferry's runs, because
ferry does not use it, and 15.6 GiB of idle VM on the machine is not the
baseline ferry actually has.

| | ferry | ferry `disposable` | mode 2 | mode 2 `disposable` | kind | minikube |
|:--|--:|--:|--:|--:|--:|--:|
| a pod is | its own VM | its own VM | a container | a container | a container | a container |
| needs Docker Desktop | **no** | **no** | **no** | **no** | yes | yes |
| writes survive power loss | **yes** | no | **yes** | no | no | no |
| create a cluster | 12.4 s | **11.4 s** | 25.7 s | 19.9 s | 25.8 s | 29.4 s |
| delete it | 0.35 s | 0.35 s | 0.49 s | **0.43 s** | 0.45 s | 13.5 s |
| start one pod | 0.46 s | **0.40 s** | 0.57 s | 0.52 s | 0.56 s | 0.60 s |
| start 10 | 1.70 s | 0.63 s | 0.85 s | **0.60 s** | 0.67 s | 1.09 s |
| start 20 | 3.39 s | 3.27 s | 1.19 s | **0.77 s** | 0.89 s | 1.99 s |
| idle memory | **432 MiB** | **436 MiB** | 1,196 MiB | 1,189 MiB | 4,148 MiB | 3,632 MiB |
| ↳ of that, Docker before any cluster | **0** | **0** | **0** | **0** | 1,685 MiB | 1,679 MiB |
| idle CPU | **2.7%** | **2.6%** | 8.3% | 6.8% | 29.4% | 27.8% |
| per pod | 240 MiB | 239 MiB | **14 MiB** | **14 MiB** | 20 MiB | 20 MiB |

`disposable` is `ferry up --disposable`, durability `process-crash`, which used
to be called `relaxed` and is explained below. The four ferry columns are two
choices, not four products. A pod is either its own VM or a container on a
shared one, and writes either reach the disk before they are acknowledged or
they do not.

**Disposable buys mode 2 a great deal and mode 1 almost nothing.** A 20-pod
burst goes 1.19 s to 0.77 s on mode 2 and 3.39 s to 3.27 s on mode 1. Mode 1's
pod start is a virtual machine booting, and no disk barrier was ever what held
it up. If you want the fast numbers you want mode 2, and if you want one kernel
per pod you are paying for the kernel, not for `fsync`.

CPU is percent of one core over a 60-second window with the cluster up and
nothing scheduled. This Mac has sixteen.

**"Create a cluster" means a cluster you can use**, with every node Ready and
every `kube-system` pod Running, not the moment the command returns. Those are
not the same for every tool, and most of this row is the gap between them:

| | the command returns | usable | still settling |
|:--|--:|--:|--:|
| `kind create cluster` | **7.7 s** | 26.6 s | 18.9 s |
| `ferry up` | 12.7 s | **12.9 s** | 0.3 s |

kind hands the prompt back after 7.7 s and finishes bringing the cluster up
behind you. `ferry up` waits for CoreDNS before it says it is up, and is then
done. Timing when the command returned would make kind look 1.6× faster here,
when it is 2× slower to a cluster that works, so the table times the second
column for both.

Both stacks pay about the same for the part neither controls.
kube-controller-manager takes 7.5 s on ferry and 8.9 s on kind to get from
starting up to running its deployment controller, and CoreDNS is a Deployment,
so its pod cannot exist until that happens.

**Idle memory is one measurement, taken the same way for every column.** It is
the physical footprint on the Mac of that stack's VMs and its own daemons, with
the cluster up and nothing scheduled. That is a correction. The table used to
print ferry's host-side footprint beside kind's memory *used inside Docker's
VM* and call both "idle memory", which made mode 2 read as 1,485 MiB against
kind's 695 and cost ferry a comparison it wins.

The indented row is why the top one is not the whole story either way. Docker
Desktop holds **15.6 GiB and 16 CPUs before the first pod exists**, and charges
the Mac 1.7 GiB while doing nothing. If you already run it for other work,
kind's marginal cost is the difference, 2,463 MiB, and if you don't, it is the
whole 4,148. A pod on kind then costs the Mac nothing extra. It takes a slice of
a VM already reserved, and when the slices run out, pods stop fitting. ferry
reserves nothing, so the two numbers are the same and the indented row is zero.

Mode 1 trades memory for isolation and does not hide it. A pod is a VM with its
own kernel, and 240 MiB each is what that costs. Mode 2 is the other end, at
14 MiB a pod against kind's 20 on the same host basis, and still no Docker.

Measured inside the guest instead, the basis kind's cell used to be on, mode
2's node holds 227 MiB against kind's 769 and minikube's 698. That figure
flatters ferry and is not the one in the table. kind and minikube put an entire
cluster inside one guest, while mode 2's guest holds only the node. Its control
plane is the native processes already counted in the host row.

**Where ferry is slower, it is slower.** kind starts 20 pods faster than ferry
mode 2 at `power-loss` durability, 0.89 s against 1.19 s, and deletes a cluster
a shade faster than mode 2 does. Mode 2 also takes twice as long as mode 1 to
create, because it is a mode 1 control plane with a Linux node booted on top of
it. `--disposable` turns the burst around (0.77 s) and is the setting to use if
that row is the one you care about, but at `power-loss` durability kind wins it.

Deleting used to be on that list and is not any more, which took three rounds.
Both deleting and mode 2's creation were mostly waiting rather than work:

- **Teardown** was 3.9 s in mode 1 and 8.1 s in mode 2. `kube-apiserver` spent
  two seconds draining its watches, and on `--purge` it drained them into a
  data directory deleted milliseconds later. Every teardown loop polled at
  half-second ticks for processes that exit in tens of milliseconds. A fixed
  `sleep 1` waited on a service proxy that does not exit on SIGTERM at all.
  The components were then stopped one at a time, and the control plane after
  all of them, though on `--purge` nothing between the two needs an API
  server. Signals now go out in order and the waits overlap.
- **Mode 2 creation** was 32.6 s. Seven of those seconds were the node not
  being Ready, because the kubelet cannot report `NetworkReady` until its CNI
  configuration exists, and that was written after an eight-second sleep whose
  only job was logging diagnostics. Another 4.6 s went on `ferry-karpenter`
  failing to start. It binds port 8081 for its health probe, which, unlike
  every other port ferry uses, was not shifted per profile, so a second ferry
  on the same Mac panicked on it.

`--purge` now skips the drain, plain `ferry down` keeps it because that
cluster is meant to come back, the ticks are 50 ms, the diagnostics run in the
background, and karpenter's port is shifted with the rest.

### Durability is a choice, and it is yours

The row that says **writes survive power loss** is the one to read first,
because it is the only row where kind and minikube have no answer.

`ferry up` defaults to durability **`power-loss`**: every etcd commit reaches the SSD
before it is acknowledged. Nothing else in this table does that. kind and
minikube run etcd inside Docker Desktop's Linux VM, where the same call reaches
a disk image on the host and is acknowledged before it is durable. Pull the
power mid-write and they can lose commits the API server already confirmed.

That guarantee is not free, and it is not always wanted:

```sh
ferry up                        # durability power-loss, the default
ferry up --disposable           # durability process-crash: speed instead, remembered
```

| | mode 2 `power-loss` | mode 2 `process-crash` | mode 1 `power-loss` | mode 1 `process-crash` |
|:--|--:|--:|--:|--:|
| start one pod | 0.57 s | **0.52 s** | 0.46 s | 0.40 s |
| start 10 | 0.85 s | **0.60 s** | 1.70 s | 0.63 s |
| start 20 | 1.19 s | **0.77 s** | 3.39 s | 3.27 s |
| an etcd commit | 9.7 ms | **0.14 ms** | 9.7 ms | 0.14 ms |
| survives power loss | **yes** | no | **yes** | no |

In mode 2 that turns a 20-pod burst from slower than kind into faster than it,
1.19 s to 0.77 s against kind's 0.89 s. In mode 1 it does almost nothing for a
20-pod burst, 3.39 s to 3.27 s, because a pod there is a virtual machine
booting and `fsync` was never what it was waiting for. The flag is worth using
on mode 2 and close to pointless on mode 1.

It is the right setting for a cluster you recreate from a script, and the
wrong one for a cluster holding something you would have to rebuild by hand.
`ferry status` says which one you are on, and `ferry up` warns every time it
starts a `process-crash` cluster, so you cannot forget it is set.

**The names say what survives.** `power-loss` keeps every acknowledged write
through a pulled plug. `process-crash` keeps them through etcd or ferry
crashing, because they are in the OS's cache by then, but not through a kernel
panic or a power loss. They were `full` and `relaxed`, which said how hard ferry
tried rather than what you keep. Both old names are still accepted, and a
cluster that recorded one keeps meaning the same thing.

**Why the gap exists at all.** macOS has two durability calls. `fsync(2)` hands
the data to the OS, and `fcntl(F_FULLFSYNC)` flushes the drive's own write
cache. Go's `os.File.Sync()` is `F_FULLFSYNC` on darwin and `fsync(2)` on
linux, and etcd is written in Go. Measured on this Mac, same SSD:

| | |
|:--|--:|
| `fsync(2)`, natively on macOS | 0.031 ms |
| **`F_FULLFSYNC`, natively on macOS** | **3.961 ms** |
| `fsync(2)`, inside Docker Desktop's VM | 0.042 ms |

So ferry's etcd, running natively, asks the SSD to flush on every commit and
waits ~4 ms for it. kind's etcd makes the identical Go call on Linux, where it
compiles to the cheap one. The same source line runs 128× apart depending on
which kernel it was built for. kind is not skipping a step ferry takes. It runs
where that step is not offered, and it cannot opt back in.

Measured by [experiment 24](experiments/24-benchmark-harness/FINDINGS.md) on:

| | |
|:--|:--|
| machine | MacBook Pro, Apple M4 Max, 16 cores (12P + 4E), 128 GB |
| macOS | 26.6.2 (25G83), APFS on the internal SSD |
| Docker Desktop | 29.2.1, its VM sized 16 CPUs / 15.6 GiB |
| kind / minikube | v0.32.0 / v1.38.1 |
| Kubernetes | v1.37.0 on all four |

**What it does not establish.** One run per stack, so these are the shape of
the difference and not three significant figures. Pod-start times are polled
rather than watched and carry roughly 40 ms of the harness's own loop. Watched,
mode 2's single pod is nearer 190 ms. Disk is deliberately not in the table.
ferry's figure would include the node image it boots and kind's would not,
because that image is shared with every other cluster kind makes. The per-pod
figures for kind and mode 2 are a few MiB read inside a guest and are noisy at
this scale. The 10-pod cell put kind at 0.9 MiB a pod and the 20-pod cell at
5.8.

**Every row above is one battery**, re-run 2026-09-21 after three things were
found wrong with the previous one. Each is now recorded per stack in
`results/raw.tsv` rather than left to be noticed:

- **A Docker-based stack needs Docker restarted before its baseline.** Docker
  Desktop's VM does not release pages when a cluster is deleted. It measured
  3,891.2 MiB before a `kind delete` and 3,891.2 MiB after, so minikube,
  running second, inherited kind's pages as its baseline and its own cluster
  fitted inside memory already charged. That is why the cluster was once
  reported as adding 10 MiB. Restarted first, it adds 1,953 MiB, which is the
  3,632 above less the 1,679 Docker was holding before it. ferry needs no
  equivalent. Its VMs exit with the cluster, so its baseline is a real zero.
- **Durability has to be passed, not inherited.** `ferry up` remembers the
  setting per cluster and `ferry down --purge` does not clear it, so an
  unflagged run silently takes the last one's. Measured that way, all four
  ferry columns came out `relaxed` (now `process-crash`) and mode 2's 20-pod
  burst read 0.64 s instead of 1.19 s, a number that would have had mode 2
  beating kind on a row it loses. The harness now passes `--durability` every
  time and records what `ferry status` reports back. The setting now lives in
  a config file that `ferry up` names every time it starts, rather than a
  marker nothing mentioned.
- **An unreadable VM is not a free one.** `vmmap` occasionally returns nothing
  for a process, and the footprint helper used to skip it silently, so a mode 2
  cluster reported 670.8 MiB across two VMs where every comparable run reported
  ~980. Reads that fail are now counted into a `footprint_unread` row.

**Mode 2's node is sized as ferry ships it,** 2 GiB, not the 15 GiB the harness
used to mirror Docker Desktop with. A ceiling costs memory even untouched,
because the guest kernel allocates a `struct page` per 4 KiB of it at boot. So
15 GiB cost 1,538 MiB idle against 1,182 and bought nothing. The 20-pod burst is
1.22–1.26 s across 2, 4, 8 and 15 GiB, medians of three.

**Mode 1 is the isolation choice, and mode 2 the efficient one.** A pod VM
costs a kernel's worth of memory and a boot, and buys a kernel of its own:
containers in it share localhost and IPC with no pause container, and nothing
it does reaches another pod's kernel. A machine's pods are ordinary containers,
~45 ms to start against ~300 ms for a pod VM, at a fraction of the memory.
There is nothing to size in either. A pod that fits nowhere causes a machine
shaped to fit it, and an idle machine is taken away again, which is what
returns its memory, since a VM that keeps running keeps the pages it has
touched. [docs/MACHINES.md](docs/MACHINES.md) is the case for machines and
what they cost.

## The road to production

ferry aims to be Kubernetes you can run for real on a Mac: a cluster that holds
data you care about, upgrades without an outage, keeps workloads apart, and
spans more than one Mac. Much of that is in place:

- etcd acknowledges a write only once it is on the SSD, by default.
- The control plane and each node upgrade in place, with no failed request
  under a 50 ms probe, and roll back ([docs/UPGRADES.md](docs/UPGRADES.md)).
- RBAC, NodeRestriction and a certificate per node; NetworkPolicy enforced in
  each pod and at the edge; pods mount only their own volumes and what the Mac
  offers.
- What may change between 1.x releases is written down
  ([docs/COMPATIBILITY.md](docs/COMPATIBILITY.md)).

What stands between that and production grade, among others:

- **One etcd member and one API server.** There is no high availability, and
  an etcd version change would be an outage.
- **It starts at login, not at boot.** `Virtualization.framework` needs a user
  session, and a Mac that joined another cluster does not come back after a
  reboot without a fresh token.
- **A volume lives on one Mac**, and a ReadWriteMany volume does not keep
  `chown`.
- **More than one Mac has been simulated, not measured** on two physical Macs.
- **A hostPath** of type `DirectoryOrCreate` is still created on the Mac
  before the mount is refused.

[docs/GAPS.md](docs/GAPS.md) is the full list, each item measured against a
running cluster.

## Status

What works, and where it was measured.
[docs/HANDOFF.md](docs/HANDOFF.md) is the architecture and the gotchas that
cost time, as they stood when `ferry-cri` first ran pods.
[CHANGELOG.md](CHANGELOG.md) is what changed, and
[CONTRIBUTING.md](CONTRIBUTING.md) how to report a bug or send a change.

- **Control plane runs natively on macOS.** etcd, kube-apiserver,
  kube-controller-manager and kube-scheduler run as darwin/arm64 processes. The
  API server reports `/version` as `platform: darwin/arm64`, the controllers
  turn a Deployment into a ReplicaSet and Pods, and ServiceAccount tokens are
  issued.
- **The kubelet works on macOS** with ~450 lines of platform glue. It drives a
  full pod lifecycle over CRI. See
  [experiments/01-kubelet-cri-surface](experiments/01-kubelet-cri-surface/FINDINGS.md).
- **The Mac registers as a real Kubernetes node** and runs scheduled
  workloads. `kubectl get nodes` reports `OS-IMAGE: macOS 26.6.2`, and a
  10-replica Deployment reaches 10/10. See
  [experiments/02-node-registration](experiments/02-node-registration/FINDINGS.md).
- **The VM ceiling is 128, and Kubernetes' default is 110.** One VM per pod
  fits, with 18 to spare. Guests boot to userspace in ~0.12s and VM memory is
  lazily backed: 64 GiB configured cost 1.6 GiB resident. See
  [experiments/03-vm-ceiling](experiments/03-vm-ceiling/FINDINGS.md).
  The ceiling does not depend on devices: 128 bare, 128 with a NIC each, 128
  with a NIC and a rootfs block device each.
- **Routable per-pod networking works.** A `VmnetNetwork` allocates an address
  per pod with the Mac as gateway. A real Alpine pod boots in **0.33s**,
  answers ping from the host in **0.34ms**, and reaches another pod directly.
  No root required. See [experiments/04-pod-networking](experiments/04-pod-networking/FINDINGS.md)
  and [docs/POD-NETWORK.md](docs/POD-NETWORK.md).
- **`ferry-cri` runs real pods.** It is a CRI implementation in Swift on Apple's
  Containerization framework. `kubectl` schedules pods, and each becomes its own
  VM with its own routable IP, reachable from the Mac at ~0.4ms. The API server
  advertises the pod gateway, so it is reachable from inside a pod. See
  [experiments/05-real-pods](experiments/05-real-pods/FINDINGS.md).
- **Volumes work.** Mounts become virtiofs shares into the pod VM. Projected
  ServiceAccount tokens, ConfigMaps and emptyDir are all verified, including a
  pod that authenticates to the API server with its own token. A ReadWriteOnce
  PersistentVolume and an emptyDir are each an ext4 disk image attached to the
  pod's VM instead, so `chown` works on them. virtiofs is served as the Mac
  user, which cannot give a file away, and an init container that chowns its
  data directory, as most stateful charts have, crashlooped forever on a share.
  An emptyDir with `medium: Memory` is a tmpfs inside the pod's VM, sized by
  its `sizeLimit`, and carried across a rebuild of the VM. See
  [experiments/30-volumes-and-logs](experiments/30-volumes-and-logs/FINDINGS.md).
- **Resource limits and securityContext work.** The kubelet does not send
  `ContainerConfig.Linux` on darwin, so every pod silently ran unbounded with
  default capabilities. ferry's kubelet derives that code path for darwin.
  A pod with `limits.memory: 300Mi` now gets `memory.max=314572800` in its
  guest cgroup, and `NET_ADMIN` reaches the container.
- **`kubectl attach` works.** The framework cannot re-open a running
  process's stdio, but ferry owns that stdio, so attach subscribes to the
  writer the container's output already flows through.
- **`kubectl port-forward` works.** Pod IPs are routable from the Mac, so
  there is no namespace to enter, and the streamer dials the pod directly.
- **Sidecars work.** Containers in a pod share one VM, and therefore one
  network stack. A process in one reaches a listener in another over
  `127.0.0.1`. Native sidecars (`restartPolicy: Always` init containers) and
  init containers share it too.
- **A container restarts inside its running pod.** Each image a pod runs is
  one read-only disk and a container's root is an overlay on it, so joining a
  running VM needs no new device. A crashed container is back in **~45ms**,
  its siblings keep their PIDs, and the pod keeps its address. The same path
  runs `kubectl debug` containers and pods of 70 containers, and N containers
  of one image cache it once. See
  [experiments/31-restart-in-place](experiments/31-restart-in-place/FINDINGS.md).
- **`kubectl exec` works**, with stdin, stderr and exit codes. CRI carries exec
  over SPDY rather than gRPC, so `ferry-streamer` terminates that using
  Kubernetes' own streaming server and hands the request to `ferry-cri`.
- **Services route inside the pods, with kube-proxy's own rules.**
  `ferry-proxyd` runs kube-proxy's rule generation natively on macOS and renders
  the ruleset, and each pod applies it to its own kernel. Traffic goes pod to
  pod and nothing needs root. See [docs/SERVICES.md](docs/SERVICES.md).
- **NetworkPolicy is enforced inside the pods.** `ferry-netpol` resolves
  policies to addresses and renders one nftables script per pod, which
  `ferry-cri` loads into that pod's kernel. See
  [docs/NETWORK-POLICY.md](docs/NETWORK-POLICY.md).
- **Pods can use the Mac's GPU.** It is not pass-through, since Apple silicon
  has none and Metal is reachable only from a macOS process. `ferry-gpud` holds
  the GPU, and a pod that requests `ferry.dev/gpu` is handed a unix socket to
  it, relayed into its VM over vsock. A scheduled pod reached 9.4 TFLOP/s of
  Metal matmul and ran the on-device model. A second pod requesting it waits on
  the scheduler, with no device plugin anywhere. Pods share the device by
  preemption. A pod wanting a fraction of a second waits 0.6s while another
  holds 35 seconds of work, or 0.1s if its PriorityClass outranks the pod
  holding the device, and `kubectl` shows what each pod has used. See
  [docs/GPU.md](docs/GPU.md) and
  [experiments/08-vsock-socket-relay](experiments/08-vsock-socket-relay/FINDINGS.md).
- **Cluster DNS works.** CoreDNS runs as a pod on an address reserved before
  any pod can take it, so the kubelet can be told where DNS lives before DNS
  exists. Pods resolve external names and cluster names.
- **Cluster upgrades work.** `ferry upgrade plan|apply|nodes|rollback` moves
  the control plane in place against the same etcd, then drains and replaces
  each kubelet while the runtime keeps holding the pod VMs. A cluster went from
  v1.34.0 to v1.34.11, back, and forward again. The workload kept the same pods,
  the same IPs and zero restarts across the control plane switch, and rollback
  lost nothing because the etcd minor did not change. One version now drives
  the kubelet, the control plane and etcd together. Before, asking for a newer
  one silently produced a kubelet newer than the API server.
  See [docs/UPGRADES.md](docs/UPGRADES.md).
- **A second mode, where the node is the VM.** `kubectl apply` a `Machine`
  and a Linux node VM joins the cluster **Ready in 16 seconds**, running
  containerd and a stock kubelet. `kubectl delete` takes it away in 3: the VM
  stopped, the `Node` removed, and the disk cleaned up behind a finalizer. Pods
  on two machines reach each other, each node routing to the others' pod CIDR
  slices. A pod chooses between the modes with
  `runtimeClassName: ferry-shared | ferry-vm`, which is node selection
  underneath. `nodeSelector: {ferry.dev/mode: shared | vm-per-pod}` still
  works and means the same.

  Nobody declares that `Machine` in the ordinary case. A pending pod that fits
  no existing node creates one sized to fit it, and an empty machine is
  reclaimed a minute later. This is Karpenter, with ferry as its cloud
  provider, running natively beside the control plane rather than as a pod in
  the cluster it provisions for. Pods reach each other across both modes at
  their real addresses, so one `Deployment` can span the Mac node and a
  machine. The Mac node and its machines are counted against one memory
  ledger, so the scheduler is not promised more of the Mac than it has.
  Machines are the default for a new cluster. Built through milestone 6;
  GPU into machines is not built. See [docs/MACHINES.md](docs/MACHINES.md).
- **ferry installs in one line.** `curl -sfL https://get.ferry.kurpuis.com |
  sh -` downloads a release, verifies it, puts `ferry` and a matching `kubectl`
  on the PATH and starts a cluster. Apple silicon and
  macOS 26 are the only requirements, with no Swift, no Go, no Kubernetes
  source tree and no `sudo`. Another Mac joins with one line carrying a token,
  so nobody copies binaries by hand any more. See [docs/INSTALL.md](docs/INSTALL.md).

## Why this can work

Nothing in the control plane touches the kernel. It is a database and three
programs that watch it, so it runs natively on macOS. A native process is
cheaper to start and to keep idle than the same process in a Linux VM, and its
writes can reach the SSD, which etcd in Docker's VM cannot ask for. Only the workloads need Linux, and Apple's Virtualization framework
supplies it without a VM you have to size: a machine for a node whose pods
share its kernel, or a VM per pod.

For the second, Apple's Containerization framework does most of the work. Its
`SandboxContext` gRPC API already models what a pod needs: multiple
containers per VM (`CreateProcessRequest.containerID`,
`ContainerStatisticsRequest.container_ids`, *"Empty = all containers"*),
arbitrary mounts, in-guest network configuration, and cgroups v2 via `vminitd`.
One-container-per-VM is the `container` CLI's policy, not a framework limit.

## Layout

```
install.sh                           what get.ferry.kurpuis.com serves: curl | sh
CNAME                                the domain, copied into the published site
.github/workflows/pages.yml          publishes install.sh to that domain from main
release/cut.sh                       build, package, tag and publish a release from main
release/build.sh                     package a built checkout into a release tarball
release/publish.sh                   put one on GitHub Releases
ferry                                the CLI: doctor, build, init, config, up, down,
                                     status, logs, addons, image, node, join, token,
                                     upgrade, machines, mac-image, service, uninstall
lib/versions.sh                      the version store, and what may follow what
lib/upgrade.sh                       what an upgrade decides: each node's version, what to prune
lib/addons.sh                        ferry addons: render, fetch, apply, wait, record
lib/ports.sh                         the ports an added node holds
addons/                              the addons, each an addon.conf and manifests
build-kubelet.sh                     build darwin kubelet from upstream + overlay
build-kubelet-linux.sh               mode 2's linux kubelet, with one patch
patches/kubelet/                     platform implementations, mirroring upstream paths
patches/kubelet-vX.Y/                per-minor shims, laid over the shared tree
control-plane/                       PKI + up/down for the native control plane
manifests/                           CoreDNS and the RuntimeClasses, rendered at 'ferry up'
manifests/machines/                  kube-proxy, CoreDNS and Karpenter's NodePool for mode 2
tests/                               run.sh: shell, Go and Swift tests, no cluster;
                                     e2e/: against a throwaway cluster. See tests/README.md
docs/                                HANDOFF.md (the first bring-up), INSTALL.md,
                                     GAPS.md (what ferry does not do yet),
                                     RUNTIMES.md (choosing ferry-vm, ferry-shared or a macOS pod),
                                     MACHINES.md (mode 2), SERVICES.md, POD-NETWORK.md,
                                     NETWORK-POLICY.md, GPU.md, UPGRADES.md,
                                     PROFILES.md (several ferrys on one Mac),
                                     EXTERNAL-ACCESS.md (routers, several Macs),
                                     BENCHMARKING.md (how to measure this honestly)
experiments/01-kubelet-cri-surface/  fake CRI runtime + harness
experiments/02-node-registration/    the Mac as a node, against the real API
experiments/03-vm-ceiling/           how many VMs macOS runs, and how fast
experiments/04-pod-networking/       routable per-pod addressing, host and pod to pod
experiments/05-real-pods/            the whole stack, with real VMs per pod
experiments/06-kube-proxy-on-macos/  kube-proxy's rule generation, rendered on darwin
experiments/07-vmnet-leak/           what a refused vmnet subnet actually means
experiments/08-vsock-socket-relay/   a host socket, inside a pod, over vsock
experiments/12-gpu-contention/       what shares this Mac's silicon and what does not
experiments/13-shared-kernel-cost/   what a kernel per pod costs
experiments/17-node-vm/              a Linux node VM joining, in six and a half seconds
experiments/18-node-image/           the node image, and ferry-node that boots it
experiments/19-machine-crd/          a node made by applying a resource
experiments/20-pod-network/          pods on two machines reaching each other
experiments/21-density-vs-kind-minikube/  against kind and minikube, on one Mac
experiments/22-vmnet-lifecycle/      why a vmnet subnet stays reserved
experiments/24-benchmark-harness/    the repeatable battery, and what it found
experiments/25-build-without-docker/ ferry image build against docker and kind load
experiments/27-edge-policy-sctp/     policy at the edge, low ports without root, SCTP
experiments/30-volumes-and-logs/     memory emptyDirs, late subPaths, logs --previous
experiments/31-restart-in-place/     a container restarting inside its running pod
experiments/32-pod-memory-footprint/ where an idle pod VM's memory goes
experiments/                         and the rest, each with its FINDINGS.md
ferry-cri/                           the CRI runtime: one VM per pod
ferry-cni/                           real CNI plugins, run on the Mac and in the pod
ferry-machined/                      mode 2: Machine objects into node VMs, and the CRD
ferry-karpenter/                     mode 2: Karpenter, with ferry as its cloud provider
node-image/ (built)                  mode 2's node image, as an OCI layout
ferry-streamer/                      SPDY streaming for exec, attach and port-forward
ferry-proxyd/ (in patches/)          kube-proxy's rule generation, built for darwin
guest/                               nft, bundled with its loader for pods
ferry-proxy/                         NodePort and LoadBalancer on the Mac; ClusterIPs as a fallback
ferry-netpol/                        NetworkPolicy, compiled into each pod's nftables
ferry-storage/                       the PersistentVolume provisioner
ferry-registry/                      loaded and built images, served to every other node
ferry-handover/                      holds the API server's port while it is replaced
nodeauth/                            how one ferry process knows another is a node
ferry-gpud/                          the Mac's GPU, offered to pods over a socket
kernel/                              guest kernel with NAT support
assets/                              the logo
bin/versions/<vX.Y.Z>/               kubelet, control plane and etcd per version
bin/                                 build output, symlinked to a version (gitignored)
```

## Building from source

This is only needed to change ferry. Everything below is a *build* dependency.
A Mac running a cluster needs none of it.

```sh
git clone https://github.com/imaustink/ferry && cd ferry
./ferry doctor    # check this machine can build ferry
./ferry build     # kubelet, runtime, guest kernel
./ferry up
```

- Go 1.26+. `ferry-karpenter`'s module asks for 1.26.6.
- `buildctl` (`brew install buildkit`) for `ferry kernel` and `ferry node-image`
  -- both build themselves with `ferry image build`, against a running
  cluster, so run `./ferry up` before either. The guest kernel and mode 2's
  node image are still the slow builds, and the reason a release is packaged
  on a Mac rather than in CI.
- **Swift 6.2+, and 6.4 is what ferry is built with.** Use the same toolchain on
  every Mac in a cluster. Binaries are copied between machines, and two
  toolchains produce two builds that are only probably the same. A release
  avoids this. Every Mac installing it gets the same binaries, and the
  toolchain that made them is recorded in its `VERSION`.

  The OS upgrade does not bring the toolchain with it, and the version Apple
  offers moves, so ask before installing:
  ```sh
  softwareupdate --list | grep "Command Line Tools"
  sudo rm -rf /Library/Developer/CommandLineTools          # see below
  sudo softwareupdate --install "Command Line Tools for Xcode <version>"
  ```

  **Remove the old one first.** Both `softwareupdate --install` and
  `xcode-select --install` lay a version down beside whatever is already there,
  and the result reports a healthy version number while being unable to build
  anything. It can be a 6.3 driver reading 6.4 module interfaces, or a
  `swift-package` that dies in dyld before it reads a manifest. `ferry doctor`
  checks for this by running SwiftPM rather than by asking it its version.

To test a change, `./tests/run.sh` runs everything that needs no cluster: the
shell suites, then Go and Swift unit tests. `tests/e2e/` holds the tests that
bring one up. [tests/README.md](tests/README.md) says what each covers and
needs.

Most of this was developed on macOS 15. What actually needs 26 is routable
per-pod addressing (`VZVmnetNetworkDeviceAttachment`) and the toolchain Apple's
Containerization framework requires to build.

### Cutting a release

From the **main checkout** — never a git worktree, which has none of the kernel,
node image, nft or CNI artifacts a release carries — one command does it all:

```sh
./release/cut.sh --version v0.15.0 --publish   # omit --publish for a draft
./release/cut.sh --bump minor                  # or let it pick the next version
```

`cut.sh` refuses to run anywhere but a clean `main` that is up to date with
origin, rebuilds the binaries with `ferry build` so they match the tag it is
about to create, then drives `release/build.sh` and `release/publish.sh` in the
right order (package, then tag, then publish, so a failed build leaves no
dangling tag). It is the one-command answer to a process that used to be a
handful of easy-to-get-wrong steps.

The kernel and node image are the exception: `cut.sh` rebuilds binaries but not
those, because they need a running cluster to make. The first time, or whenever
they change, build them once:

```sh
./ferry build && ./ferry up    # kubelet, runtime, guest kernel, then a cluster
./ferry kernel && ./ferry restart   # new kernel, then the restart that boots it
./ferry node-image             # the node image the tarball carries
```

`release/build.sh` packages the runtime subset of the checkout and refuses to
ship one that is missing a piece. That includes mode 2's node image, unless it
is told `--without-node-image`, which the release then records.
`release/publish.sh` refuses a dirty tree, or a tarball built from a commit
other than the tag's — the checks `cut.sh` leans on.

With `--publish`, `cut.sh` then points the Homebrew tap
([imaustink/homebrew-ferry](https://github.com/imaustink/homebrew-ferry)) at
the release. For a draft, run that step once the draft is live:

```sh
./release/tap.sh v0.15.0
```

`install.sh` itself is served from GitHub Pages, republished from `main`
whenever it changes, so the installer people run is the one in this repository.
The one-time DNS and Pages setup is in [docs/INSTALL.md](docs/INSTALL.md).
