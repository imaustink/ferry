# Changelog

What changed for someone using ferry, newest first. Releases before v1.0.0 are
described in their [GitHub release notes](https://github.com/imaustink/ferry/releases).
From v1.0.0, what may and may not change between releases is in
[docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).

## Unreleased

### Added

- **Build images with no cluster up.** `ferry image build` used to say "ferry
  is not up". It now starts the builder VM on its own, without Kubernetes:
  about a second to start once buildkit is cached. An image built for the
  cluster loads at the next `ferry up`; `--export` and `--no-load` need no
  cluster at all. That builder stops itself after 30 idle minutes
  (`FERRY_BUILDER_IDLE_MINUTES`) and keeps its layer cache on disk, so the
  next one starts warm; `--stop` ends it now and `--prune` deletes the cache.
- **Disk size for machines.** `ferry config set machineDiskGi 40` gives each
  machine Karpenter makes a 40 GiB disk for its images, containers and pod
  storage; a hand-written Machine asks with `spec.disk: 40Gi`. The disk is
  sparse, so it costs the Mac only what the node writes. Machines now
  advertise `ephemeral-storage` to Karpenter, so a pod that requests it gets
  a machine instead of staying Pending. `spec.disk` used to have to match the
  node image's size exactly and could not change anything.
- **Experimental: join a k3s cluster.** `ferry join --k3s --server <host>:6443
  --token <node-token>` runs k3s's own agent, built for macOS, with ferry's
  kubelet and one VM per pod. Pod networking on k3s's flannel, Services,
  NodePort, `logs`/`exec`/`port-forward`, the GPU and `ferry image build`
  work as they do on a ferry cluster. Claims and NetworkPolicy need a grant
  from the cluster's admin, which `ferry k3s grant` prints. A release
  carries an agent per k3s minor (v1.34 to v1.37), each a separate download,
  and `join` switches to the server's minor before the node registers. See
  [docs/K3S.md](docs/K3S.md).

### Security

- **A pod can no longer mount any directory on the Mac.** Every mount reaches
  the pod's VM as a virtiofs share served as the Mac's user, and nothing checked
  where it came from, so `hostPath: {path: /Users/<you>}` in any namespace could
  write `~/.zshrc` or a LaunchAgent: code as you at your next shell or login.
  On a cluster other Macs have joined, that was anyone who may create a pod, on
  every Mac. A mount is now allowed only from the pod's own volumes (tokens,
  ConfigMaps, Secrets, emptyDir), a PersistentVolumeClaim of the pod's own
  namespace, or a directory you offer:
  `ferry config set hostPathRoots ~/src:/Volumes/data` (or
  `FERRY_HOST_PATH_ROOTS`), then `ferry restart`. Anything else fails to start
  with `hostPath … is not offered by this Mac`. A pod that used a hostPath on
  purpose needs its directory offered. A directory that holds ferry's own
  state (`~`, `/tmp`) cannot be offered. Not yet covered: the kubelet still
  creates a `DirectoryOrCreate` or `FileOrCreate` hostPath on the Mac before
  the mount is refused ([docs/GAPS.md](docs/GAPS.md)).

### Fixed

- **A Homebrew install is the default cluster.** Homebrew's prefix is itself a
  git repository, and ferry took its install directory for a worktree. That made
  every Homebrew install a profile named `libexec`, with its own ports, state
  directory (`~/.ferry-libexec`) and kubectl context (`ferry-libexec`), instead
  of `default` like an installer-script install. A new Homebrew install is now
  `default`. An existing `libexec` cluster keeps its name, so upgrading does not
  leave it behind. To move it to `default`, which starts an empty cluster, run
  `ferry down`, then `ferry profile rm libexec`, then `ferry up`.

## v1.1.0

Kubernetes v1.37.0, control plane v1.37.0, etcd v3.6.5.

### Added

- **`ferry image build --platform` builds multi-platform images.** Give it
  platforms the way `docker buildx` takes them, for example
  `--platform linux/amd64,linux/arm64`, to get one image index with a manifest
  for each. Architectures other than arm64 build under emulation in the builder,
  with nothing extra to install. The cluster loads the `linux/arm64` manifest,
  and `--export` writes the whole index. A list without `linux/arm64` needs
  `--no-load`. `--platform darwin/arm64` is the same as `--os darwin`.

### Fixed

- **`ferry up --help` prints help instead of starting the cluster.** `ferry up`
  ignored any flag it did not know, so `--help`, `-h` and a misspelt flag such
  as `--kubernetes-verison` brought the cluster up with the defaults. It now
  refuses an unknown flag with exit 2. `ferry upgrade nodes` had the same
  problem and would have run the upgrade; it is fixed the same way. Every
  command now answers `--help` or `-h` with its usage and does nothing else.
- **`ferry up --durability` with no value is refused** instead of hanging.

## v1.0.1

Kubernetes v1.37.0, control plane v1.37.0, etcd v3.6.5.

### Fixed

- **Machines keep to the Mac's clock after it sleeps.** A machine (mode 2 node)
  that was up across a sleep fell behind by however long the Mac slept and
  stayed there, so its pods disagreed with the Mac about the time: signed
  webhooks were refused as stale and expired tokens were accepted. Its init now
  asks ferry-node for the Mac's time over vsock every 5 seconds and steps the
  clock when it is 2 or more seconds out. A machine that is already running
  gets this when it is recreated.
- **`ferry down --purge` reliably removes the cluster's kubeconfig context.** It
  sometimes left the context behind.

## v1.0.0

Kubernetes v1.37.0, control plane v1.37.0, etcd v3.6.5.

### Changed

- **`kubectl` works as soon as `ferry up` returns.** `ferry up` merges its
  credentials into `~/.kube/config` (or the first file in `$KUBECONFIG`), the
  way `kind create cluster` does. It switches the current context only when
  that loses nothing: there is none, it no longer exists, or it is another
  ferry cluster's. Otherwise it prints the `use-context` line. Opt out with
  `ferry config set mergeKubeconfig false` or `FERRY_MERGE_KUBECONFIG=0`.
- **The installer no longer registers the login agent by default.** Nothing
  starts at login unless you ask: `FERRY_SERVICE=1` on the installer, or
  `ferry service install` later. A Mac that joins a cluster still gets one,
  and an upgrade keeps one that is already registered.
- **`ferry down --purge` removes the cluster's kubeconfig context**, as
  `kind delete cluster` does.
- **An upgrade says when the running cluster still needs a restart.** Running
  the installer under a cluster that is up leaves it on the old release until
  it restarts. `ferry up` and `ferry status` now name the release it is still on,
  and say to run `ferry down && ferry up`. The first upgrade from v0.16.0 or
  earlier says "an earlier ferry", because those releases kept no record.
- Output has no colour codes when it is not going to a terminal, or under
  `NO_COLOR`.

### Added

- **`ferry -p <name>`** (or `--profile`) runs any command against a named
  cluster, so an installed ferry can run several: `ferry -p demo up`.
  **`ferry profile ls`** lists every cluster on the Mac and which are running.
- **`ferry up --kubernetes-version v1.35`** creates a cluster at another
  Kubernetes, like kind's `--image` and minikube's `--kubernetes-version`. A
  release offers v1.34, v1.35, v1.36 and v1.37. It carries the default in its
  tarball and downloads the others, checksummed, the first time a cluster asks.
  `ferry version` lists them. A cluster keeps its version across restarts and
  ferry upgrades.
- **`ferry profile rm <name>`** deletes a stopped cluster and frees its number.
- **`ferry completion zsh|bash|fish`**.
- **`ferry logs --bundle`** collects every component log, ferry's own reports
  and the cluster's state into one tarball for a bug report. `ferry logs` on
  its own lists the components.
- **Homebrew**: `brew install imaustink/ferry/ferry`.
- `ferry up` and `ferry status` say when a newer release is out, at most once
  a day and only on a terminal. `FERRY_NO_UPDATE_CHECK=1` turns it off.
- MIT license.

### Fixed

- `ferry completion fish` exited 1.
