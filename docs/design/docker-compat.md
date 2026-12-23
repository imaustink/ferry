# Design: a Docker-compatible engine on ferry

Status: proposed. Nothing here is built yet.

## Problem

People who move to ferry for Kubernetes still run Docker Desktop, Colima or
OrbStack beside it. They do this for everything that is not a Kubernetes
manifest: `docker run` to try an image, `docker compose up` for a project's
local stack, testcontainers in a test suite, a devcontainer in an editor. Those
tools are often the only reason a second VM and a second image store are on the
Mac, and the reason ferry is not a Docker replacement.

ferry already has most of what a container engine needs:

- an isolated VM per container that boots in about 0.3 s;
- an image store, with load, build, list, remove and prune;
- buildkit running in a pod;
- host directories shared over virtiofs;
- pod IPs the Mac can reach directly, and LoadBalancer Services on `localhost`;
- exec, attach, logs and port forwarding.

What it lacks is the interface those tools speak.

## Goal

A person with only the Docker CLI installed (`brew install docker
docker-compose docker-buildx`, no Docker Desktop) runs:

```sh
docker context use ferry          # or: alias docker='ferry docker'
docker run --rm -it alpine sh
docker compose up
```

against ferry, and the containers are ferry pods. Testcontainers, devcontainers
and IDE integrations work through `DOCKER_HOST` or the context, without knowing
ferry is there.

**Non-goals:**

- Byte-for-byte Docker semantics where they fight Kubernetes. For example, a
  container on a user-defined network that is unreachable from every other
  namespace in the cluster.
- Swarm, plugins, `docker checkpoint`.
- Running off this Mac. Like the rest of ferry, this is Apple silicon only.

## Decision 1: implement the Engine API, not the CLI

Compose v2, testcontainers (in every language), the devcontainer CLI, VS Code
and JetBrains all talk to `dockerd`'s HTTP API over a Unix socket. None of them
run the `docker` binary.

A `ferry docker` that reimplemented the CLI's commands would never serve them.
It would also sign ferry up for reproducing the CLI's flag surface, which
nerdctl shows is years of work.

So ferry serves the Engine API (versioned, documented as OpenAPI by Moby) on
`$FERRY_RUN/docker.sock`, and the real CLI does the talking. `ferry docker`
becomes a pass-through:

```sh
ferry docker "$@"   ==   docker --host "unix://$FERRY_RUN/docker.sock" "$@"
```

That keeps `alias docker='ferry docker'` working, profile included
(`ferry -p demo docker ps`), and `ferry docker compose up` is real compose.

Prior art for the mapping: kubedock serves the Engine API by creating pods,
for testcontainers in CI clusters. Podman's compat API shows how much of the
API real clients use, which is far less than all of it.

## Decision 2: a separate binary in this repo

`ferry-dockerd`, in Go:

- Moby's API types are Go.
- Compose's own e2e suite is Go and can run against it.
- ferry already ships Go components (ferry-registry, ferry-streamer,
  ferry-karpenter).

It belongs in this repo, released with ferry, because it depends on interfaces
that are internal and change together:

- ferry-cri's exec socket operations (`loadimage`, `images`, `rmimage`,
  `pruneimages`);
- ferry-registry's store;
- the builder pod and its client certificates;
- the namespace and RuntimeClass names;
- the ports in `lib/ports.sh`.

A separate repo would need a stable, versioned contract between the two, and
none exists yet. Split it out if one emerges.

`ferry up` does not start it by default. `ferry docker enable` starts it with
the cluster from then on; `ferry docker disable` stops it. ferry-dockerd is
supervised the way ferry-registry is, and `ferry status` reports it.

## How Docker objects map onto ferry

All of a Docker context's objects live in one namespace, `ferry-docker`. Each
object carries labels that hold Docker's identity for it:

- `ferry.dev/docker-id`, the 64-hex ID clients expect;
- `ferry.dev/docker-name`;
- the compose labels unchanged (`com.docker.compose.project`, `.service`, and
  the rest).

The API server is the database. ferry-dockerd keeps nothing it cannot rebuild by
listing that namespace, so a restart loses nothing.

| Docker | ferry |
|:--|:--|
| container | a Pod, `restartPolicy: Never`, `runtimeClassName: ferry-vm` by default, one container |
| `--restart unless-stopped` / `always` | the same Pod with `restartPolicy: Always`; `docker stop` deletes it |
| image | ferry-cri's store, through the exec socket ops `ferry image` uses; `imagePullPolicy: IfNotPresent` |
| `docker pull` | CRI `PullImage` on node 0, which ferry-registry then serves to every other node |
| `docker build` | buildkit, through `docker buildx --driver remote` aimed at the builder pod (see below) |
| `-v /host/path:/c` | a `hostPath` volume; the path must be under `hostPathRoots` |
| named volume | a PVC in the `ferry-local` class, named after the volume |
| `--tmpfs` | a memory emptyDir |
| `-p 8080:80` | a LoadBalancer Service on port 8080, served on `localhost` and the LAN as today |
| `-p 127.0.0.1:8080:80` | the same Service, restricted to loopback (needs a ferry-proxy option, see Open questions) |
| `--network <user-defined>` | a label; membership enforced by a NetworkPolicy per network; aliases are headless Services |
| default bridge network | the namespace's default: every container reaches every other |
| container name and aliases DNS | a headless Service per name and alias, so `db` resolves inside the network |
| `docker logs` | the kubelet's container log, read through the API server |
| `exec`, `attach`, `-it` | the API server's exec and attach, which ferry-streamer already serves |
| `docker cp` | `tar` through exec, as `kubectl cp` does |
| `docker stats` | the CRI stats ferry-cri already answers, through the summary API |
| `docker events` | a watch on the namespace's Pods, translated into Docker's event types |
| `HEALTHCHECK` / `--health-cmd` | an exec readiness probe; Docker's health state is read back from its status |
| `--cpus`, `--memory` | resource limits, which size the pod's VM |
| `--privileged`, `--cap-add` | the securityContext; still contained, because the pod has its own kernel |
| `--platform linux/amd64` | refused for now: ferry pods do not run amd64. Builds are the exception, through buildkit's emulation |

### Where it does not map cleanly

- **Stopped containers.** Docker keeps a stopped container, filesystem and
  all, so it can be started again and `docker cp` can still read it. A Pod that
  has exited cannot be restarted. ferry-dockerd keeps the exited Pod as the
  record, and `docker start` makes a new Pod with the same spec and name. The
  writable layer is lost unless ferry-cri can keep a pod's scratch disk and
  attach it to its successor. That is a ferry-cri change, and worth having:
  without it, `docker start` of a container someone has customised loses their
  changes. Phase 2.
- **`docker commit`** needs that same scratch disk, exported as a layer. Phase 3,
  if at all.
- **Container IDs must exist before the Pod does.** `docker create` returns an
  ID, and clients then call `start`, `attach` and `wait` in sequence, often
  attaching before starting. `create` stores the Pod spec in a ConfigMap, not
  as a Pod. `start` creates the Pod, and `attach` waits for the container.
- **Port publishing is per container in Docker, per Service here.** One
  Service per published container. A port another program already holds
  surfaces as Docker's "port is already allocated", not as a Service condition
  the user never sees.
- **Bind mounts outside `hostPathRoots` are refused** by ferry-cri, by design
  (docs/GAPS.md). Docker users expect `-v $PWD:/src` to work anywhere under
  their home directory. See Open questions.
- **File ownership on bind mounts.** virtiofs serves files as the Mac user, so
  a container running as root sees files it owns, and `chown` does not stick.
  That is the same as Docker Desktop's VirtioFS, so most projects already cope.
- **Startup cost.** Each container is a VM. At ~0.3 s and ~133 MiB a pod it is
  competitive for compose stacks of ordinary size. A stack of 40 small services
  should use `ferry-shared` as its RuntimeClass, settable per context and per
  compose service through a label.

## Builds

The Engine API's `POST /build` with a session upgrade is how the classic
builder and BuildKit-in-dockerd work. Reimplementing it means proxying buildkit's
gRPC session over a hijacked HTTP connection.

Instead, `ferry docker enable` creates a buildx builder:

```sh
docker buildx create --name ferry --driver remote \
  --driver-opt cacert=…,cert=…,key=… tcp://<builder pod IP>:1234
docker buildx use ferry
```

It uses the certificates `ferry image build` already issues, and points at the
builder pod `ferry image build` already runs. `docker build` and
`docker compose build` then go to ferry's buildkit with no shim in between.

The output still has to reach the image store. buildx's remote driver can
`--load` only into a Docker daemon, so ferry-dockerd answers the image-load
endpoint (`POST /images/load`), which is all `--load` uses. The tar is handed
to ferry-cri as `ferry image load` does.

The builder pod's IP changes when it restarts. `ferry docker enable` points
buildx at a stable address instead, by one of:

- a Service in front of the builder;
- a loopback port on the Mac that ferry-dockerd forwards.

## Phases

1. **`docker run` and testcontainers.** Endpoints for:
   - ping, version, info;
   - images: list, inspect, pull, remove, load, tag;
   - containers: create, start, wait, logs, attach, exec, inspect, list, stop,
     kill, remove;
   - port publishing and bind mounts.

   That is enough for testcontainers' own test suites, the clearest external
   bar. Measure against those suites.
2. **Compose.** Networks (create, connect, inspect, remove), named volumes,
   events, health checks, `depends_on` conditions, restart policies, and the
   buildx builder. Measure against compose's e2e suite and a few real projects'
   compose files. Also restarting a stopped container with its filesystem,
   which needs ferry-cri to keep scratch disks.
3. **The rest that people use:** `cp`, `stats`, `top`, `diff`, `export`, `save`,
   and `commit` if Phase 2's scratch-disk work makes it cheap.

Every phase ends with a `docs/COMPATIBILITY.md` table of what Docker features
work, and what fails with an error that names the gap.

## Alternative considered: dockerd in a pod

Run the real `dockerd` in a privileged `ferry-vm` pod and forward its socket to
the Mac, as Colima does with a Lima VM. It is days of work, not weeks, and
compatible by construction.

It is not the plan because:

- it is a second runtime and a second image store;
- its containers are invisible to Kubernetes, so `ferry image ls` and
  `kubectl` cannot see them;
- an image built in it has to be exported to reach a pod;
- it contradicts "no Docker" at the point people would notice.

It stays available as an escape hatch: an addon, `ferry addons enable dockerd`,
for whatever the engine does not support yet.

## Open questions

- **Which host paths to offer by default.** Docker users expect bind mounts
  anywhere under `$HOME`. `ferry docker enable` could add `$HOME` to
  `hostPathRoots`, with a warning. This widens what *every* pod on the
  cluster can mount, not just Docker's. The alternative is a `hostPathRoots`
  scoped to the `ferry-docker` namespace, which ferry-cri's HostPathPolicy
  could support with a namespace field.
- **Loopback-only ports.** `-p 127.0.0.1:…` needs ferry-proxy to serve a
  LoadBalancer on loopback only. That could be an annotation on the Service.
- **One namespace or one per compose project.** One namespace is simpler and
  matches Docker's single daemon. Per-project namespaces make compose's
  networks real boundaries and `compose down` a namespace delete. Start with
  one, and keep the code from assuming it.
- **Machines.** Should Docker containers default to `ferry-vm` on the Mac, or to
  the cluster's default runtime, which is now ferry-shared on machines?
  ferry-vm boots fastest and needs no machine. ferry-shared is denser.
  Default to ferry-vm, with a per-context setting.
