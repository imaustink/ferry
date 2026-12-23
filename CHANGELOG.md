# Changelog

What changed for someone using ferry, newest first. Releases before v1.0.0 are
described in their [GitHub release notes](https://github.com/imaustink/ferry/releases).
From v1.0.0, what may and may not change between releases is in
[docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).

## Unreleased

### Added

- **`ferry image ls`, `ferry image rm` and `ferry image prune`.** Nothing used
  to show what the image store held or take anything out of it, and the
  kubelet collects images only at 85% disk. One cluster held 85 images behind 3
  running containers, 29 GiB unpacked. `ls` lists every node's store with each image's
  size, unpacked disk and the pods using it. `rm` untags a name or removes an
  image, from every node on this Mac and from `ferry-registry`. `prune` gives
  back disk no image needs, and `-a` removes every image nothing in the cluster
  references. Both check with the API server first, so an image that a pod on a
  machine uses is kept.
- **Machines' images are listed and removed too.** `ferry image ls` adds what
  each machine's kubelet reports, and `rm` and `prune` reach into the machines'
  containerd, from a short-lived pod on each machine that runs its own `ctr`.
  Machines now hold most images, and nothing could remove them short of
  deleting the machine.
- **`ferry image tag`, `ferry image save` and `ferry image pull`.** `tag` names
  an image again on every node and in `ferry-registry`; `save -o x.tar` writes
  an OCI archive for `ferry image load`, `docker load` or `skopeo`; `pull`
  fetches onto every node before a pod asks.
- **`ferry image cache`** shows the builder's cache, and `cache prune [-a]`
  clears it. Before, only `ferry image build --stop`, which also removes the
  builder, could.
- **`ferry system df` and `ferry system prune`.** One cluster's disk was 43 GB
  of registry, 41 of unpacked images, 16 of pod data and 10 of machine disks,
  and only the images had a command. `df` shows each, with what pruning would
  free. `prune` clears what needs no decision, and `-a` also every image the
  cluster does not reference and all build cache.
- **`ferry profile prune`** removes the profiles with no cluster left in them:
  purged, never started, or registered with nothing on disk. Their numbers go
  back to the register, which runs out in the fifties.

### Changed

- **A new cluster runs pods on machines by default.** With no config file, or
  any `ferry init` purpose, a cluster now has machines on (wherever the release
  carries a node image) and `defaultRuntime: ferry-shared`. So a pod that names
  no RuntimeClass is a container on a Linux node VM that Karpenter makes to fit
  it, at about 14 MiB a pod rather than 133. `runtimeClassName: ferry-vm` still
  gives a pod a VM of its own, and the image builder and the registry addon
  still ask for one. The first pod waits while its machine is made. Before, a
  cluster with no config had machines off and `defaultRuntime: none`, and
  `dev` and `node` chose `ferry-vm`. If machines, or Karpenter, fail to start,
  `ferry up` says so and takes the Mac's taint off for that run, so those pods
  run on the Mac rather than staying Pending; the config file is not changed,
  and the next `ferry up` tries machines again.
- **An existing cluster keeps what it had.** A cluster that has etcd data, and
  no `machines` or `defaultRuntime` in its config file, gets the old values
  written there the first time this ferry runs: machines off (on, if it had
  turned them on) and `none`. `ferry config` shows them, and
  `ferry machines enable` with `ferry config set defaultRuntime ferry-shared`
  moves it to the new default. A `defaultRuntime` that is not a runtime counts
  as missing, since it meant `none` before. `ferry down --purge` takes back
  what ferry wrote for the old cluster, so the next `ferry up` is a new
  cluster; what you wrote in the file yourself stays.
- **Breaks a COMPATIBILITY.md promise:** `FERRY_DEFAULT_RUNTIME`'s documented
  default changes from `none` to `ferry-shared` when neither it nor the config
  file says. docs/COMPATIBILITY.md promises a documented variable keeps its
  default until a major release; an existing cluster is unaffected, because
  its old `none` is written into its config file the first time this ferry runs.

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

- **Image blobs are collected.** ferry-cri never ran its image store's blob
  garbage collection, so every image the kubelet removed and every rebuild of a
  tag left its layers in `content/` (4.8 GiB of 12.3 on one cluster).
  It now sweeps a minute after an image is removed or replaced, and once after
  startup for what older versions left. A sweep waits for pulls and loads in
  progress, since an import reuses blobs already in the store.

- **`ferry image build` no longer leaves the image in `$TMPDIR`.** Each build
  that loaded its image left a `ferry-build.*` directory holding the image
  tarball, because the load replaced the build's clean-up with its own. They
  are never removed, so on a Mac that builds often they add up: 61 GB on one.
  Run with bash 4 or later, which is what `#!/usr/bin/env bash` finds once
  Homebrew's bash is installed; macOS's own bash 3.2 did not leak. A build or
  load stopped with Ctrl-C, or killed, now removes its staging directory too,
  under any bash. To clear the ones already there:
  `rm -rf "${TMPDIR:-/tmp}"/ferry-build.*` while no build is running.

- **Pods on shared nodes reach pods on other nodes from their own address.**
  A machine's bridge masqueraded everything outside its own `/24`, so a
  connection to a pod on another node arrived from the node's address.
  NetworkPolicy `ipBlock`s and any server that checks which pod is calling saw
  the wrong peer once the two pods were on different nodes. Traffic leaving the
  cluster is still masqueraded. Machines pick this up from a rebuilt node image.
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
