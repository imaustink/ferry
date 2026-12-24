#!/usr/bin/env bash
# Tests for the parts of the CLI that act on this Mac's files rather than on a
# cluster: what it writes into someone's kubeconfig, what it tells the kubelet,
# and what it reports about itself.
#
# Each of these was found by someone running a real workload on ferry, and each
# was invisible from inside a cluster that was working: two profiles quietly
# sharing one API server through a kubeconfig, a kubelet deleting every loaded
# image because the Mac's disk was full of photos, a version string describing
# a cluster that no longer existed.
#
#   ./tests/cli-test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }
is() { # description actual expected
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; echo "      got:  '$2'"; echo "      want: '$3'"; fi
}
contains() { # description haystack needle
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1"; echo "      '$2' does not contain '$3'" ;; esac
}
lacks() { # description haystack needle
  case "$2" in *"$3"*) bad "$1"; echo "      '$2' contains '$3'" ;; *) ok "$1" ;; esac
}

sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT

# --- image garbage collection ------------------------------------------------

printf '\033[1m%s\033[0m\n' "the kubelet does not garbage-collect images off a full Mac"
# imagefs is the Mac's data volume, so a percentage threshold measures the
# user's photos. Both kubelet configs -- the server's and a joined worker's --
# have to carry it; the report that found this had fixed only one heredoc and
# would have kept losing images on every worker.
is "both kubelet configs set the high threshold" \
  "$(grep -c '^imageGCHighThresholdPercent: 100$' "$repo/ferry")" 2
is "and the low one" \
  "$(grep -c '^imageGCLowThresholdPercent: 99$' "$repo/ferry")" 2
echo

# --- kubeconfig --merge ------------------------------------------------------

printf '\033[1m%s\033[0m\n' "kubeconfig --merge keeps two profiles apart"
if ! command -v kubectl >/dev/null 2>&1; then
  echo "  (skipped: kubectl is not installed)"
else
  # Two admin.confs shaped exactly as control-plane/up.sh writes them: the same
  # cluster, context and user names, different ports and certificates.
  admin_conf() { # dir port tag
    mkdir -p "$1/pki"
    echo "ca-$3" > "$1/pki/ca.crt"; echo "cert-$3" > "$1/pki/admin.crt"; echo "key-$3" > "$1/pki/admin.key"
    cat > "$1/admin.conf" <<YAML
apiVersion: v1
kind: Config
clusters:
- name: ferry
  cluster: {server: "https://127.0.0.1:$2", certificate-authority: $1/pki/ca.crt}
contexts:
- name: ferry
  context: {cluster: ferry, user: admin}
current-context: ferry
users:
- name: admin
  user: {client-certificate: $1/pki/admin.crt, client-key: $1/pki/admin.key}
YAML
  }
  admin_conf "$sandbox/.ferry" 6443 default
  admin_conf "$sandbox/.ferry-e2e" 18443 e2e
  mkdir -p "$sandbox/.kube"
  cat > "$sandbox/.kube/config" <<'YAML'
apiVersion: v1
kind: Config
clusters:
- name: mk
  cluster: {server: "https://192.0.2.1:8443"}
contexts:
- name: minikube
  context: {cluster: mk, user: mk}
current-context: minikube
users:
- name: mk
  user: {token: x}
YAML
  merge() { HOME="$sandbox" FERRY_PROFILE="$1" KUBECONFIG="" "$repo/ferry" kubeconfig --merge >/dev/null 2>&1; }
  field() { KUBECONFIG="$sandbox/.kube/config" kubectl config view --raw --minify --context="$1" -o jsonpath="{$2}"; }

  merge default; merge e2e
  is "the first profile's context still reaches its own API server" \
    "$(field ferry .clusters[0].cluster.server)" "https://127.0.0.1:6443"
  is "and the second profile's reaches its own" \
    "$(field ferry-e2e .clusters[0].cluster.server)" "https://127.0.0.1:18443"
  is "with its own certificate" \
    "$(field ferry-e2e '.users[0].user.client-key-data' | base64 -d)" "key-e2e"
  is "and the context that was selected is still selected" \
    "$(KUBECONFIG="$sandbox/.kube/config" kubectl config current-context)" "minikube"
  is "and nothing else in there was touched" \
    "$(field minikube .clusters[0].cluster.server)" "https://192.0.2.1:8443"

  # A profile recreated since the last merge has new certificates, and the old
  # ones already in the kubeconfig must not win.
  echo "key-e2e-recreated" > "$sandbox/.ferry-e2e/pki/admin.key"
  merge e2e
  is "merging again after a recreate takes the new certificate" \
    "$(field ferry-e2e '.users[0].user.client-key-data' | base64 -d)" "key-e2e-recreated"
  is "without leaving a second copy of the context" \
    "$(KUBECONFIG="$sandbox/.kube/config" kubectl config get-contexts -o name | grep -c '^ferry-e2e$')" 1
  echo

  # What 'ferry up' does: merge, then switch only where nothing real is lost.
  printf '\033[1m%s\033[0m\n' "ferry up switches kubectl to ferry only when that is safe"
  use() { HOME="$sandbox" FERRY_PROFILE="$1" KUBECONFIG="" "$repo/ferry" kubeconfig --merge-and-use 2>&1; }
  current() { KUBECONFIG="$sandbox/.kube/config" kubectl config current-context 2>/dev/null; }
  backups() { find "$sandbox/.kube" -name 'config.before-ferry.*' | wc -l | tr -d ' '; }
  before="$(backups)"
  out="$(use default)"
  is "someone on another cluster stays on it" "$(current)" "minikube"
  contains "  and is told how to switch" "$out" "kubectl config use-context ferry"
  is "  and the file is not backed up again on every start" "$(backups)" "$before"
  KUBECONFIG="$sandbox/.kube/config" kubectl config unset current-context >/dev/null
  use default >/dev/null
  is "with no current context, ferry becomes it" "$(current)" "ferry"
  use e2e >/dev/null
  is "from one ferry profile, another ferry profile's up takes over" "$(current)" "ferry-e2e"
  KUBECONFIG="$sandbox/.kube/config" kubectl config set current-context gone >/dev/null
  use default >/dev/null
  is "a current context that no longer exists is replaced" "$(current)" "ferry"
  rm -rf "$sandbox/.kube"
  use default >/dev/null
  is "with no kubeconfig at all, one is made and used" "$(current)" "ferry"
  use e2e >/dev/null; use default >/dev/null

  # The person's KUBECONFIG is where the merge goes -- including from inside
  # 'ferry up', which exports KUBECONFIG=admin.conf long before it merges. Read
  # at that point, the merge went to ~/.kube/config whatever the person had set.
  other="$sandbox/other-kubeconfig"
  HOME="$sandbox" FERRY_PROFILE=default KUBECONFIG="$other" "$repo/ferry" kubeconfig --merge-and-use >/dev/null 2>&1
  is "a KUBECONFIG the person set is the file merged into" \
    "$(KUBECONFIG="$other" kubectl config current-context 2>/dev/null)" "ferry"
  for fn in cmd_kubeconfig kubeconfig_forget; do
    lacks "  $fn never takes the target from KUBECONFIG, which ferry itself overwrites" \
      "$(awk -v f="$fn() " 'index($0, f) == 1 {on=1} on {print} on && /^}/ {exit}' "$repo/ferry")" '${KUBECONFIG:-'
  done

  # 'ferry down --purge' takes the context back out, as 'kind delete cluster' does.
  forget="$(sed -n '/^kubeconfig_forget() {/,/^}/p' "$repo/ferry")"
  ( ok() { :; }; HOME="$sandbox"; FERRY_HOME="$sandbox/.ferry"; SUFFIX=""; KUBECONFIG=""
    eval "$forget"; kubeconfig_forget )
  contexts="$(KUBECONFIG="$sandbox/.kube/config" kubectl config get-contexts -o name | tr '\n' ' ')"
  lacks "--purge removes the purged profile's context" "$contexts" "ferry "
  contains "  and leaves the other profile's" "$contexts" "ferry-e2e"
  is "  and unsets current-context rather than choosing one" "$(current)" ""
  is "  and its cluster entry goes too" \
    "$(KUBECONFIG="$sandbox/.kube/config" kubectl config get-clusters | grep -cx ferry)" 0
fi
echo

# --- version -----------------------------------------------------------------

printf '\033[1m%s\033[0m\n' "ferry version describes what is installed"
# A release that carries v1.34.0 on a Mac whose data directory last ran v1.37.0.
release="$sandbox/release"
mkdir -p "$release/lib" "$release/bin"
cp "$repo/ferry" "$release/ferry"; cp "$repo"/lib/*.sh "$release/lib/"
printf 'ferry=v9.9.9\nkubernetes=v1.34.0\ncontrol-plane=v1.34.11\netcd=v3.6.5\n' > "$release/VERSION"
mkdir -p "$sandbox/.ferry"
printf 'kubernetes=v1.37.0\ncontrol-plane=v1.37.0\netcd=v3.6.5\n' > "$sandbox/.ferry/version"
out="$(HOME="$sandbox" FERRY_PROFILE=default FERRY_RUN="$sandbox/run" "$release/ferry" version 2>&1)"
contains "reports the release's Kubernetes" "$out" "kubernetes    v1.34.0"
contains "and its control plane" "$out" "control plane v1.34.11"
lacks "not the stale cluster's, as if it were installed" "$(echo "$out" | grep -v '^  cluster')" "v1.37.0"
contains "which is reported as what the stopped cluster last ran" "$out" "last started at kubernetes v1.37.0"
echo

printf '\033[1m%s\033[0m\n' "the runtime version the node reports is one the kubelet can parse"
# Anything that is not semver is shown as ferry://Unknown -- which is what the
# first attempt at this, "dev-<sha>", came out as.
semver='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
eval "$(sed -n '/^ferry_release_version()/,/^}/p; /^ferry_runtime_version()/,/^}/p' "$repo/ferry")"
v="$(here="$release" ferry_runtime_version)"
if [[ "${v#v}" =~ $semver ]]; then ok "a release: $v"; else bad "a release gives '$v'"; fi
v="$(here="$repo" ferry_runtime_version)"
if [[ "${v#v}" =~ $semver ]]; then ok "a checkout: $v"; else bad "a checkout gives '$v'"; fi
v="$(here="$sandbox" ferry_runtime_version)"
if [[ "${v#v}" =~ $semver ]]; then ok "neither: $v"; else bad "neither gives '$v'"; fi
echo

printf '\033[1m%s\033[0m\n' "an upgrade under a running cluster says to restart it"
# The installer moves ~/.ferry-dist/current under a cluster that is up, which
# keeps the old release's processes; 'ferry up' then said only "already up".
eval "$(sed -n '/^is_release()/p; /^ferry_note_started_by()/,/^}/p; /^ferry_started_by_other()/,/^}/p' "$repo/ferry")"
sb="$sandbox/started-by"
other="$(here="$release" FERRY_RUN="$sb" ferry_started_by_other)"
contains "a cluster with no record was started by an earlier release" "$other" "an earlier ferry"
here="$release" FERRY_RUN="$sb" ferry_note_started_by
if here="$release" FERRY_RUN="$sb" ferry_started_by_other >/dev/null; then bad "one this release started is flagged"
else ok "one this release started is not"; fi
echo v0.16.0 > "$sb/started-by"
contains "one an older release started is named" "$(here="$release" FERRY_RUN="$sb" ferry_started_by_other)" v0.16.0
if here="$repo" FERRY_RUN="$sb" ferry_started_by_other >/dev/null; then bad "a checkout is flagged"
else ok "a checkout, rebuilt all the time, is not"; fi
contains "ferry up records it" "$(sed -n '/^  ferry_note_started_by$/,/bold "ferry is up"/p' "$repo/ferry")" 'bold "ferry is up"'
echo

printf '\033[1m%s\033[0m\n' "a mode 2 pod's claim has somewhere to go"
# Each link in the chain is in a different process, and dropping any one of
# them puts the claim back to Pending with no event.
contains "ferry-node serve is handed the volumes directory" \
  "$(sed -n '/"\$here\/bin\/ferry-node" serve/,/ferry-node.log/p' "$repo/ferry")" '--volumes "$FERRY_HOME/volumes"'
contains "ferry-machined is told which Mac it labels machines with" \
  "$(sed -n '/"\$here\/bin\/ferry-machined"/,/ferry-machined.log/p' "$repo/ferry")" '--host-node "$NODE_NAME"'
contains "the Mac's own node carries the same label" \
  "$(sed -n '/^ensure_mode_label()/,/^}/p' "$repo/ferry")" 'ferry.dev/host=$NODE_NAME'
contains "the machine mounts the share before its kubelet starts" \
  "$(sed -n '/ferry.volumes/,/kubelet/p' "$repo/experiments/18-node-image/init.sh")" "mount -t virtiofs ferry-volumes"
echo

printf '\033[1m%s\033[0m\n' "pods reach pods on other nodes from their own address"
# The bridge plugin's ipMasq exempts only the bridge's /24, so a shared node
# rewrote the source of every connection to a pod on another node to its own
# address, and a server checking which pod called it saw the node instead.
masq="$(sed -n '/^ip_masq=true/,/^CNI$/p' "$repo/experiments/18-node-image/init.sh")"
contains "a shared node's masquerade skips the cluster CIDR" "$masq" '-d "$CLUSTER_CIDR" -j RETURN'
contains "  and is limited to its own pods" "$masq" '-s "$POD_CIDR" -j FERRY-POD-MASQ'
contains "  and the bridge plugin's own rule is off when it is there" "$masq" '"ipMasq": $ip_masq,'
lacks "  with no hardcoded ipMasq left behind" "$masq" '"ipMasq": true'
echo

printf '\033[1m%s\033[0m\n' "no environment prefix is cut off by a comment"
# `FOO=x \` followed by a comment line joins into `FOO=x # ...`: an ordinary
# shell assignment, and the command below runs without it. Nothing fails. It
# happened twice -- to karpenter's machine limits, and to FERRY_NODE_DISK_SYNC,
# which left relaxed clusters' machines on the full disk barrier.
cut_off="$(awk 'prev ~ /\\$/ && $0 ~ /^[[:space:]]*#/ {print NR": "$0} {prev=$0}' "$repo/ferry")"
if [ -z "$cut_off" ]; then ok "every continued line continues into code"
else bad "a continued line runs into a comment: $cut_off"; fi
echo

printf '\033[1m%s\033[0m\n' "a machine can pull what the Mac has loaded"
# ErrImageNeverPull on a machine for an image `ferry image load` said it
# loaded. Four processes each hold one link.
contains "ferry-node is told the registry's port" \
  "$(sed -n '/FERRY_NODE_DISK_SYNC=/,/"\$here\/bin\/ferry-node" serve/p' "$repo/ferry")" 'FERRY_NODE_REGISTRY_PORT='
contains "which reaches the guest's command line" \
  "$(cat "$repo/experiments/18-node-image/Sources/ferry-node/main.swift")" '"ferry.registry=\(port)"'
contains "the guest makes it a mirror for every registry" \
  "$(sed -n '/ferry.registry/,/starting containerd/p' "$repo/experiments/18-node-image/init.sh")" "/etc/containerd/certs.d/_default/hosts.toml"
contains "and containerd reads that directory" \
  "$(cat "$repo/experiments/18-node-image/files/containerd-config.toml")" "config_path = '/etc/containerd/certs.d'"
contains "loading an image also stores it for machines" \
  "$(sed -n '/^cmd_image_load()/,/^}/p' "$repo/ferry")" 'machine_registry_add "$layout"'
contains "and ferry build builds the registry" \
  "$(sed -n '/^ferry_build_step()/,/^}/p' "$repo/ferry")" 'ferry-registry '
contains "  in a step ferry build runs" "$(sed -n '/^cmd_build()/,/^}/p' "$repo/ferry")" 'ferry_build_steps ferry-cri go'
echo

printf '\033[1m%s\033[0m\n' "an image build leaves nothing in \$TMPDIR"
# Every 'ferry image build' that loaded its image left a ferry-build.* directory
# holding the image tarball: cmd_image_load's RETURN trap replaced the build's,
# since bash keeps one for the whole shell. 61 GB of them on one Mac.
uncleared="$(grep -n 'trap .* RETURN' "$repo/ferry" | grep -v 'trap - RETURN EXIT' || true)"
if [ -z "$uncleared" ]; then ok "every RETURN trap clears itself, and the EXIT trap beside it"
else bad "a RETURN trap outlives its function: $uncleared"; fi
# A RETURN trap does not run when ferry is interrupted mid-build; an EXIT trap
# does, so each staging directory has one of those too.
is "  and each staging directory is removed on exit as well" \
  "$(grep -c "trap \"rm -rf '\$staging'\" EXIT" "$repo/ferry")" \
  "$(grep -c 'trap .* RETURN' "$repo/ferry")"
contains "a build loads its image in a subshell" \
  "$(sed -n '/^cmd_image_build()/,/^}/p' "$repo/ferry")" '( trap '"'exit 143'"' TERM; cmd_image_load "$layout" )'
# ferry's own cmd_image_build and cmd_image_load, run for real: everything they
# call outside themselves is stubbed, and TMPDIR is a directory of our own, so
# whatever they leave behind is there to see.
build_harness="$sandbox/build-harness.sh"
cat > "$build_harness" <<'HARNESS'
# usage: build-harness.sh FERRY CONTEXT LAYOUT; TMPDIR is where staging goes,
# STOP_IN=build|load holds the build there until it is signalled, and
# $STARTED is touched once it is.
eval "$(sed -n '/^cmd_image_build()/,/^}/p; /^cmd_image_load()/,/^}/p' "$1")"
layout_src="$3"
ok() { :; }; bold() { :; }; warn() { :; }; bad() { echo "bad: $*" >&2; }
ferry_builder_up() { :; }; ferry_builder_ip() { echo 127.0.0.1; }; ferry_buildctl_tls() { :; }
load_into_added_nodes() { :; }; machine_registry_add() { :; }
machine_registry_enabled() { return 1; }; running() { return 1; }
buildctl() {
  local a dest=""
  for a in "$@"; do case "$a" in *dest=*) dest="${a##*dest=}" ;; esac; done
  if [ "${STOP_IN:-}" = build ]; then : > "$STARTED"; sleep 30; fi
  tar -cf "$dest" -C "$layout_src" .
}
nc() {
  cat >/dev/null
  if [ "${STOP_IN:-}" = load ]; then : > "$STARTED"; sleep 30; fi
  echo '{"images":["demo:dev"]}'
}
cmd_image_build -t demo:dev "$2"
HARNESS
build_ctx="$sandbox/build-ctx"; build_layout="$sandbox/build-layout"
mkdir -p "$build_ctx" "$build_layout"
echo 'FROM scratch' > "$build_ctx/Dockerfile"
echo '{"imageLayoutVersion":"1.0.0"}' > "$build_layout/oci-layout"
echo '{"schemaVersion":2,"manifests":[]}' > "$build_layout/index.json"
# cmd_image_load wants ferry-cri's socket to exist; nc, stubbed, answers for it.
export FERRY_EXEC_SOCK="$sandbox/exec.sock"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$FERRY_EXEC_SOCK"

t="$(mktemp -d "$sandbox/build.XXXX")"
if out="$(TMPDIR="$t" bash "$build_harness" "$repo/ferry" "$build_ctx" "$build_layout" 2>&1)"; then
  left="$(ls "$t")"
  if [ -z "$left" ]; then ok "  and ferry's build and load remove both directories"
  else bad "  ferry's build and load left: $left"; fi
else
  bad "  ferry's build and load, stubbed, did not finish: $out"
fi
# And interrupted part-way, in the build and in the load, as Ctrl-C (INT, to
# the whole process group) or a kill (TERM) would. set -m runs the job in its
# own process group with INT not ignored, as a foreground command in a
# terminal would be.
for stage in build load; do
  for sig in INT TERM; do
    t="$(mktemp -d "$sandbox/interrupt.XXXX")"; started="$sandbox/started"; rm -f "$started"
    ( set -m
      TMPDIR="$t" STOP_IN="$stage" STARTED="$started" \
        bash "$build_harness" "$repo/ferry" "$build_ctx" "$build_layout" >/dev/null 2>&1 &
      pid=$!
      i=0; while [ ! -e "$started" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
      kill -"$sig" -- -"$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      # wait is for the harness alone. The load runs in a subshell, a process
      # of its own in the same group, that may still be running its EXIT trap:
      # look once the whole group is gone.
      i=0; while kill -0 -- -"$pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    ) 2>/dev/null
    left="$(ls "$t")"
    if [ ! -e "$started" ]; then bad "  the $stage never started, so SIG$sig was not tried"
    elif [ -z "$left" ]; then ok "  and so does one stopped by SIG$sig in the $stage"
    else bad "  one stopped by SIG$sig in the $stage left: $left"; fi
  done
done
echo

# --- NetworkPolicy on a kernel without nf_tables ------------------------------

printf '\033[1m%s\033[0m\n' "NetworkPolicies are only called enforced where they can be"
# The fallback kernel has no nf_tables, and 'ferry up' said "enforced" on it
# while every rule apply in every pod failed.
netpol="$(sed -n '/^netpol_verdict()/,/^}/p' "$repo/ferry")"
contains "the fallback kernel is told apart" "$netpol" '[ "$KERNEL" != "$NAT_KERNEL" ]'
contains "  and said out loud" "$netpol" "NetworkPolicies NOT enforced"
echo

# --- ferry up on a running cluster -------------------------------------------

printf '\033[1m%s\033[0m\n' "ferry up on a cluster that is already up"
up_scratch="$(mktemp -d)"
# cmd_up alone, in a subshell, against a fake checkout and a process table of
# our choosing. It returns before starting anything in every case but the last,
# and align_to_cluster_version is where it would go on.
up_with() { # running-processes recorded-durability [args...]
  (
    up="$1"; printf '%s\n' "$2" > "$up_scratch/durability"; shift 2
    here="$up_scratch"; KERNEL="$up_scratch/vmlinux"; mkdir -p "$here/bin"
    touch "$here/bin/kubelet" "$here/bin/ferry-cri" "$here/bin/ferry-cni" "$KERNEL"
    DURABILITY_MARKER="$up_scratch/durability"; unset FERRY_DURABILITY
    FERRY_CONFIG="$up_scratch/config.yaml"; rm -f "$FERRY_CONFIG"
    MACHINES_MARKER="$up_scratch/machines-enabled"
    eval "$(grep '^FERRY_CONFIG_API=' "$repo/ferry")"
    for fn in ferry_config_get ferry_config_set ferry_config_migrate durability_normalize; do
      eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
    done
    eval "$(sed -n '/^ferry_durability()/,/^}/p' "$repo/ferry")"
    eval "$(sed -n '/^cmd_up()/,/^}/p' "$repo/ferry")"
    align_to_cluster_version() { echo STARTING; return 1; }
    warn() { echo "$*"; }; bad() { echo "$*"; }; ok() { echo "$*"; }
    running() { case " $up " in *" $1 "*) return 0 ;; esac; return 1; }
    cmd_up "$@"
  )
}
out="$(up_with "ferry-cri kubelet" full)"; is "exits 0 when it is already up" "$?" 0
lacks "  and starts nothing" "$out" STARTING
up_with "ferry-cri kubelet" full --fast >/dev/null; is "refuses a durability it was not started with" "$?" 1
up_with "ferry-cri kubelet" relaxed --fast >/dev/null; is "and accepts the one it was" "$?" 0
# The levels are named for what they survive now. The old names are what
# every existing cluster has recorded, so they have to keep meaning the same.
up_with "ferry-cri kubelet" relaxed --disposable >/dev/null; is "--disposable is the level 'relaxed' recorded" "$?" 0
up_with "ferry-cri kubelet" process-crash --durability relaxed >/dev/null; is "  and the old name on the flag is the new level" "$?" 0
up_with "ferry-cri kubelet" full --durability power-loss >/dev/null; is "  as 'full' is power-loss" "$?" 0
up_with "ferry-cri kubelet" power-loss --disposable >/dev/null; is "  and a disposable ask of a power-loss cluster is refused" "$?" 1
out="$(up_with "" full --durability sometimes)"; is "a level that is not one is refused" "$?" 2
contains "  naming the ones that are" "$out" "expected 'power-loss' or 'process-crash'"
lacks "  before anything starts" "$out" STARTING
out="$(up_with kubelet full)"; is "a half-up cluster still refuses" "$?" 1
contains "  and says which half" "$out" "kubelet alone"
contains "a stopped cluster is started" "$(up_with "" full)" STARTING
rm -rf "$up_scratch"
echo

# --- the config file ---------------------------------------------------------

printf '\033[1m%s\033[0m\n' "a cluster's choices are a file, not markers"
# The benchmark harness passed --durability once, --purge kept the marker, and
# four columns were measured on a setting nobody chose for them.
cfg_scratch="$sandbox/config"
mkdir -p "$cfg_scratch"
# In this shell rather than a subshell, so the counts below are counted.
FERRY_CONFIG="$cfg_scratch/config.yaml"
DURABILITY_MARKER="$cfg_scratch/durability"; MACHINES_MARKER="$cfg_scratch/machines-enabled"
unset FERRY_DURABILITY
eval "$(grep '^FERRY_CONFIG_API=' "$repo/ferry")"
for fn in ferry_config_get ferry_config_set ferry_config_unset ferry_config_migrate ferry_config_lock ferry_config_unlock \
          durability_normalize ferry_durability machines_enabled; do
  eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
done
cat > "$FERRY_CONFIG" <<'YAML'
# a comment someone wrote
apiVersion: ferry.dev/v1alpha1
kind: FerryConfig
durability: "relaxed"   # quoted, and commented
# machines: true
YAML
is "a value is read without its quotes or its comment" "$(ferry_config_get durability)" relaxed
is "  and an old name still means its level" "$(ferry_durability)" process-crash
is "a commented-out key is not a value" "$(ferry_config_get machines)" ""
ferry_config_set durability power-loss
is "setting a key replaces it in place" "$(grep -c '^durability:' "$FERRY_CONFIG")" 1
is "  and says what was set" "$(ferry_config_get durability)" power-loss
contains "  keeping every comment around it" "$(cat "$FERRY_CONFIG")" "# a comment someone wrote"
ferry_config_set machines true
is "a new key is added" "$(ferry_config_get machines)" true
if machines_enabled; then ok "  and machines are on because the file says so"; else bad "  and machines are on because the file says so"; fi
ferry_config_unset machines
is "unsetting removes only that key" "$(ferry_config_get machines)$(ferry_config_get durability)" power-loss
FERRY_DURABILITY=relaxed; is "the environment still wins for one run" "$(ferry_durability)" process-crash
unset FERRY_DURABILITY

# A cluster from before the file: its markers are read, then moved.
rm -f "$FERRY_CONFIG"; echo relaxed > "$DURABILITY_MARKER"; : > "$MACHINES_MARKER"
is "an unmigrated cluster's durability marker is still read" "$(ferry_durability)" process-crash
if machines_enabled; then ok "  and its machines marker"; else bad "  and its machines marker"; fi
ferry_config_migrate
is "migrating writes the durability into the file, in its new name" "$(ferry_config_get durability)" process-crash
is "  and machines" "$(ferry_config_get machines)" true
if [ ! -e "$DURABILITY_MARKER" ] && [ ! -e "$MACHINES_MARKER" ]; then ok "  and removes both markers"
else bad "  and removes both markers"; fi
# A file someone wrote wins over a marker nobody remembers.
ferry_config_set durability power-loss; echo relaxed > "$DURABILITY_MARKER"
ferry_config_migrate
is "migration never overwrites what the file already says" "$(ferry_config_get durability)" power-loss
unset FERRY_CONFIG DURABILITY_MARKER MACHINES_MARKER
# Through the CLI, against a state directory of our own.
# FERRY_PROFILES too, or the profile is registered in the real ~/.ferry-profiles.
cfg_env=(env FERRY_HOME="$cfg_scratch/home" FERRY_RUN="$cfg_scratch/run" FERRY_PROFILE=cfgtest FERRY_PROFILES="$cfg_scratch/profiles")
mkdir -p "$cfg_scratch/home"
# --machines false, so the answers do not depend on whether mode 2 is built here.
out="$("${cfg_env[@]}" "$repo/ferry" init --purpose ci --machines false --yes </dev/null 2>&1)"
contains "ferry init writes a config file from flags alone" "$out" "wrote $cfg_scratch/home/config.yaml"
cfg="$(cat "$cfg_scratch/home/config.yaml" 2>/dev/null)"
contains "  versioned like a Kubernetes config" "$cfg" "apiVersion: ferry.dev/v1alpha1"
contains "  with the purpose it was given" "$cfg" "purpose: ci"
contains "  and that purpose's durability" "$cfg" "durability: process-crash"
out="$("${cfg_env[@]}" "$repo/ferry" init --yes </dev/null 2>&1)"; rc=$?
is "  and will not overwrite it unasked" "$rc" 1
contains "  saying how to change it instead" "$out" "ferry init --force"
out="$("${cfg_env[@]}" "$repo/ferry" init --purpose prod --yes --force </dev/null 2>&1)"; rc=$?
is "a purpose that is not one is refused" "$rc" 2
contains "  before any file is written" "$(cat "$cfg_scratch/home/config.yaml")" "purpose: ci"
out="$("${cfg_env[@]}" FERRY_POD_MEMORY_MIB=1024 "$repo/ferry" config 2>&1)"
contains "ferry config says where a value came from" "$out" "process-crash    file"
contains "  including one the environment set for this run" "$out" "FERRY_POD_MEMORY_MIB, this run only"
"${cfg_env[@]}" "$repo/ferry" config set podMemoryMiB 768 >/dev/null 2>&1
is "a pass-through setting is written" "$("${cfg_env[@]}" "$repo/ferry" config get podMemoryMiB)" 768
out="$("${cfg_env[@]}" "$repo/ferry" config set podMemoryMiB lots 2>&1)"; rc=$?
is "  and validated" "$rc" 2
out="$("${cfg_env[@]}" "$repo/ferry" config set nonsense 1 2>&1)"; rc=$?
is "an unknown key is refused" "$rc" 2
contains "  naming the ones there are" "$out" "settings: purpose durability"
contains "ferry init writes a default runtime" "$cfg" "defaultRuntime: ferry-vm"
out="$("${cfg_env[@]}" "$repo/ferry" config set defaultRuntime ferry-kata 2>&1)"; rc=$?
is "a default runtime that is not one is refused" "$rc" 2
contains "  naming the ones that are" "$out" "ferry-vm | ferry-shared | none"
"${cfg_env[@]}" "$repo/ferry" config set defaultRuntime ferry-shared >/dev/null 2>&1
out="$("${cfg_env[@]}" "$repo/ferry" config 2>&1)"
contains "a ferry-shared default says it waits for machines" "$out" "ferry-shared waits for machines"
is "  and is none in effect until they run" \
  "$(cd "$repo" && "${cfg_env[@]}" bash -c 'eval "$(sed -n "/^ferry_config_get()/,/^}/p;/^ferry_default_runtime()/,/^}/p;/^ferry_default_runtime_effective()/,/^}/p;/^machines_enabled()/,/^}/p" ferry)"; FERRY_CONFIG="$FERRY_HOME/config.yaml"; MACHINES_MARKER=/nonexistent; ferry_default_runtime_effective')" none
out="$("${cfg_env[@]}" "$repo/ferry" init --force --yes --machines false --default-runtime ferry-shared </dev/null 2>&1)"; rc=$?
is "ferry init refuses a ferry-shared default with no machines" "$rc" 1

# A machine's disk follows the cluster unless machineDurability says.
machine_sync() { # config-durability config-machine-durability
  (
    FERRY_CONFIG="$cfg_scratch/md.yaml"; DURABILITY_MARKER=/nonexistent
    printf 'durability: %s\n%s\n' "$1" "${2:+machineDurability: $2}" > "$FERRY_CONFIG"
    unset FERRY_DURABILITY FERRY_MACHINE_DURABILITY
    for fn in ferry_config_get durability_normalize ferry_durability durability_is_process_crash \
              ferry_machine_durability machine_disk_sync; do
      eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
    done
    machine_disk_sync
  )
}
is "a power-loss cluster's machines fsync, as before" "$(machine_sync power-loss "")" fsync
is "a process-crash cluster's machines drop the barrier, as before" "$(machine_sync process-crash "")" none
is "machineDurability power-loss is the full barrier" "$(machine_sync process-crash power-loss)" full
is "  and os-crash is fsync whatever the cluster is" "$(machine_sync process-crash os-crash)" fsync
echo

# --- ferry init, answered at a terminal ------------------------------------
#
# Through a real pseudo-terminal with expect, against two fake roots: one where
# mode 2 is built (bin/ferry-machined, bin/ferry-node, a node image) and one
# where it is not, so the answers do not depend on what this Mac has built.
printf '\033[1m%s\033[0m\n' "ferry init asks the right questions at a terminal"
if ! command -v expect >/dev/null 2>&1; then
  echo "  (skipped: expect is not installed)"
else
  wiz="$sandbox/wizard"
  for kind in with without; do
    mkdir -p "$wiz/$kind/lib" "$wiz/$kind/bin"
    cp "$repo/ferry" "$wiz/$kind/ferry"; cp "$repo"/lib/*.sh "$wiz/$kind/lib/"
  done
  for b in ferry-machined ferry-node; do printf '#!/bin/sh\n' > "$wiz/with/bin/$b"; chmod +x "$wiz/with/bin/$b"; done
  mkdir -p "$wiz/with/node-image/oci"
  # root, then pairs of "what to wait for" "what to answer"; prints the
  # transcript, and leaves the file at $wiz/home/config.yaml.
  wizard() {
    local root="$1"; shift
    rm -rf "$wiz/home"; mkdir -p "$wiz/home"
    {
      echo 'set timeout 15'
      echo "spawn env FERRY_HOME=$wiz/home FERRY_RUN=$wiz/run FERRY_PROFILE=wiztest FERRY_PROFILES=$wiz/profiles FERRY_NODE_IMAGE=$root/node-image/oci $root/ferry init"
      while [ $# -gt 1 ]; do
        printf 'expect {\n  -exact {%s} {}\n  timeout {puts "EXPECT-TIMEOUT: %s"; exit 1}\n}\n' "$1" "$1"
        printf 'send -- "%s\\r"\n' "$2"
        shift 2
      done
      echo 'expect eof'
    } > "$wiz/script.exp"
    expect "$wiz/script.exp" 2>&1
  }
  wiz_value() { sed -n "s/^$1: //p" "$wiz/home/config.yaml"; }

  out="$(wizard "$wiz/with" "choice: " "2" "Run machines as well" "" \
    "Where should a pod that names no RuntimeClass run?" "" "from a script if it were lost?" "")"
  lacks "ci, taking every default: no question went unanswered" "$out" "EXPECT-TIMEOUT"
  is "  purpose ci" "$(wiz_value purpose)" ci
  is "  machines on, the ci default" "$(wiz_value machines)" true
  is "  ferry-shared, the ci default" "$(wiz_value defaultRuntime)" ferry-shared
  is "  process-crash, the ci default" "$(wiz_value durability)" process-crash

  out="$(wizard "$wiz/with" "choice: " "3" "Run machines as well" "" \
    "Where should a pod that names no RuntimeClass run?" "" "from a script if it were lost?" "")"
  lacks "node, taking every default" "$out" "EXPECT-TIMEOUT"
  is "  machines on, the node default" "$(wiz_value machines)" true
  is "  ferry-shared, the node default" "$(wiz_value defaultRuntime)" ferry-shared
  is "  power-loss, the node default" "$(wiz_value durability)" power-loss

  out="$(wizard "$wiz/with" "choice: " "1" "Run machines as well" "" \
    "Where should a pod that names no RuntimeClass run?" "" "from a script if it were lost?" "")"
  lacks "dev, taking every default" "$out" "EXPECT-TIMEOUT"
  is "  machines on, the dev default" "$(wiz_value machines)" true
  is "  ferry-shared, the dev default" "$(wiz_value defaultRuntime)" ferry-shared

  out="$(wizard "$wiz/with" "choice: " "1" "Run machines as well" "n" "from a script if it were lost?" "")"
  lacks "dev with machines turned down" "$out" "EXPECT-TIMEOUT"
  lacks "  so the runtime is not asked about" "$out" "Where should a pod"
  is "  and is ferry-vm" "$(wiz_value defaultRuntime)" ferry-vm

  out="$(wizard "$wiz/with" "choice: " "production" "one of 1-3" "dev" \
    "Run machines as well" "y" "Where should a pod that names no RuntimeClass run?" "none" \
    "from a script if it were lost?" "y")"
  lacks "every answer given, by name, after a wrong one" "$out" "EXPECT-TIMEOUT"
  contains "  a wrong answer is asked again" "$out" "one of 1-3"
  is "  the purpose is named, not numbered" "$(wiz_value purpose)" dev
  is "  no default runtime, as answered" "$(wiz_value defaultRuntime)" none
  is "  process-crash, as answered against dev's default" "$(wiz_value durability)" process-crash

  out="$(wizard "$wiz/without" "choice: " "" "from a script if it were lost?" "")"
  lacks "without mode 2 built" "$out" "EXPECT-TIMEOUT"
  contains "  it says so" "$out" "mode 2 is not available here"
  lacks "  and does not ask about machines" "$out" "Run machines as well"
  is "  which are off" "$(wiz_value machines)" false
  is "  and every pod is a VM" "$(wiz_value defaultRuntime)" ferry-vm

  # From flags, where mode 2 is built: the purpose's defaults.
  rm -rf "$wiz/home"; mkdir -p "$wiz/home"
  env FERRY_HOME="$wiz/home" FERRY_RUN="$wiz/run" FERRY_PROFILE=wiztest FERRY_PROFILES="$wiz/profiles" \
    FERRY_NODE_IMAGE="$wiz/with/node-image/oci" "$wiz/with/ferry" init --purpose ci --yes </dev/null >/dev/null 2>&1
  is "--purpose ci --yes with mode 2 built turns machines on" "$(wiz_value machines)" true
  is "  and defaults to ferry-shared" "$(wiz_value defaultRuntime)" ferry-shared

  # No file at all: a new cluster gets machines and ferry-shared; one that
  # already exists keeps what it was made with, written into its file.
  nofile() { # root home -> runs 'ferry config get' for both keys, prints "machines runtime"
    printf '%s %s' \
      "$(env FERRY_HOME="$2" FERRY_RUN="$wiz/run" FERRY_PROFILE=wiztest FERRY_PROFILES="$wiz/profiles" \
           FERRY_NODE_IMAGE="$1/node-image/oci" "$1/ferry" config get machines 2>/dev/null)" \
      "$(env FERRY_HOME="$2" FERRY_RUN="$wiz/run" FERRY_PROFILE=wiztest FERRY_PROFILES="$wiz/profiles" \
           FERRY_NODE_IMAGE="$1/node-image/oci" "$1/ferry" config get defaultRuntime 2>/dev/null)"
  }
  rm -rf "$wiz/home"; mkdir -p "$wiz/home"
  is "a new cluster with mode 2 built: machines and ferry-shared" "$(nofile "$wiz/with" "$wiz/home")" "true ferry-shared"
  if [ ! -e "$wiz/home/config.yaml" ]; then ok "  and nothing is written for it"; else bad "  and nothing is written for it"; fi
  is "a new cluster without mode 2 built: no machines, ferry-shared waiting" "$(nofile "$wiz/without" "$wiz/home")" "false ferry-shared"
  mkdir -p "$wiz/home/etcd"
  is "a cluster that already exists keeps machines off and none" "$(nofile "$wiz/with" "$wiz/home")" "false none"
  cfg="$(cat "$wiz/home/config.yaml" 2>/dev/null)"
  contains "  written into its file" "$cfg" "defaultRuntime: none"
  contains "  which says where it came from" "$(head -1 "$wiz/home/config.yaml")" "Kept from an earlier ferry"
  env FERRY_HOME="$wiz/home" FERRY_RUN="$wiz/run" FERRY_PROFILE=wiztest FERRY_PROFILES="$wiz/profiles" \
    FERRY_NODE_IMAGE="$wiz/with/node-image/oci" "$wiz/with/ferry" init --purpose dev --yes </dev/null >/dev/null 2>&1
  is "  and ferry init still runs on it, unforced" "$?" 0
  is "  choosing ferry-shared" "$(wiz_value defaultRuntime)" ferry-shared
  rm -rf "$wiz/home"; mkdir -p "$wiz/home/etcd"; : > "$wiz/home/machines-enabled"
  is "an existing cluster with the old machines marker keeps them on" "$(nofile "$wiz/with" "$wiz/home")" "true none"
  rm -rf "$wiz/home"; mkdir -p "$wiz/home/etcd"
  printf 'apiVersion: ferry.dev/v1alpha1\nkind: FerryConfig\ndurability: power-loss\ndefaultRuntime: ferry-vm\n' > "$wiz/home/config.yaml"
  is "an existing cluster's own choices are kept, and only gaps filled" "$(nofile "$wiz/with" "$wiz/home")" "false ferry-vm"
  env FERRY_HOME="$wiz/home" FERRY_RUN="$wiz/run" FERRY_PROFILE=wiztest FERRY_PROFILES="$wiz/profiles" \
    FERRY_NODE_IMAGE="$wiz/with/node-image/oci" "$wiz/with/ferry" init --purpose dev --yes </dev/null >/dev/null 2>&1
  is "  and ferry init will not overwrite a file somebody wrote" "$?" 1
  rm -rf "$wiz/home"; mkdir -p "$wiz/home"; echo worker > "$wiz/home/role"
  is "a joined Mac runs no machines" "$(nofile "$wiz/with" "$wiz/home")" "false ferry-shared"
fi
echo

# --- a new cluster against one from an earlier ferry -------------------------
#
# The steps of 'ferry up' and 'ferry down --purge' that decide which a cluster
# is, run as they run there, with every other command through the real CLI.
printf '\033[1m%s\033[0m\n' "a new cluster gets the new defaults, an old one keeps its own"
nd="$sandbox/newdefaults"
for kind in with without; do
  mkdir -p "$nd/$kind/lib" "$nd/$kind/bin"
  cp "$repo/ferry" "$nd/$kind/ferry"; cp "$repo"/lib/*.sh "$nd/$kind/lib/"
done
for b in ferry-machined ferry-node; do printf '#!/bin/sh\n' > "$nd/with/bin/$b"; chmod +x "$nd/with/bin/$b"; done
mkdir -p "$nd/with/node-image/oci"
ndf() { # root ferry-args...
  local root="$1"; shift
  env FERRY_HOME="$nd/home" FERRY_RUN="$nd/run" FERRY_PROFILE=ndtest FERRY_PROFILES="$nd/profiles" \
    FERRY_NODE_IMAGE="$root/node-image/oci" "$root/ferry" "$@" </dev/null 2>&1
}
both() { printf '%s %s' "$(ndf "$1" config get machines)" "$(ndf "$1" config get defaultRuntime)"; }
# The functions 'ferry up' and 'ferry down --purge' call, in a subshell with
# the same environment.
ndfn() { # fn
  ( export FERRY_HOME="$nd/home" FERRY_RUN="$nd/run" FERRY_PROFILE=ndtest FERRY_PROFILES="$nd/profiles"
    FERRY_CONFIG="$nd/home/config.yaml" FERRY_CONFIG_API=ferry.dev/v1alpha1
    FERRY_NEW_DEFAULTS_MARKER="$FERRY_HOME/new-defaults"
    eval "$(grep '^FERRY_CONFIG_KEPT_' "$repo/ferry")"
    for fn in ferry_config_get ferry_config_unset ferry_config_only_kept ferry_mark_new_cluster ferry_config_forget_kept; do
      eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
    done
    "$1" )
}
# 'ferry up' on a checkout that has not built its node image yet, then the
# image: INSTALL.md's from-source order.
rm -rf "$nd/home"; mkdir -p "$nd/home"
ndfn ferry_mark_new_cluster; mkdir -p "$nd/home/etcd"
if [ ! -e "$nd/home/config.yaml" ]; then ok "'ferry up' writes no config file for a new cluster"
else bad "'ferry up' writes no config file for a new cluster"; fi
is "  which, with no node image yet, waits for machines" "$(both "$nd/without")" "false ferry-shared"
is "  and has them once the node image is built" "$(both "$nd/with")" "true ferry-shared"
if [ ! -e "$nd/home/config.yaml" ]; then ok "  and still nothing is written for it"
else bad "  and still nothing is written for it"; fi
ndf "$nd/with" init --purpose ci --yes >/dev/null
is "  so 'ferry init' after 'ferry up' runs unforced" "$?" 0

# An upgraded cluster, then 'down --purge', then a new one.
rm -rf "$nd/home"; mkdir -p "$nd/home/etcd"
is "a cluster from an earlier ferry keeps machines off and none" "$(both "$nd/with")" "false none"
ndfn ferry_config_forget_kept >/dev/null; rm -rf "$nd/home/etcd"
if [ ! -e "$nd/home/config.yaml" ]; then ok "  and '--purge' takes the file kept for it"
else bad "  and '--purge' takes the file kept for it"; fi
ndfn ferry_mark_new_cluster; mkdir -p "$nd/home/etcd"
is "  so the next 'ferry up' is a new cluster" "$(both "$nd/with")" "true ferry-shared"

# The same in a file somebody wrote: their keys stay, ferry's go.
rm -rf "$nd/home"; mkdir -p "$nd/home/etcd"
printf 'apiVersion: ferry.dev/v1alpha1\nkind: FerryConfig\ndurability: process-crash\n' > "$nd/home/config.yaml"
is "an old cluster's own file gets the old defaults added" "$(both "$nd/with")" "false none"
ndfn ferry_config_forget_kept >/dev/null; rm -rf "$nd/home/etcd"
cfg="$(cat "$nd/home/config.yaml")"
contains "  and '--purge' keeps what its owner wrote" "$cfg" "durability: process-crash"
lacks "  but not machines" "$cfg" "machines:"
lacks "  or defaultRuntime" "$cfg" "defaultRuntime:"

# A kept file somebody then changes is theirs.
rm -rf "$nd/home"; mkdir -p "$nd/home/etcd"
both "$nd/with" >/dev/null
ndf "$nd/with" config set defaultRuntime ferry-vm >/dev/null
lacks "a kept file somebody sets a value in loses its first line" "$(head -1 "$nd/home/config.yaml")" "Kept from an earlier ferry"
ndf "$nd/with" init --purpose ci --yes >/dev/null
is "  so 'ferry init' will not overwrite it" "$?" 1
ndfn ferry_config_forget_kept >/dev/null
contains "  and '--purge' keeps their choice" "$(cat "$nd/home/config.yaml")" "defaultRuntime: ferry-vm"

# A value that is not a runtime meant none before; it still does.
rm -rf "$nd/home"; mkdir -p "$nd/home/etcd"
printf 'apiVersion: ferry.dev/v1alpha1\nkind: FerryConfig\nmachines: false\ndefaultRuntime: ferry-kata\n' > "$nd/home/config.yaml"
is "an old cluster's misspelled defaultRuntime stays none" "$(both "$nd/with")" "false none"

# Another command holding the lock: this one waits briefly, then writes the
# old defaults anyway, and leaves the other's lock alone. A lock left by a
# command that died is taken over, and released.
rm -rf "$nd/home"; mkdir -p "$nd/home/etcd" "$nd/home/config.yaml.lock"
is "a held lock: the old defaults are still kept" "$(ndf "$nd/with" config get defaultRuntime)" none
if [ -d "$nd/home/config.yaml.lock" ]; then ok "  and the holder's lock is left alone"
else bad "  and the holder's lock is left alone"; fi
rm -f "$nd/home/config.yaml"; touch -t 200001010000 "$nd/home/config.yaml.lock"
is "a stale lock is taken over" "$(both "$nd/with")" "false none"
if [ ! -e "$nd/home/config.yaml.lock" ]; then ok "  and released"; else bad "  and released"; fi
echo

# --- the default runtime, against a kubectl that records ------------------
#
# The functions that taint nodes, patch the NodePool, publish the ConfigMap and
# install the RuntimeClasses, run for real with `kube` replaced by a recorder:
# every call's arguments go to $kube_calls and anything applied to
# $kube_applied. Seen working on a live cluster; this is what keeps them so.
printf '\033[1m%s\033[0m\n' "the default runtime reaches the cluster as it should"
stub="$sandbox/stub"; mkdir -p "$stub"
kube_calls="$stub/calls"; kube_applied="$stub/applied"
FERRY_CONFIG="$stub/config.yaml"; MACHINES_MARKER="$stub/machines-enabled"
DURABILITY_MARKER="$stub/durability"
FERRY_RUN="$stub/run"; MACHINES_NOT_UP_MARKER="$FERRY_RUN/machines-not-up"
eval "$(grep '^FERRY_CONFIG_API=' "$repo/ferry")"
for fn in ferry_config_get ferry_config_set durability_normalize ferry_durability machines_enabled \
          ferry_default_runtime ferry_default_runtime_effective ferry_apply_default_runtime \
          ferry_config_publish install_runtime_classes machines_not_up start_provisioner; do
  eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
done
warn() { echo "WARN $*"; }
stub_nodepool=1
kube() {
  printf '%s\n' "$*" >> "$kube_calls"
  case "$1" in
    apply) cat >> "$kube_applied"; echo "---" >> "$kube_applied" ;;
    get)   [ "$2" = nodepool ] && [ "$stub_nodepool" = 1 ] && return 0; return 1 ;;
  esac
  return 0
}
with_default() { # defaultRuntime machines -> runs ferry_apply_default_runtime, prints its output
  : > "$kube_calls"; : > "$kube_applied"
  printf 'defaultRuntime: %s\nmachines: %s\n' "$1" "$2" > "$FERRY_CONFIG"
  ferry_apply_default_runtime
}
mac_taint='taint nodes -l ferry.dev/mode=vm-per-pod ferry.dev/mode=vm-per-pod:NoSchedule --overwrite'
mac_untaint='taint nodes -l ferry.dev/mode=vm-per-pod ferry.dev/mode:NoSchedule-'
machine_taint='taint nodes -l ferry.dev/mode=shared ferry.dev/mode=shared:NoSchedule --overwrite'
machine_untaint='taint nodes -l ferry.dev/mode=shared ferry.dev/mode:NoSchedule-'
pool_tainted='"taints":[{"key":"ferry.dev/mode","value":"shared","effect":"NoSchedule"}]'
pool_clear='"taints":null'

with_default ferry-vm true >/dev/null; calls="$(cat "$kube_calls")"
contains "ferry-vm taints the machines" "$calls" "$machine_taint"
contains "  and takes the Macs' taint off" "$calls" "$mac_untaint"
lacks "  and does not taint the Macs" "$calls" "$mac_taint"
contains "  and gives the NodePool the machines' taint" "$calls" "$pool_tainted"

with_default ferry-shared true >/dev/null; calls="$(cat "$kube_calls")"
contains "ferry-shared taints the Macs" "$calls" "$mac_taint"
contains "  and takes the machines' taint off" "$calls" "$machine_untaint"
contains "  and clears the NodePool's" "$calls" "$pool_clear"

out="$(with_default ferry-shared false)"; calls="$(cat "$kube_calls")"
contains "ferry-shared with machines off says it is waiting" "$out" "WARN defaultRuntime ferry-shared needs machines"
lacks "  and taints no Mac, which would leave nothing to run a pod" "$calls" "$mac_taint"
contains "  and takes any Mac taint off" "$calls" "$mac_untaint"

out="$(with_default none true)"; calls="$(cat "$kube_calls")"
contains "none clears the Macs" "$calls" "$mac_untaint"
contains "  and the machines" "$calls" "$machine_untaint"
contains "  and the NodePool" "$calls" "$pool_clear"
lacks "  and warns about nothing" "$out" "WARN"

# Machines on but not up this run: the Mac must not stay tainted, or every pod
# that names no RuntimeClass stays Pending with nothing to run it.
with_default ferry-shared true >/dev/null; : > "$kube_calls"; : > "$kube_applied"
out="$(machines_not_up)"; calls="$(cat "$kube_calls")"
contains "machines that did not start take the Macs' taint off" "$calls" "$mac_untaint"
lacks "  and do not taint them" "$calls" "$mac_taint"
contains "  publish none, so ferry-machined does not taint them again" "$(cat "$kube_applied")" 'defaultRuntime: "none"'
contains "  and say pods run on the Mac until machines are up" "$out" "WARN machines are not up"
lacks "  not that machines are off" "$out" "ferry machines enable"
is "  ferry-shared counts as none for this run" "$(ferry_default_runtime_effective)" none
is "  and nothing is written to the config file" "$(ferry_config_get defaultRuntime) $(ferry_config_get machines)" "ferry-shared true"
rm -f "$MACHINES_NOT_UP_MARKER"; is "  and it is ferry-shared again once that clears" "$(ferry_default_runtime_effective)" ferry-shared

# No provisioner means no machine is ever made for those pods either.
here="$stub"; with_default ferry-shared true >/dev/null; : > "$kube_calls"
out="$(start_provisioner)"; calls="$(cat "$kube_calls")"
contains "no ferry-karpenter: the Macs' taint comes off" "$calls" "$mac_untaint"
lacks "  and stays off" "$calls" "$mac_taint"
is "  and ferry-shared counts as none" "$(ferry_default_runtime_effective)" none
rm -f "$MACHINES_NOT_UP_MARKER"; unset here

stub_nodepool=0; with_default ferry-vm true >/dev/null
lacks "no NodePool (machines never enabled): nothing is patched" "$(cat "$kube_calls")" "patch nodepool"
stub_nodepool=1

printf 'defaultRuntime: ferry-vm\nmachines: true\n' > "$FERRY_CONFIG"
FERRY_DEFAULT_RUNTIME=ferry-shared
is "FERRY_DEFAULT_RUNTIME overrides the file for one run" "$(ferry_default_runtime)" ferry-shared
unset FERRY_DEFAULT_RUNTIME
printf 'defaultRuntime: ferry-kata\n' > "$FERRY_CONFIG"
is "a value that is not a runtime falls back to the default" "$(ferry_default_runtime)" ferry-shared

# The copy in the cluster.
publish() { # config... -> the ConfigMap applied
  : > "$kube_applied"; printf '%s\n' "$@" > "$FERRY_CONFIG"
  ferry_config_publish; cat "$kube_applied"
}
cm="$(publish 'purpose: ci' 'durability: relaxed' 'defaultRuntime: ferry-vm' 'machines: true')"
contains "the ConfigMap is kube-system/ferry-config" "$cm" "name: ferry-config"
contains "  in kube-system" "$cm" "namespace: kube-system"
contains "  carrying the default" "$cm" 'defaultRuntime: "ferry-vm"'
contains "  the durability, in its new name" "$cm" 'durability: "process-crash"'
contains "  whether machines run" "$cm" 'machines: "true"'
contains "  the purpose" "$cm" 'purpose: "ci"'
contains "  and naming the file it is a copy of" "$cm" "ferry.dev/source: \"$FERRY_CONFIG\""
cm="$(publish 'defaultRuntime: ferry-shared' 'machines: false')"
contains "a ferry-shared default with machines off is published as none, what is in effect" \
  "$cm" 'defaultRuntime: "none"'
if command -v ruby >/dev/null 2>&1; then
  is "  and is a ConfigMap Kubernetes would parse" \
    "$(printf '%s\n' "$cm" | ruby -ryaml -e 'd = YAML.load(STDIN.read.split(/^---$/)[0]); print d["kind"], " ", d["data"].keys.sort.join(",")' 2>&1)" \
    "ConfigMap defaultRuntime,durability,machines,purpose"
fi

# The RuntimeClasses, with the overhead filled in.
here="$repo"
pod_overhead_mib=133; : > "$kube_applied"; install_runtime_classes
rc="$(cat "$kube_applied")"
contains "ferry-vm is installed with the pod VM's overhead" "$rc" "podFixed: {memory: 133Mi}"
lacks "  and no placeholder left in it" "$rc" "__POD_OVERHEAD_MIB__"
contains "  alongside ferry-shared" "$rc" "name: ferry-shared"
pod_overhead_mib=226; : > "$kube_applied"; install_runtime_classes
contains "a checkout on an older kernel charges what its pod VMs cost" "$(cat "$kube_applied")" "podFixed: {memory: 226Mi}"
unset -f kube warn
unset FERRY_CONFIG MACHINES_MARKER DURABILITY_MARKER here pod_overhead_mib FERRY_RUN MACHINES_NOT_UP_MARKER
echo

# --- small helpers -----------------------------------------------------------

printf '\033[1m%s\033[0m\n' "telling whether a gateway is on the profile's pod network"
eval "$(sed -n '/^ip_in_cidr()/,/^}/p' "$repo/ferry")"
if ip_in_cidr 10.162.0.1 10.162.0.0/16; then ok "an address inside the network"; else bad "an address inside the network"; fi
if ip_in_cidr 192.168.66.1 10.162.0.0/16; then bad "the vmnet fallback is not on it"; else ok "the vmnet fallback is not on it"; fi
if ip_in_cidr 10.163.0.1 10.162.0.0/16; then bad "nor is the next profile's"; else ok "nor is the next profile's"; fi
echo

# --- a Mac that joined, and nodes added to this one --------------------------

printf '\033[1m%s\033[0m\n' "a joined Mac enforces NetworkPolicy in its pods and at its edge"
# Measured before: a deny-all on a joined node's pod let every client through,
# pod and edge alike, because nothing on that Mac served ferry-netpol's socket.
worker="$(sed -n '/^start_worker()/,/^}/p' "$repo/ferry")"
contains "start_worker follows the control plane's ferry-netpol as the node" "$worker" \
  'start_netpol_follower "$server" "$FERRY_RUN/kubelet.conf"'
contains "and its ferry-proxy asks it" \
  "$(echo "$worker" | sed -n '/bin\/ferry-proxy"/,/ferry-proxy.log/p')" '--netpol-socket "$FERRY_NETPOL_SOCK"'
leader="$(sed -n '/^start_netpol()/,/^}/p' "$repo/ferry")"
contains "the control plane serves the other Macs' nodes their rules" "$leader" '--listen "0.0.0.0:$NETPOL_PEER_PORT"'
contains "presenting the API server's certificate" "$leader" '--tls-cert "$FERRY_HOME/pki/apiserver.crt"'
PORT_SHIFT=3000
eval "$(sed -n '/^NETPOL_PEER_PORT=/p' "$repo/ferry")"
follower="$(sed -n '/^start_netpol_follower()/,/^}/p' "$repo/ferry")"
server="192.168.1.29:$(( 6443 + PORT_SHIFT ))"
eval "$(echo "$follower" | grep -m1 'local upstream=' | sed 's/^ *local //; s/ flags=() conf$//')"
is "a joined Mac finds the peer port one above the API server's" "$upstream" "192.168.1.29:$NETPOL_PEER_PORT"
# Measured before: pods on a Mac joined to a cluster on 10.182.0.0/16 were told
# DNS was at 10.244.0.2, and resolved nothing.
lacks "a joined Mac's DNS is not the default CIDR's whatever the cluster's" "$worker" 'clusterDNS: [10.244.0.2]'
dns_line="$(echo "$worker" | grep -m1 'dns="${CLUSTER_CIDR')"
CLUSTER_CIDR=10.182.0.0/16; dns=10.244.0.2; eval "$dns_line"
is "  it is .2 of the first node's slice of the cluster's" "$dns" 10.182.0.2
# Measured before: every kubelet credential in the cluster could list every
# pod, which is wider than the Node authorizer allows. Nothing grants it now,
# and a cluster that has it loses it.
token="$(sed -n '/^cmd_token_create()/,/^}/p' "$repo/ferry")"
contains "a token takes the old grant away" "$token" 'ferry_netpol_rbac_remove'
contains "and so does starting the control plane" "$leader" 'ferry_netpol_rbac_remove'
lacks "and nothing in ferry makes it any more" "$(cat "$repo/ferry")" 'metadata: {name: ferry-node-netpol}'
echo

printf '\033[1m%s\033[0m\n' "an added node's podCIDR is the slice its runtime is on"
nodeadd="$(sed -n '/^cmd_node_add()/,/^}/p' "$repo/ferry")"
contains "a stale Node of that name goes before the index is chosen" \
  "$(echo "$nodeadd" | sed -n '1,/free_node_index/p')" 'stale_node_gone "$name"'
contains "and the Node is made with the slice as its podCIDR" "$nodeadd" 'podCIDR: $(node_slice "$index")'
lacks "and no slice is printed as 10.244 whatever the profile" "$(cat "$repo/ferry")" '10.244.$index'
eval "$(sed -n '/^node_slice()/,/^}/p' "$repo/ferry")"
is "node_slice follows the profile's network" "$(CLUSTER_CIDR=10.171.0.0/16 node_slice 2)" "10.171.2.0/24"
echo

printf '\033[1m%s\033[0m\n' "every node presents a certificate of its own"
# Measured before: added nodes ran on the first node's certificate, which the
# Node authorizer refuses for any other name, so the whole system:node role was
# bound to every node and any kubelet credential could list every pod and
# Secret. With the binding gone and no certificate of its own, an added node
# went NotReady in 46 s (experiments/37-node-credentials).
up="$(cat "$repo/control-plane/up.sh")"
contains "starting the control plane deletes the old binding" "$up" \
  'kubectl delete clusterrolebinding ferry:system-nodes --ignore-not-found'
lacks "and nothing binds system:node any more" "$up" 'name: system:node
'
contains "NodeRestriction keeps a node's writes to its own objects" "$up" '--enable-admission-plugins=NodeRestriction'
contains "and a node can still read the cluster's shape" "$up" '--clusterrole=system:node-proxier'
contains "node add starts the kubelet on its own credential" "$nodeadd" 'kubeconfig="$(node_credential "$name")"'
lacks "  never on the first node's" "$nodeadd" 'start_kubelet "$name" "$run" "$FERRY_HOME/kubelet.conf"'
contains "a restart or upgrade of an added node signs one if it has none" \
  "$(sed -n '/^node_layout()/,/^}/p' "$repo/ferry")" 'node_credential "$name"'
contains "and a running one is moved onto its own before the binding goes" \
  "$(sed -n '/^start_control_plane()/,/^}/p' "$repo/ferry" | sed -n '1,/up.sh/p')" 'migrate_node_credentials'
# Which kubelets it moves is read from their command lines, which are long: the
# kubeconfig comes after the kubelet's whole path and --config, well past the
# 80 columns ps can cut a command at. Two real processes stand in for kubelets,
# one on the first node's credential and one on its own.
if command -v python3 >/dev/null 2>&1; then
  (
    FERRY_HOME="$sandbox/migrate-home"; FERRY_RUN="$sandbox/migrate-run"
    mkdir -p "$FERRY_HOME" "$FERRY_RUN"
    long="$sandbox/a/path/as/long/as/a/checkout/bin/versions/v1.34.0/kubelet --config=$FERRY_RUN/node-1/kubelet.yaml"
    python3 -c 'import time; time.sleep(30)' $long "--kubeconfig=$FERRY_HOME/kubelet.conf" --v=2 &
    shared=$!
    python3 -c 'import time; time.sleep(30)' $long "--kubeconfig=$FERRY_HOME/pki/nodes/w2.conf" --v=2 &
    own=$!
    echo "$shared" > "$FERRY_RUN/node-1-kubelet.pid"
    echo "$own" > "$FERRY_RUN/node-2-kubelet.pid"
    node_layout() { echo "run=$FERRY_RUN/node-$1 kubeconfig=$FERRY_HOME/pki/nodes/w$1.conf logfile=/dev/null"; }
    stop_kubelet() { :; }
    start_kubelet() { echo "restarted $1 on $3" >> "$FERRY_RUN/restarts"; }
    ok() { :; }
    mkdir -p "$FERRY_RUN/node-1" "$FERRY_RUN/node-2"
    echo w1 > "$FERRY_RUN/node-1/node-name"; echo w2 > "$FERRY_RUN/node-2/node-name"
    eval "$(sed -n '/^migrate_node_credentials()/,/^}/p' "$repo/ferry")"
    COLUMNS=80 migrate_node_credentials
    kill "$shared" "$own" 2>/dev/null
    cat "$FERRY_RUN/restarts" 2>/dev/null
  ) > "$sandbox/migrate.out" 2>&1
  moved="$(cat "$sandbox/migrate.out")"
  contains "a kubelet on the first node's credential is moved, long command and all" "$moved" \
    "restarted w1 on $sandbox/migrate-home/pki/nodes/w1.conf"
  lacks "  and one already on its own is left running" "$moved" "restarted w2"
fi
if command -v openssl >/dev/null 2>&1; then
  FERRY_HOME="$sandbox/nodecred"; mkdir -p "$FERRY_HOME/pki"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$FERRY_HOME/pki/ca.key" \
    -out "$FERRY_HOME/pki/ca.crt" -days 1 -subj /CN=test-ca 2>/dev/null
  printf 'users:\n- name: kubelet\n  user:\n    client-certificate: %s\n    client-key: %s\n' \
    "$FERRY_HOME/pki/kubelet.crt" "$FERRY_HOME/pki/kubelet.key" > "$FERRY_HOME/kubelet.conf"
  eval "$(sed -n '/^node_credential()/,/^}/p' "$repo/ferry")"
  conf="$(node_credential worker-1 2>&1)"
  crt="$FERRY_HOME/pki/nodes/worker-1.crt"
  is "node_credential names the node's kubeconfig" "$conf" "$FERRY_HOME/pki/nodes/worker-1.conf"
  is "  whose certificate is system:node:worker-1 in system:nodes" \
    "$(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253 2>/dev/null)" \
    "subject=O=system:nodes,CN=system:node:worker-1"
  if openssl verify -CAfile "$FERRY_HOME/pki/ca.crt" "$crt" >/dev/null 2>&1; then
    ok "  signed by the cluster CA"; else bad "  signed by the cluster CA"; fi
  contains "  for client auth only" "$(openssl x509 -in "$crt" -noout -ext extendedKeyUsage 2>/dev/null)" \
    "TLS Web Client Authentication"
  is "  with a key only its owner reads" "$(stat -f %Lp "$FERRY_HOME/pki/nodes/worker-1.key")" 600
  contains "  and the kubeconfig presents it" "$(cat "$conf")" "client-certificate: $crt"
  lacks "  not the first node's" "$(cat "$conf")" "pki/kubelet.crt"
  before="$(cat "$crt")"; node_credential worker-1 >/dev/null
  is "a second start keeps the same certificate" "$(cat "$crt")" "$before"
  cp "$FERRY_HOME/pki/nodes/worker-1.crt" "$FERRY_HOME/pki/nodes/worker-2.crt"
  cp "$FERRY_HOME/pki/nodes/worker-1.key" "$FERRY_HOME/pki/nodes/worker-2.key"
  node_credential worker-2 >/dev/null
  is "one named for another node is signed again" \
    "$(openssl x509 -in "$FERRY_HOME/pki/nodes/worker-2.crt" -noout -subject -nameopt RFC2253 2>/dev/null)" \
    "subject=O=system:nodes,CN=system:node:worker-2"
  rm "$FERRY_HOME/pki/ca.key"
  # A subshell: node_credential says so with bad, which here is the counter.
  if (node_credential worker-3) >/dev/null 2>&1; then bad "no CA key, no certificate"
  else ok "no CA key, no certificate"; fi
  unset FERRY_HOME
  # The first node's is control-plane/pki.sh's, made once with the CA. A node
  # renamed since would present a name the Node authorizer grants nothing.
  PKI_DIR="$sandbox/pki" NODE_NAME=mac-a "$repo/control-plane/pki.sh" >/dev/null 2>&1
  admin="$(cat "$sandbox/pki/admin.crt")"
  PKI_DIR="$sandbox/pki" NODE_NAME=mac-b "$repo/control-plane/pki.sh" >/dev/null 2>&1
  is "pki.sh signs the first node's again for its new name" \
    "$(openssl x509 -in "$sandbox/pki/kubelet.crt" -noout -subject -nameopt RFC2253 2>/dev/null)" \
    "subject=O=system:nodes,CN=system:node:mac-b"
  is "  and leaves everything else it made" "$(cat "$sandbox/pki/admin.crt")" "$admin"
fi
echo

printf '\033[1m%s\033[0m\n' "nft runs by PATH inside a pod, which is how portmap runs it"
contains "a bundle wanting /lib's loader is repackaged, not kept" \
  "$(cat "$repo/guest/build-nft.sh")" "grep -qa '/.ferry/lib/ld-musl-aarch64.so.1'"
contains "and a release refuses one" \
  "$(cat "$repo/release/build.sh")" "grep -qa '/.ferry/lib/ld-musl-aarch64.so.1'"
if [ -f "$repo/guest/nft/nft" ]; then
  if grep -qa '/.ferry/lib/ld-musl-aarch64.so.1' "$repo/guest/nft/nft"; then
    ok "and this checkout's bundle names the loader it ships"
  else
    bad "and this checkout's bundle names the loader it ships"; echo "      run ./guest/build-nft.sh"
  fi
fi
echo

printf '\033[1m%s\033[0m\n' "CoreDNS stays on the address the kubelets were told"
contains "it is pinned to the first node" "$(cat "$repo/manifests/coredns.yaml")" 'kubernetes.io/hostname: "__DNS_NODE__"'
contains "and ferry says which node that is" "$(sed -n '/^install_dns()/,/^}/p' "$repo/ferry")" 's|__DNS_NODE__|$NODE_NAME|g'
echo

printf '\033[1m%s\033[0m\n' "ferry image build can package a macOS image"
# A darwin image is FROM macos + COPY, so it does not go through buildkit at
# all; the flag surface and the platform switch are checked here without a
# cluster. The layout itself is ferry-mkimage's own Go tests.
build_help="$("$repo/ferry" image build --help 2>&1)"
contains "the help offers --os darwin" "$build_help" "--os darwin"
darwin_ctx="$sandbox/darwin-ctx"; mkdir -p "$darwin_ctx"
printf 'FROM macos\nCOPY f /f\n' > "$darwin_ctx/Dockerfile"; echo x > "$darwin_ctx/f"
build_out="$("$repo/ferry" image build --os bogus "$darwin_ctx" 2>&1)"; build_rc=$?
is "an unknown --os is refused" "$build_rc" 2
contains "and it names the two it knows" "$build_out" "linux or darwin"
contains "ferry build compiles the darwin packager" \
  "$(sed -n '/^ferry_build_step()/,/^}/p' "$repo/ferry")" 'ferry-mkimage '
contains "  in a step ferry build runs" "$(sed -n '/^cmd_build()/,/^}/p' "$repo/ferry")" 'ferry_build_steps ferry-cri go'
contains "a darwin build refuses to run on ferry-cri, which is Linux" \
  "$(sed -n '/^ferry_image_build_darwin()/,/^}/p' "$repo/ferry")" "ferry-registry"
echo

printf '\033[1m%s\033[0m\n' "ferry image build --platform builds a multi-platform image"
# The socket points nowhere, so an accepted list stops at "ferry is not up"
# (rc 1) and a refused one before it (rc 2): nothing builds, even with a
# cluster up. The build itself is buildkit's.
contains "the help offers --platform" "$build_help" "--platform"
plat_ctx="$sandbox/plat-ctx"; mkdir -p "$plat_ctx"; printf 'FROM alpine\n' > "$plat_ctx/Dockerfile"
plat() { plat_out="$(FERRY_EXEC_SOCK="$sandbox/no-such.sock" "$repo/ferry" image build "$@" "$plat_ctx" 2>&1)"; plat_rc=$?; }
plat --platform linux/amd64
is "a build with nothing for linux/arm64 is refused when it would be loaded" "$plat_rc" 2
contains "  and it says how to build for elsewhere only" "$plat_out" "--no-load --export"
plat --platform amd64
is "a platform without an os is refused" "$plat_rc" 2
plat --platform windows/amd64
is "an os ferry cannot build is refused" "$plat_rc" 2
plat --platform darwin/amd64
is "darwin is darwin/arm64 only" "$plat_rc" 2
plat --platform linux/arm64,darwin/arm64
is "linux and darwin in one build are refused" "$plat_rc" 2
contains "  and it says to build each" "$plat_out" "--os darwin -f"
plat --platform linux/arm64 --os darwin
is "a --platform that contradicts --os is refused" "$plat_rc" 2
plat --platform ,
is "an empty --platform is refused" "$plat_rc" 2
plat --platform darwin/arm64 --os linux
is "darwin/arm64 is a darwin build" "$plat_rc" 2
contains "  so it contradicts --os linux" "$plat_out" "is a darwin build, but --os says linux"
plat --platform linux/amd64,linux/arm64
is "a list with linux/arm64 is accepted" "$plat_rc" 1
contains "  and stops only because ferry is not up" "$plat_out" "ferry is not up"
plat --platform linux/amd64 --no-load
is "an amd64-only build is accepted with --no-load" "$plat_rc" 1
plat --platform linux/amd64 --platform=linux/arm64/v8
is "a repeated --platform is accepted, in either spelling" "$plat_rc" 1
build_fn="$(sed -n '/^cmd_image_build()/,/^}/p' "$repo/ferry")"
contains "the list reaches buildkit as its platform option" "$build_fn" '--opt "platform=$platform_csv"'
contains "ferry-cri still loads linux/arm64 out of a multi-platform index" \
  "$(cat "$repo/ferry-cri/Sources/ferry-cri/ImageLayout.swift")" 'guard platform == NodeLayout.platform else { return nil }'
echo

printf '\033[1m%s\033[0m\n' "macOS pods run on this Mac's own node (no machines)"
# A ferry-macos-vm pod is a VM sandbox booted by ferry-cri on the host node, not
# a provisioned Machine: handler ferry-macos-vm, scheduled to vm-per-pod, no macOS
# NodePool. ferry passes the golden image to ferry-cri with --mac-image.
rc="$(cat "$repo/manifests/runtimeclasses.yaml")"
contains "ferry-macos-vm uses the host CRI handler" "$rc" "handler: ferry-macos-vm"
contains "and lands on the Mac's own node" "$rc" "nodeSelector: {ferry.dev/mode: vm-per-pod}"
lacks "no macOS NodePool ships" "$(ls "$repo/manifests/machines/karpenter")" "macos-vm-nodepool.yaml"
contains "ferry-cri serves the ferry-macos-vm handler" \
  "$(cat "$repo/ferry-cri/Sources/ferry-cri/RuntimeService.swift")" 'static let macosVM = "ferry-macos-vm"'
contains "ferry passes the golden image to ferry-cri" \
  "$(sed -n '/^mac_image_flag()/,/}/p' "$repo/ferry")" "--mac-image"
lacks "FERRY_MAC_SHARED is gone from ferry" "$(cat "$repo/ferry")" "FERRY_MAC_SHARED"
echo

printf '\033[1m%s\033[0m\n' "mac-image status reflects ferry-cri, not a nodepool"
# macOS pods run via ferry-cri, which takes --mac-image at launch; a bake done
# while ferry was up leaves the image cached but not in use until a restart. So
# status checks ferry-cri's own arguments, not machines.
mac_status_block="$(sed -n '/^cmd_mac_image_status()/,/^}/p' "$repo/ferry")"
contains "mac-image status checks ferry-cri has the image" \
  "$mac_status_block" "ferry-cri.pid"
contains "and tells the user to restart to pick up a later bake" \
  "$mac_status_block" "ferry down && ferry up"
status_block="$(sed -n '/^cmd_status()/,/^}/p' "$repo/ferry")"
contains "ferry status reports the image runs on this node" \
  "$status_block" "pods run on this node"
echo

printf '\033[1m%s\033[0m\n' "the golden image finds itself from its markers"
# resolve_mac_image / _version are the "finds itself" feature: they read the
# bundle and its sibling `version` marker out of FERRY_HOME/mac-image, so a plain
# `ferry up` (no env) discovers a baked image. Exercise them behaviorally through
# `ferry mac-image status` against a fabricated FERRY_HOME -- a source grep would
# pass even if the marker paths drifted apart from where bake writes them. No Mac
# or cluster needed (status tolerates a machined that is down).
mac_home="$sandbox/mac-home"
mkdir -p "$mac_home/mac-image/golden-node"
printf '26\n' > "$mac_home/mac-image/version"
mac_status() { env FERRY_HOME="$mac_home" FERRY_MAC_IMAGE= "$repo/ferry" mac-image status 2>&1; }
found="$(mac_status)"
contains "status reports the discovered golden-node bundle" \
  "$found" "$mac_home/mac-image/golden-node"
contains "and the macOS major read from the sibling version marker" \
  "$(printf '%s\n' "$found" | grep -E '^[[:space:]]*macOS[[:space:]]')" "26"
lacks "so the version is not unknown" "$found" "unknown"
echo

printf '\033[1m%s\033[0m\n' "release/cut.sh refuses the footguns and composes the steps"
# cut.sh is the one-command release path; its value is the guards it never skips.
# These assert the guards and the ordering by source, because the real thing
# tags and publishes -- not something a test should run. The guards are what
# stop a release going out from a worktree, off a stale or diverged main, or
# with a tag that does not match the tarball.
cut_src="$(cat "$repo/release/cut.sh")"
contains "it refuses a linked git worktree (no release artifacts there)" \
  "$cut_src" "linked git worktree"
contains "it requires being on main" "$cut_src" "not main"
contains "it refuses a dirty tree" "$cut_src" "tree is dirty"
contains "it fast-forwards main to origin before cutting" \
  "$cut_src" "merge --ff-only origin/main"
contains "it rebuilds binaries so they match the tag" "$cut_src" "ferry build"
cut_pkg_line="$(grep -n '"\$here/build.sh"' "$repo/release/cut.sh" | head -1 | cut -d: -f1)"
cut_tag_line="$(grep -n 'tag -a' "$repo/release/cut.sh" | head -1 | cut -d: -f1)"
is "it packages before tagging, so a failed build leaves no tag" \
  "$([ -n "$cut_pkg_line" ] && [ -n "$cut_tag_line" ] && [ "$cut_pkg_line" -lt "$cut_tag_line" ] && echo ok)" "ok"
contains "publishing is live only with --publish; otherwise a draft" \
  "$cut_src" 'publish_args+=(--publish)'
contains "and the README documents the one-command path" \
  "$(cat "$repo/README.md")" "./release/cut.sh --version"
echo

# --- named profiles ----------------------------------------------------------
#
# An installed release has no worktree to key on, so a second cluster is asked
# for by name: minikube's -p, kind's --name.
printf '\033[1m%s\033[0m\n' "ferry -p names a cluster"
pf="$sandbox/profiles-home"; mkdir -p "$pf"
pferry() { env -u FERRY_PROFILE HOME="$pf" "$release/ferry" "$@" 2>&1; }
contains "-p before the command selects it" "$(pferry -p demo profile)" "profile demo"
contains "--profile after it does too" "$(pferry profile --profile demo)" "profile demo"
contains "--profile=name as well" "$(pferry --profile=demo profile)" "profile demo"
contains "  with its own state directory" "$(pferry -p demo profile)" "$pf/.ferry-demo"
contains "  and its own API server port" "$(pferry -p demo profile)" ":7443"
is "a name that is not safe in a path is refused" "$(pferry -p ../x profile >/dev/null; echo $?)" 2
contains "-p with no name says so" "$(pferry profile -p)" "needs a name"
mkdir -p "$pf/.ferry" "$pf/.ferry-demo/etcd"; echo x > "$pf/.ferry-demo/admin.conf"
printf 'kubernetes=v1.37.0\n' > "$pf/.ferry-demo/version"
# What 'down --purge' leaves: certificates and admin.conf, no etcd, no version.
pferry -p wiped profile >/dev/null; mkdir -p "$pf/.ferry-wiped"; echo x > "$pf/.ferry-wiped/admin.conf"
ls_out="$(pferry profile ls)"
contains "profile ls lists the default cluster" "$ls_out" "default *"
contains "  and a named one, stopped, at its version" "$ls_out" "$(printf '%-26s %-10s %-10s' demo stopped v1.37.0)"
contains "  and one whose data was purged, as purged" "$ls_out" "$(printf '%-26s %-10s' wiped purged)"
pferry -p gone profile >/dev/null
lacks "  but not a registered name with no state left" "$(pferry profile ls)" "gone"

# profile rm: everything a profile owns goes, and its number is freed.
mkdir -p "$pf/.ferry-old/etcd" "$pf/Library/LaunchAgents"
echo x > "$pf/.ferry-old/admin.conf"
pferry -p old profile >/dev/null
touch "$pf/Library/LaunchAgents/dev.ferry.old.plist"
old_index="$(awk '$2 == "old" {print $1}' "$pf/.ferry-profiles")"
contains "profile rm asks before deleting" "$(echo n | pferry profile rm old)" "nothing deleted"
is "  and keeps everything when told no" "$([ -d "$pf/.ferry-old" ] && echo kept)" kept
rm_out="$(pferry profile rm old --yes)"
contains "profile rm --yes removes it" "$rm_out" "removed old"
is "  its state directory" "$([ -e "$pf/.ferry-old" ] && echo left || echo gone)" gone
is "  its login agent" "$([ -e "$pf/Library/LaunchAgents/dev.ferry.old.plist" ] && echo left || echo gone)" gone
is "  and its line in the register" "$(grep -c ' old$' "$pf/.ferry-profiles")" 0
is "  so the next new profile gets its number" \
  "$(pferry -p fresh profile >/dev/null; awk '$2 == "fresh" {print $1}' "$pf/.ferry-profiles")" "$old_index"
contains "the default cluster is not removed this way" "$(pferry profile rm default --yes)" "down --purge"
lacks "  and a name with a path in it is refused" "$(pferry profile rm ../x --yes)" "removed"
# A running profile is refused: an etcd pid that is alive (this shell's own).
mkdir -p "$pf/.ferry-busy"; echo $$ > "$pf/.ferry-busy/etcd.pid"; pferry -p busy profile >/dev/null
contains "a running profile is refused" "$(pferry profile rm busy --yes)" "busy is running"
is "  and left in place" "$([ -d "$pf/.ferry-busy" ] && echo kept)" kept
echo

printf '\033[1m%s\033[0m\n' "an installed release is the default cluster, even inside another git repository"
# Homebrew's prefix is a git checkout of Homebrew. The formula installs ferry
# at <prefix>/Cellar/ferry/<version>/libexec and runs it through the
# <prefix>/opt/ferry symlink. Asked from there, git answers the common dir
# relative (../../../../.git) and the git dir absolute, and ferry read the
# mismatch as a linked worktree named "libexec": every Homebrew install was a
# profile of that name, on shifted ports.
gx() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
brew_prefix="$sandbox/brew-prefix"; brew_home="$sandbox/brew-home"
mkdir -p "$brew_prefix/Cellar/ferry/9.9.9/libexec/lib" "$brew_prefix/opt" "$brew_home"
ln -s ../Cellar/ferry/9.9.9 "$brew_prefix/opt/ferry"
gx init "$brew_prefix"; touch "$brew_prefix/README"; gx -C "$brew_prefix" add README; gx -C "$brew_prefix" commit -m init
cp "$repo/ferry" "$brew_prefix/opt/ferry/libexec/ferry"; cp "$repo"/lib/*.sh "$brew_prefix/opt/ferry/libexec/lib/"
bferry() { env -u FERRY_PROFILE HOME="$brew_home" "$brew_prefix/opt/ferry/libexec/ferry" "$@" 2>&1; }
contains "a release inside Homebrew's repository is the default profile" "$(bferry profile)" "profile default"
contains "  with the default state directory" "$(bferry profile)" "$brew_home/.ferry"
mkdir -p "$brew_home/.ferry-libexec"; echo x > "$brew_home/.ferry-libexec/admin.conf"
contains "a cluster made under the old name keeps it, so an upgrade does not orphan it" \
  "$(bferry profile)" "profile libexec"
rm -rf "$brew_home/.ferry-libexec"
mkdir -p "$brew_home/.ferry-libexec"; echo worker > "$brew_home/.ferry-libexec/role"
contains "  and so does a worker that joined under it, which has no admin.conf" \
  "$(bferry profile)" "profile libexec"
rm -rf "$brew_home/.ferry-libexec"
contains "  and once that cluster is removed, the release is default again" "$(bferry profile)" "profile default"
# ferry's own checkout and its worktrees are unchanged: default, and the
# worktree's directory name.
co="$sandbox/ferry-co"; mkdir -p "$co/lib"
gx init "$co"; cp "$repo/ferry" "$co/ferry"; cp "$repo"/lib/*.sh "$co/lib/"
gx -C "$co" add -A; gx -C "$co" commit -m init
gx -C "$co" worktree add "$sandbox/my-feature" -b my-feature
coferry() { env -u FERRY_PROFILE HOME="$brew_home" "$@" profile 2>&1; }
contains "ferry's main checkout is the default profile" "$(coferry "$co/ferry")" "profile default"
contains "a linked worktree of it is named for its directory" "$(coferry "$sandbox/my-feature/ferry")" "profile my-feature"
echo

# --- update notice -----------------------------------------------------------
printf '\033[1m%s\033[0m\n' "a newer release is mentioned, and only then"
newer="$(sed -n '/^ferry_version_newer() {/,/^}/p' "$repo/ferry")"
vn() { bash -c "$newer"'; ferry_version_newer "$1" "$2" && echo yes || echo no' _ "$1" "$2"; }
is "v1.0.0 is newer than v0.16.0" "$(vn v1.0.0 v0.16.0)" yes
is "v0.16.0 is newer than v0.9.0, numerically" "$(vn v0.16.0 v0.9.0)" yes
is "v0.16.0 is not newer than itself" "$(vn v0.16.0 v0.16.0)" no
is "v0.15.2 is not newer than v0.16.0" "$(vn v0.15.2 v0.16.0)" no
un="$sandbox/update"; mkdir -p "$un/.ferry-dist"
# A fresh cache, so nothing is fetched. 'script' gives ferry a terminal: the
# notice is never printed into a pipe.
notice() { # cached-version [env...]
  echo "$1" > "$un/.ferry-dist/latest-release"; shift
  env -u FERRY_PROFILE HOME="$un" FERRY_RUN="$un/run" FERRY_HOME="$un/home" "$@" \
    script -q /dev/null "$release/ferry" status </dev/null 2>&1 | tr -d '\r'
}
contains "a newer release is announced on 'ferry status'" "$(notice v99.0.0)" "ferry v99.0.0 is out (this is v9.9.9)"
lacks "  but not the release already installed" "$(notice v9.9.9)" "is out"
lacks "  and not with FERRY_NO_UPDATE_CHECK=1" "$(notice v99.0.0 FERRY_NO_UPDATE_CHECK=1)" "is out"
lacks "  and never into a pipe" "$(echo v99.0.0 > "$un/.ferry-dist/latest-release"; env -u FERRY_PROFILE HOME="$un" FERRY_RUN="$un/run" FERRY_HOME="$un/home" "$release/ferry" status 2>&1)" "is out"
echo

# --- choosing the Kubernetes version ----------------------------------------
#
# The functions 'ferry up --kubernetes-version' runs, against a fake release
# that carries v1.37.0 and offers v1.34.0 as a download served from file://.
printf '\033[1m%s\033[0m\n' "ferry up --kubernetes-version"
kr="$sandbox/k8srel"; mkdir -p "$kr/lib" "$kr/dist" "$kr/home"
cp "$repo"/lib/*.sh "$kr/lib/"
printf 'ferry=v9.9.9\nkubernetes=v1.37.0\nkubernetes-available=v1.34.0 v1.37.0\n' > "$kr/VERSION"
fake_version() { # dir version -- a store entry ferry_version_complete accepts
  mkdir -p "$1"; for b in kubelet kube-apiserver kube-controller-manager kube-scheduler etcd ferry-proxyd; do
    printf '#!/bin/sh\necho %s %s\n' "$b" "$2" > "$1/$b"; chmod +x "$1/$b"; done
  printf 'kubernetes=%s\ncontrol-plane=%s\netcd=v3.6.5\n' "$2" "$2" > "$1/MANIFEST"
}
fake_version "$kr/bin/versions/v1.37.0" v1.37.0
bundle="ferry-v9.9.9-kubernetes-v1.34.0-darwin-arm64.tar.gz"
fake_version "$kr/stage/kubernetes-v1.34.0" v1.34.0
( cd "$kr/stage" && tar -czf "$kr/dist/$bundle" kubernetes-v1.34.0 && cd "$kr/dist" && shasum -a 256 "$bundle" > "$bundle.sha256" )
k8s_fns="$(for f in is_release ferry_release_version ferry_k8s_available ferry_resolve_k8s_version \
  ferry_fetch_k8s_version ferry_place_k8s_version ferry_other_release_stores ferry_copy_k8s_version \
  ferry_cluster_created ferry_ensure_k8s_version choose_cluster_version align_to_cluster_version; do
  awk -v f="$f() " 'index($0, f) == 1 {on=1} on {print} on && /^}/ {exit}' "$repo/ferry"; done)"
k8s() { # function args... -- run one of them as the fake release would ($KR: another release)
  local r="${KR:-$kr}"
  env FERRY_DOWNLOAD_BASE="file://$kr/dist" bash -c '
    here="$1"; FERRY_ROOT="$1"; FERRY_HOME="$2"; shift 2
    . "$here/lib/versions.sh"
    ok() { echo "ok: $1"; }; bad() { echo "bad: $1"; }; warn() { echo "warn: $1"; }
    eval "$K8S_FNS"; "$@"' _ "$r" "$r/home" "$@" 2>&1
}
export K8S_FNS="$k8s_fns"
is "a minor resolves to the patch the release offers" "$(k8s ferry_resolve_k8s_version v1.34)" "v1.34.0"
is "  'v' is optional" "$(k8s ferry_resolve_k8s_version 1.37)" "v1.37.0"
contains "a version the release does not offer is refused" "$(k8s ferry_resolve_k8s_version v1.36)" "available: v1.34.0 v1.37.0"
contains "  and so is an exact one it does not offer" "$(k8s ferry_resolve_k8s_version v1.34.5)" "does not offer Kubernetes v1.34.5"
out="$(k8s choose_cluster_version v1.34)"
contains "a new cluster at v1.34 downloads it" "$out" "ok: Kubernetes v1.34.0"
is "  into the store, complete" "$("$kr/bin/versions/v1.34.0/kubelet")" "kubelet v1.34.0"
contains "  and records it as the cluster's version" "$(cat "$kr/home/version")" "kubernetes=v1.34.0"
contains "a version chosen for a cluster that never started can be chosen again" \
  "$(k8s choose_cluster_version v1.37)" "will run Kubernetes v1.37.0"
is "  with no previous version left for rollback" "$([ -e "$kr/home/version.previous" ] && echo left || echo none)" none
k8s choose_cluster_version v1.34 >/dev/null
mkdir -p "$kr/home/etcd/member"   # what the control plane's first start leaves
contains "an existing cluster keeps its version" "$(k8s choose_cluster_version v1.37)" "already runs Kubernetes v1.34.0"
rm -rf "$kr/bin/versions/v1.34.0" "$kr/home/version" "$kr/home/etcd"
echo "0000000000000000000000000000000000000000000000000000000000000000  $bundle" > "$kr/dist/$bundle.sha256"
contains "a download that fails its checksum is refused" "$(k8s choose_cluster_version v1.34)" "checksum mismatch"
is "  and leaves nothing in the store" "$([ -e "$kr/bin/versions/v1.34.0" ] && echo left || echo clean)" clean
is "  and no version recorded" "$([ -e "$kr/home/version" ] && echo recorded || echo none)" none
lacks "the release's own Kubernetes needs no download" "$(k8s choose_cluster_version v1.37)" "downloading"
# After 'ferry upgrade' the new release may offer only a newer patch of the
# cluster's minor. The release that created the cluster still has it.
kd="$sandbox/k8sdist/versions"; kn="$kd/ferry-v9.9.10"; mkdir -p "$kn/lib" "$kn/home/etcd/member"
cp "$repo"/lib/*.sh "$kn/lib/"
printf 'ferry=v9.9.10\nkubernetes=v1.37.0\nkubernetes-available=v1.36.5 v1.37.0\n' > "$kn/VERSION"
fake_version "$kn/bin/versions/v1.37.0" v1.37.0
printf 'kubernetes=v1.36.4\ncontrol-plane=v1.36.4\netcd=v3.6.5\n' > "$kn/home/version"
out="$(KR="$kn" k8s align_to_cluster_version)"
contains "a release without the cluster's patch says what it offers instead" "$out" "offers: v1.36.5 v1.37.0"
lacks "  and does not suggest a build a release cannot run" "$out" "ferry build"
contains "  but a second cluster or a purge" "$out" "ferry down --purge"
fake_version "$kd/ferry-v9.9.9/bin/versions/v1.36.4" v1.36.4
out="$(KR="$kn" k8s align_to_cluster_version)"
contains "a release copies the cluster's version from the release that created it" "$out" "copying Kubernetes v1.36.4"
is "  into its own store, complete" "$("$kn/bin/versions/v1.36.4/kubelet")" "kubelet v1.36.4"
is "  and starts the cluster at it" "$(cat "$kn/bin/.active-version" 2>/dev/null)" "v1.36.4"
contains "the version a release carries is among those it offers" \
  " $(sed -n 's/^FERRY_RELEASE_K8S_VERSIONS="\(.*\)"$/\1/p' "$repo/lib/versions.sh") " \
  " $(sed -n 's/^FERRY_DEFAULT_K8S_VERSION="\(.*\)"$/\1/p' "$repo/lib/versions.sh") "
echo

# --- completion --------------------------------------------------------------
printf '\033[1m%s\033[0m\n' "ferry completion"
comp_dir="$sandbox/completion"; mkdir -p "$comp_dir"
"$repo/ferry" completion bash > "$comp_dir/ferry.bash"
"$repo/ferry" completion zsh > "$comp_dir/_ferry"
is "the bash script parses" "$(bash -n "$comp_dir/ferry.bash" 2>&1; echo $?)" 0
is "the zsh script parses" "$(zsh -n "$comp_dir/_ferry" 2>&1; echo $?)" 0
# Homebrew's generate_completions_from_executable fails the install on a
# non-zero exit, which the fish branch once had from a trailing '&&'.
for sh in zsh bash fish; do
  is "  'completion $sh' exits 0" "$("$repo/ferry" completion "$sh" >/dev/null 2>&1; echo $?)" 0
done
complete_bash() { # words... -> candidates
  bash -c 'source "$1"; shift; COMP_WORDS=("$@"); COMP_CWORD=$(( $# - 1 )); _ferry; echo "${COMPREPLY[*]}"' \
    _ "$comp_dir/ferry.bash" "$@"
}
is "commands complete" "$(complete_bash ferry up)" "up upgrade"
is "  after -p <name> too" "$(complete_bash ferry -p demo do)" "doctor down"
is "subcommands complete" "$(complete_bash ferry upgrade r)" "rollback"
is "log components complete" "$(complete_bash ferry logs ferry-cr)" "ferry-cri"
# Every command the dispatcher runs is one completion offers, so a new one
# cannot be added and left out.
dispatched="$(sed -n '/^case "\${1:-}" in$/,/^esac$/p' "$repo/ferry" | grep -oE '^  [a-z-]+(\|[a-z-]+)*\)' | tr -d ' )' | tr '|' '\n' | grep -v '^-' | sort -u)"
offered="$(sed -n 's/^FERRY_COMPLETE_COMMANDS="\(.*\)"$/\1/p' "$repo/ferry" | tr ' ' '\n' | sort -u)"
is "every dispatched command is completed" "$(comm -23 <(echo "$dispatched") <(echo "$offered") | tr '\n' ' ')" ""
echo

# --- the Homebrew formula ----------------------------------------------------
printf '\033[1m%s\033[0m\n' "release/homebrew.sh"
formula="$(FERRY_FORMULA_SHA256="$(printf '%064d' 0)" "$repo/release/homebrew.sh" v1.2.3 2>&1)"
contains "it names the release's tarball" "$formula" "releases/download/v1.2.3/ferry-v1.2.3-darwin-arm64.tar.gz"
contains "  at its version" "$formula" 'version "1.2.3"'
contains "it runs ferry through opt/, which survives brew upgrade" "$formula" 'exec "#{opt_libexec}/ferry"'
lacks "  rather than a symlink into the versioned Cellar" "$formula" "install_symlink"
contains "it installs shell completion" "$formula" 'generate_completions_from_executable(libexec/"ferry", "completion")'
if command -v ruby >/dev/null 2>&1; then
  is "it is valid Ruby" "$(echo "$formula" | ruby -c 2>&1)" "Syntax OK"
fi
is "a version that is not vX.Y.Z is refused" "$("$repo/release/homebrew.sh" 1.2 >/dev/null 2>&1; echo $?)" 2

# release/tap.sh, against an empty bare repository standing in for the tap.
# Its HEAD names master, as git init's default does on CI's runners: a clone of
# it checks nothing out, which made every run look like the first.
tapdir="$sandbox/tap.git"; git -c init.defaultBranch=master init --quiet --bare "$tapdir"
tap() { FERRY_TAP_REPO="$tapdir" FERRY_FORMULA_SHA256="$(printf '%064d' 0)" \
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t \
  "$repo/release/tap.sh" "$1" 2>&1; }
contains "tap.sh fills an empty tap" "$(tap v1.2.3)" "ferry 1.2.3"
is "  on main" "$(git --git-dir="$tapdir" log --format=%s main 2>/dev/null)" "ferry 1.2.3"
contains "  with the formula" "$(git --git-dir="$tapdir" show main:Formula/ferry.rb)" 'version "1.2.3"'
contains "  and a README" "$(git --git-dir="$tapdir" show main:README.md)" "brew install imaustink/ferry/ferry"
contains "the same version again changes nothing" "$(tap v1.2.3)" "already has ferry v1.2.3"
tap v1.2.4 >/dev/null
is "a new version is one more commit" "$(git --git-dir="$tapdir" rev-list --count main)" 2
contains "cut.sh updates the tap only for a live release" \
  "$(sed -n '/homebrew tap/,$p' "$repo/release/cut.sh")" 'if [ -n "$publish" ]; then'
echo

# --- logs --bundle -----------------------------------------------------------
printf '\033[1m%s\033[0m\n' "ferry logs --bundle"
lb="$sandbox/bundle"; mkdir -p "$lb/run/logs" "$lb/home/logs"
echo "cri says hello" > "$lb/run/logs/ferry-cri.log"
echo "etcd says hello" > "$lb/home/logs/etcd.log"
echo "secret" > "$lb/home/admin.conf"
bundle_out="$(cd "$lb" && env -u FERRY_PROFILE HOME="$lb" FERRY_PROFILE=bundletest FERRY_PROFILES="$lb/profiles" \
  FERRY_RUN="$lb/run" FERRY_HOME="$lb/home" "$repo/ferry" logs --bundle out.tgz 2>&1)"
contains "it says where it wrote the bundle" "$bundle_out" "$lb/out.tgz"
listing="$(tar -tzf "$lb/out.tgz" 2>/dev/null)"
contains "  with the runtime's logs" "$listing" "ferry-logs/logs/run/ferry-cri.log"
contains "  and the control plane's" "$listing" "ferry-logs/logs/state/etcd.log"
contains "  and ferry's own reports" "$listing" "ferry-logs/ferry-status.txt"
contains "  and says when the API server could not be asked" "$listing" "NOT-REACHABLE.txt"
lacks "  and never the admin credentials" "$listing" "admin.conf"
lacks "the reports carry no colour codes" "$(tar -xzOf "$lb/out.tgz" ferry-logs/ferry-version.txt)" $'\033['
echo

printf '\033[1m%s\033[0m\n' "ferry build runs its steps at once, and reports them in order"
# The real steps are compilers; these stand in for them. 'slow' finishes last
# but is named first, so its log must still come first; 'broken' fails, and
# 'after' -- named after it -- must still run rather than be abandoned.
eval "$(sed -n '/^ferry_build_steps()/,/^}/p' "$repo/ferry")"
steps="$sandbox/steps"; mkdir -p "$steps"
ferry_build_step() {
  case "$1" in
    slow) sleep 1; echo "slow's log" ;;
    broken) echo "broken's log"; return 3 ;;
    after) echo "after's log"; : > "$steps/after-ran" ;;
  esac
}
saved_ok="$(declare -f ok)"; saved_bad="$(declare -f bad)"
ok() { echo "OK $1"; }; bad() { echo "BAD $1"; }
s=$(date +%s)
out="$(TMPDIR="$steps" ferry_build_steps slow broken after 2>&1)"; rc=$?
took=$(( $(date +%s) - s ))
eval "$saved_ok"; eval "$saved_bad"
[ "$rc" -ne 0 ] && ok "a failed step fails the build" || bad "a failed step did not fail the build"
[ -f "$steps/after-ran" ] && ok "the steps after it still ran" || bad "a failure abandoned the steps after it"
first="$(echo "$out" | grep -n "slow's log" | cut -d: -f1)"; second="$(echo "$out" | grep -n "broken's log" | cut -d: -f1)"
[ -n "$first" ] && [ -n "$second" ] && [ "$first" -lt "$second" ] \
  && ok "logs print in the order the steps are named" || bad "logs printed out of order: $out"
contains "and the failure is named" "$out" "BAD the build failed: broken"
[ "$(ls "$steps" | grep -c '^ferry-build')" = 0 ] && ok "its logs are cleaned up" || bad "it left its logs behind"
rm -f "$steps/after-ran"
out="$(FERRY_BUILD_JOBS=1 TMPDIR="$steps" ferry_build_steps slow broken after 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && [ ! -f "$steps/after-ran" ] \
  && ok "FERRY_BUILD_JOBS=1 builds one at a time and stops at the first failure" \
  || bad "FERRY_BUILD_JOBS=1 did not stop at the failure"
[ "$took" -lt 3 ] && ok "they ran at once (${took}s for a 1s step)" || bad "they did not run at once (${took}s)"
unset -f ferry_build_step
echo

# --- ferry image ls / rm ------------------------------------------------------

printf '\033[1m%s\033[0m\n' "ferry image ls and rm cover every node, and rm fails closed"
# Two nodes (as with `ferry node add`) answering from canned listings, a stub
# ferry-registry that records what it is asked to remove, and a stub cluster.
# Each case runs in a subshell, so ferry's own ok/bad do not replace these.
img="$sandbox/image"; mkdir -p "$img/bin" "$img/registry"
echo '{}' > "$img/registry/index.json"
cat > "$img/bin/ferry-registry" <<'SH'
#!/bin/sh
# rm --store DIR NAME...: record and echo the names back as removed.
# tag --store DIR SRC DST: record it.
cmd="$1"; shift 3
case "$cmd" in
  rm) for n in "$@"; do echo "$n" >> "$FERRY_TEST_LOG"; echo "$n"; done ;;
  tag) echo "registry tag $*" >> "$FERRY_TEST_LOG"; [ -z "${FERRY_TEST_REG_NOTAG:-}" ] || exit 1 ;;
  *) echo "registry $cmd $*" >> "$FERRY_TEST_LOG" ;;
esac
SH
chmod +x "$img/bin/ferry-registry"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$img/exec.sock"
idA="sha256:aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111"
idB="sha256:bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222"
# FERRY_TEST_CLASH puts on node1 a different image whose ID starts as idA's.
idC="sha256:aaaa1111cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333"
idD="sha256:dddd4444dddd4444dddd4444dddd4444dddd4444dddd4444dddd4444dddd4444"
idP="sha256:9999999999999999999999999999999999999999999999999999999999999999"
image_case() { # script...
  (
    eval "$(sed -n '/^ok()/p; /^bad()/p; /^warn()/p' "$repo/ferry")"
    for fn in ferry_human_bytes ferry_cluster_images ferry_ref_forms ferry_registry_store ferry_image_listing \
              cmd_image_ls cmd_image_rm ferry_image_id_for ferry_image_names_for ferry_reference_in \
              ferry_normalize_ref ferry_machines_rm ferry_machine_select_rm ferry_machine_select_prune \
              ferry_machine_images ferry_machine_may_hold ferry_image_ls_machines cmd_image_prune \
              cmd_image_tag cmd_image_save cmd_image_pull; do
      eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
    done
    C_G=; C_R=; C_Y=; C_0=
    here="$img"; REGISTRY_DIR="$img/registry"; FERRY_EXEC_SOCK="$img/exec.sock"; FERRY_HOME="$img"
    export FERRY_TEST_LOG="$img/log"; : > "$FERRY_TEST_LOG"
    ferry_node_sockets() { echo node0; echo node1; }
    ferry_cri_op() { # socket json
      case "$2" in
        *'"op":"images"'*)
          if [ "$1" = node0 ]; then
            printf '%s\t100\t1000\t1\t\tdocker.io/library/app:v1,docker.io/library/app:v2\n' "$idA"
          else
            printf '%s\t100\t2000\t0\tdefault/web\tdocker.io/library/app:v1\n' "$idA"
            printf '%s\t50\t500\t0\t\tdocker.io/library/only:n1\n' "$idB"
            [ -z "${FERRY_TEST_CLASH:-}" ] || printf '%s\t10\t10\t0\t\tdocker.io/library/other:1\n' "$idC"
          fi ;;
        *'"op":"tagimage"'*)
          echo "tagimage $1 $2" >> "$FERRY_TEST_LOG"
          case "$1:$2" in
            node0:*'"image":"app:v1"'*) printf 'tagged\tdocker.io/library/app:prod\n' ;;
            *) printf 'error\tnot found: image\n' ;;
          esac ;;
        *'"op":"saveimage"'*)
          echo "saveimage $1 $2" >> "$FERRY_TEST_LOG"
          local path; path="$(printf '%s' "$2" | sed -n 's/.*"path":"\([^"]*\)".*/\1/p')"
          case "$1:$2" in
            node1:*only:n1*) mkdir -p "$path/blobs/sha256"; echo '{}' > "$path/oci-layout"; echo '{}' > "$path/index.json"
                             printf 'saved\tdocker.io/library/only:n1\n' ;;
            *) printf 'error\tnot found: image\n' ;;
          esac ;;
        *'"op":"pullimage"'*)
          echo "pullimage $1 $2" >> "$FERRY_TEST_LOG"; printf 'pulled\t%s\n' "$idB" ;;
        *'"op":"pruneimages"'*) printf 'freed\t0\n' ;;
        *'"op":"rmimage"'*)
          echo "rmimage $1 $2" >> "$FERRY_TEST_LOG"
          [ "$1" != "${FERRY_TEST_DOWN:-}" ] || return 1
          case "$1:$2" in
            *:*refused*) printf 'error\trefused:1 is in use by default/web; stop those pods or pass --force\n' ;;
            node1:*bbbb*) printf 'removed\tdeleted docker.io/library/only:n1\nfreed\t500\n' ;;
            *) printf 'error\tnot found: image\n' ;;
          esac ;;
      esac
    }
    ferry_cluster_images() { printf '%s\n' "${FERRY_TEST_REFS-docker.io/library/app:v2}" | ferry_ref_forms; }
    # Machines: FERRY_TEST_MACHINES names them, and every one answers ctr
    # with the listing below. kube answers nothing, so the kubelet's image
    # list rules no machine out.
    kube() { return 1; }
    ferry_machine_nodes() { [ -z "${FERRY_TEST_MACHINES:-}" ] || printf '%s\n' $FERRY_TEST_MACHINES; }
    ferry_machine_ctr() { # node images ls|rm ...
      echo "ctr $*" >> "$FERRY_TEST_LOG"
      [ "$1" != "${FERRY_TEST_MACHINE_DOWN:-}" ] || return 1
      case "$3" in
        ls) printf '%s\n' \
          "REF TYPE DIGEST SIZE PLATFORMS LABELS" \
          "docker.io/library/app:v1 application/vnd.oci.image.index.v1+json $idA 1.2 MiB linux/arm64 io.cri-containerd.image=managed" \
          "docker.io/library/app@$idA application/vnd.oci.image.index.v1+json $idA 1.2 MiB linux/arm64 io.cri-containerd.image=managed" \
          "sha256:cfa1cfa1 application/vnd.oci.image.index.v1+json $idA 1.2 MiB linux/arm64 io.cri-containerd.image=managed" \
          "docker.io/library/only:m1 application/vnd.oci.image.index.v1+json $idD 3 MiB linux/arm64 io.cri-containerd.image=managed" \
          "docker.io/library/only@$idD application/vnd.oci.image.index.v1+json $idD 3 MiB linux/arm64 io.cri-containerd.image=managed" \
          "sha256:cfd4cfd4 application/vnd.oci.image.index.v1+json $idD 3 MiB linux/arm64 io.cri-containerd.image=managed" \
          "registry.k8s.io/pause:3.10.2 application/vnd.oci.image.index.v1+json $idP 300 KiB linux/arm64 io.cri-containerd.image=managed,io.cri-containerd.pinned=pinned" ;;
      esac
    }
    eval "$*"
  )
}
out="$(image_case cmd_image_ls 2>&1)"
contains "ls shows an image only a second node has" "$out" "docker.io/library/only:n1"
contains "with the users from that node" "$out" "default/web"
contains "and sums its disk over the nodes" "$out" "3.0kB"
contains "and says the footer is for every node" "$out" "2 images, 3.5kB unpacked across 2 nodes"
is "ls -q gives each ID once" "$(image_case cmd_image_ls -q 2>&1)" "$(printf '%s\n%s' "$idA" "$idB")"

out="$(image_case 'ferry_cluster_images() { return 1; }; cmd_image_rm only:n1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm refuses when the API server cannot say what is used" "$out" "could not ask the API server"
contains "  and exits 1" "$out" "rc=1"
lacks "  without asking any node to remove anything" "$out" "rmimage"

out="$(image_case 'cmd_image_rm aaaa1111; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm by ID prefix checks the cluster by the image's names" "$out" "referenced in the cluster as docker.io/library/app:v2"
contains "  and exits 1" "$out" "rc=1"
lacks "  without removing it from any node" "$out" "rmimage"

out="$(image_case 'cmd_image_rm -f aaaa1111; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm -f by ID prefix skips the check" "$out" "rmimage node0"

out="$(image_case 'FERRY_TEST_CLASH=1; cmd_image_rm -f aaaa1111; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm -f of a prefix two nodes read as different images is refused" "$out" "matches 2 images"
contains "  and exits 1" "$out" "rc=1"
lacks "  without asking any node to remove anything" "$out" "rmimage"

out="$(image_case 'cmd_image_rm -f bbbb2222; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm -f by ID prefix sends the nodes the full ID" "$out" "\"image\":\"$idB\""

out="$(image_case 'FERRY_TEST_DOWN=node1; cmd_image_rm -f gone:1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm says so when a node does not answer" "$out" "a node did not answer (node1)"
contains "  and exits 1" "$out" "rc=1"
lacks "  and leaves the registry alone, since that node may hold it" "$(grep -v rmimage <<< "$out")" "gone:1 from"

out="$(image_case 'cmd_image_rm -f refused:1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm reports a node that refused" "$out" "is in use by default/web"
lacks "  and does not drop the typed name from the registry" "$(grep -v rmimage <<< "$out")" "refused:1 from"

out="$(image_case 'cmd_image_rm bbbb2222; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm of an unreferenced image by ID removes it" "$out" "rmimage node1"
contains "  and gives ferry-registry the names the node deleted" "$out" "removed docker.io/library/only:n1 from ferry-registry"
lacks "  not the ID that was typed" "$(grep -v rmimage <<< "$out")" "bbbb2222"
contains "  and succeeds" "$out" "rc=0"

out="$(image_case 'cmd_image_rm app:v1; cat "$FERRY_TEST_LOG"' 2>&1)"
lacks "rm of an unused name is not refused for another name of the same image" "$out" "referenced in the cluster"
contains "  and goes to the nodes" "$out" "rmimage node0"

out="$(image_case 'kubectl() { case "$*" in *replicasets*) printf "0\told:1\n2\tnew:1 init:1\n" ;; *) echo pod:1 ;; esac; }
  eval "$(sed -n "/^ferry_cluster_images()/,/^}/p" "$repo/ferry")"; ferry_cluster_images' 2>&1)"
is "the cluster's images count ReplicaSets that want pods, not old revisions" \
  "$(printf '%s' "$out" | tr '\n' ' ')" "init:1 new:1 pod:1"
out="$(image_case 'kubectl() { case "$*" in *replicasets*) ;; *) echo "pod:1 reg.io:5000/ns/app:v1@sha256:abc" ;; esac; }
  eval "$(sed -n "/^ferry_cluster_images()/,/^}/p" "$repo/ferry")"; ferry_cluster_images' 2>&1)"
is "the cluster's images give name:tag@digest also as name:tag and as name@digest, which is all a machine keeps" \
  "$(printf '%s' "$out" | tr '\n' ' ')" "pod:1 reg.io:5000/ns/app:v1 reg.io:5000/ns/app:v1@sha256:abc reg.io:5000/ns/app@sha256:abc"
echo

printf '\033[1m%s\033[0m\n' "machines' images are reached from a pod on each machine"
# The pod's image is the sandbox image every machine imports at boot, and that
# is pinned in the machine's containerd config; the two must be the same.
contains "the helper pod's image is the machine's sandbox image" \
  "$(cat "$repo/experiments/18-node-image/files/containerd-config.toml")" \
  "sandbox = '$(sed -n 's/^FERRY_MACHINE_SANDBOX_IMAGE="\${FERRY_MACHINE_SANDBOX_IMAGE:-\(.*\)}"$/\1/p' "$repo/ferry")'"
ctrpod="$(sed -n '/^ferry_machine_ctr()/,/^}/p' "$repo/ferry")"
contains "  ctr runs through the machine's own loader" "$ctrpod" "/host/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1"
contains "  against the machine's containerd, in the CRI's namespace" "$ctrpod" "/host/run/containerd/containerd.sock"
contains "  pinned to the machine" "$ctrpod" 'nodeName: $node'
ctr_case() { # ready phase -- runs ferry_machine_ctr against a stub kube, then prints its log
  (
    log="$sandbox/ctr-kube.log"; : > "$log"
    FERRY_MACHINE_SANDBOX_IMAGE=pause; FERRY_MACHINE_POD_START_TIMEOUT=0; FERRY_MACHINE_POD_RUN_TIMEOUT=0
    t_ready="$1" t_phase="$2"
    kube() {
      echo "kube $*" >> "$log"
      case "$*" in
        "get node "*) printf "%s" "$t_ready" ;;
        create*) cat >/dev/null; echo pod/ferry-ctr-x ;;
        *"get pod"*"phase"*) printf "%s" "$t_phase" ;;
      esac
    }
    sleep() { :; }
    eval "$ctrpod"
    ferry_machine_ctr m1 images ls; echo "rc=$?"; cat "$log"
  )
}
out="$(ctr_case False Pending)"
contains "the helper pod is not made on a machine that is not Ready" "$out" "machine m1 is not ready"
contains "  which fails" "$out" "rc=1"
lacks "  at once, without a pod" "$out" "kube create"
out="$(ctr_case True Pending)"
contains "a helper pod that does not start is given up on" "$out" "did not start in 0s"
contains "  which fails" "$out" "rc=1"
contains "  and deleted without waiting on a kubelet that may not answer" "$out" "delete pod ferry-ctr-x --grace-period=0 --force"
out="$(ctr_case True Running)"
contains "a helper pod that does not finish is given up on" "$out" "did not finish in 0s"
out="$(ctr_case True Succeeded)"
contains "a helper pod that finishes succeeds" "$out" "rc=0"
lacks "  and is deleted the usual way" "$out" "--force"

listing="$(printf '%s\t%s\t%s\n' \
  docker.io/library/app:v1 "$idA" 0  docker.io/library/app:v2 "$idA" 0 \
  "docker.io/library/app@$idA" "$idA" 0  sha256:cfa1 "$idA" 0 \
  docker.io/library/only:m1 "$idD" 0  "docker.io/library/only@$idD" "$idD" 0 \
  "quay.io/x/dangling@$idC" "$idC" 0  registry.k8s.io/pause:3.10.2 "$idP" 1)"
sel() { image_case "ferry_machine_select_rm $(printf '%q ' "$@") $(printf '%q' "$listing")"; }
is "rm of one of two tags on a machine takes that tag alone" "$(sel docker.io/library/app:v1 '')" "docker.io/library/app:v1"
is "rm of the last tag takes every record of the image" \
  "$(sel docker.io/library/only:m1 '' | tr '\n' ' ')" "docker.io/library/only:m1 docker.io/library/only@$idD "
is "rm by ID takes every record of the image" "$(sel '' aaaa1111aaaa | grep -c .)" "4"
contains "rm of a prefix two images share is refused" "$(sel '' aaaa1111)" "matches 2 images"
contains "rm of the sandbox image is refused" "$(sel registry.k8s.io/pause:3.10.2 '')" "sandbox image"
is "rm of what a machine does not have takes nothing" "$(sel docker.io/library/nope:1 '')" ""
prune_sel() { image_case "ferry_machine_select_prune $1 $(printf '%q' "$2") $(printf '%q' "$listing")" | cut -f1 | sort -u | tr '\n' ' '; }
is "prune on a machine takes images with no tag" "$(prune_sel 0 '')" "sha256:aaaa1111cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333 "
is "prune -a takes every image the cluster does not reference, never the sandbox" \
  "$(prune_sel 1 docker.io/library/app:v2)" "docker.io/library/only:m1 sha256:aaaa1111cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333cccc3333 "
pinned="$(image_case 'printf "%s\n" "quay.io/x/dangling:v1@'"$idC"'" | ferry_ref_forms | while read -r r; do ferry_normalize_ref "$r"; done')"
is "prune on a machine keeps an image a pod pins as name:tag@digest, which the machine holds as name@digest" \
  "$(prune_sel 0 "$pinned")" ""
lacks "  and so does prune -a" "$(prune_sel 1 "$pinned")" "sha256:aaaa1111cccc"

out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS=; cmd_image_rm only:m1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm reaches an image only a machine has" "$out" "ctr m1 images rm --sync docker.io/library/only:m1 docker.io/library/only@$idD sha256:cfd4cfd4"
contains "  says so" "$out" "removed docker.io/library/only:m1 (machine m1)"
contains "  and drops the name from ferry-registry, which machines pull from" "$out" "removed docker.io/library/only:m1 from ferry-registry"
contains "  and succeeds" "$out" "rc=0"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_MACHINE_DOWN=m1; FERRY_TEST_REFS=; cmd_image_rm only:m1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm says when a machine cannot be asked" "$out" "could not list the images on machine m1"
contains "  and exits 1" "$out" "rc=1"
lacks "  and leaves ferry-registry alone" "$out" "from ferry-registry"
out="$(image_case 'FERRY_TEST_MACHINES=m1; cmd_image_rm -f aaaa1111; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm by ID reaches machines by the same ID" "$out" "ctr m1 images rm --sync docker.io/library/app:v1 docker.io/library/app@$idA sha256:cfa1cfa1"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS=docker.io/library/only:m1; cmd_image_rm dddd4444; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm by ID of an image only a machine has checks the cluster by its names there" "$out" \
  "dddd4444 is referenced in the cluster as docker.io/library/only:m1; delete what uses it first, or pass -f (machine m1)"
contains "  and exits 1" "$out" "rc=1"
lacks "  without removing it from the machine" "$out" "images rm"
lacks "  or from ferry-registry" "$out" "from ferry-registry"
lacks "  and does not call it missing" "$out" "no such image"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS=docker.io/library/only:m1; cmd_image_rm -f dddd4444; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm -f by ID removes it from the machine anyway" "$out" "ctr m1 images rm --sync docker.io/library/only:m1"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS="only@'"$idD"'"; cmd_image_rm only:m1; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm of a machine's last tag is refused when a pod pins the image by digest" "$out" "as docker.io/library/only@$idD"
lacks "  and removes nothing there" "$out" "images rm"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS="only:m1@'"$idD"'"; cmd_image_rm dddd4444; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "rm by ID on a machine is refused when a pod pins the image as name:tag@digest" "$out" "referenced in the cluster"
contains "  and exits 1" "$out" "rc=1"
lacks "  and removes nothing there" "$out" "images rm"

out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_REFS=docker.io/library/app:v1; cmd_image_prune -a -f; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "prune -a reaches machines" "$out" "removed docker.io/library/only:m1 (machine m1)"
lacks "  and keeps what the cluster references there" "$(grep 'images rm' <<< "$out")" "app:v1"
lacks "  and the sandbox image" "$(grep 'images rm' <<< "$out")" "pause"
out="$(image_case 'FERRY_TEST_MACHINES=m1; FERRY_TEST_MACHINE_DOWN=m1; FERRY_TEST_REFS=; cmd_image_prune -a -f; echo "rc=$?"' 2>&1)"
contains "prune says when a machine cannot be asked" "$out" "could not list the images on machine m1"
contains "  and exits 1" "$out" "rc=1"
echo

printf '\033[1m%s\033[0m\n' "ferry image tag, save and pull"
out="$(image_case 'cmd_image_tag app:v1 app:prod; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "tag asks every node" "$out" "tagimage node1"
contains "  and ferry-registry, for machines" "$out" "registry tag app:v1 app:prod"
contains "  and says what it tagged" "$out" "tagged docker.io/library/app:prod"
contains "  and succeeds where one node has it" "$out" "rc=0"
out="$(image_case 'export FERRY_TEST_REG_NOTAG=1; cmd_image_tag app:v1 app:prod; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "tag drops an older target from ferry-registry when the registry lacks the source" "$out" "removed the older app:prod from ferry-registry"
contains "  and says machines do not get it" "$out" "ferry-registry does not hold app:v1"
contains "  and still tags the nodes" "$out" "tagged docker.io/library/app:prod"
out="$(image_case 'rm -f "$REGISTRY_DIR/index.json"; cmd_image_tag nope:1 x:1; echo "rc=$?"' 2>&1)"
contains "tag of an image nowhere fails" "$out" "no such image: nope:1"
contains "  with 1" "$out" "rc=1"
out="$(image_case 'cmd_image_tag app:v1 "bad name"; echo "rc=$?"' 2>&1)"
contains "tag refuses a target that is not a name" "$out" "rc=2"

out="$(image_case 'cmd_image_save -o "$img/out/only.tar" only:n1; echo "rc=$?"; tar -tf "$img/out/only.tar"' 2>&1)"
contains "save asks the nodes until one has it" "$out" "saved docker.io/library/only:n1"
contains "  and writes an OCI archive" "$out" "./index.json"
contains "  and succeeds" "$out" "rc=0"
is "  leaving nothing in \$TMPDIR" "$(ls "${TMPDIR:-/tmp}" | grep -c '^ferry-save\.' || true)" "0"
out="$(image_case 'cmd_image_save -o "$img/out/x.tar" nope:1; echo "rc=$?"; ls "$img/out"' 2>&1)"
contains "save of an image no node has fails" "$out" "no such image on this Mac's nodes: nope:1"
lacks "  and writes nothing" "$out" "x.tar"
is "save -o - keeps its errors out of the archive" "$(image_case 'cmd_image_save -o - nope:1' 2>/dev/null)" ""

out="$(image_case 'cmd_image_pull busybox:1.36; echo "rc=$?"; cat "$FERRY_TEST_LOG"' 2>&1)"
contains "pull pulls on every node" "$out" 'pullimage node1 {"op":"pullimage","image":"busybox:1.36"}'
contains "  and says so" "$out" "pulled busybox:1.36"

out="$( (
  set -u
  eval "$(sed -n '/^ok()/p; /^bad()/p' "$repo/ferry")"; C_G=; C_R=; C_0=
  eval "$(sed -n '/^cmd_image_cache()/,/^}/p' "$repo/ferry")"
  ferry_builder_answers() { :; }
  ferry_buildctl() { echo "buildctl $*" >&2; echo "Total: 1.5GB"; }
  cmd_image_cache prune; echo "rc=$?"
) 2>&1)"
contains "cache prune with no flags runs under set -u" "$out" "build cache pruned, 1.5GB freed"
lacks "  with no unbound array" "$out" "unbound"
echo

printf '\033[1m%s\033[0m\n' "ferry profile prune removes only profiles with no cluster"
home="$sandbox/home"; mkdir -p "$home/.ferry-live/etcd" "$home/.ferry-gone" "$home/.ferry-blank" "$home/.ferry-me"
: > "$home/.ferry-gone/admin.conf"
printf '1 live\n2 gone\n3 blank\n4 ghost\n5 me\n' > "$sandbox/profiles"
out="$(
  eval "$(sed -n '/^ok()/p; /^bad()/p; /^warn()/p' "$repo/ferry")"
  for fn in ferry_profile_status ferry_profile_prunable cmd_profile_prune; do
    eval "$(sed -n "/^$fn()/,/^}/p" "$repo/ferry")"
  done
  HOME="$home"; FERRY_PROFILES="$sandbox/profiles"; PROFILE=me
  cmd_profile_rm() { echo "profile rm $*"; }
  cmd_profile_prune < /dev/null; echo "--"; cmd_profile_prune --yes
)"
contains "it lists a purged profile" "$out" "gone"
contains "  one never started" "$out" "blank"
contains "  and a register entry with nothing on disk" "$out" "ghost"
lacks "  not a stopped cluster" "$(grep -v '^profile rm' <<< "$out")" "live"
contains "without --yes and no terminal, it removes nothing" "$(sed -n '1,/^--$/p' <<< "$out")" "Nothing removed"
is "with --yes it removes those, and not this profile" "$(grep '^profile rm' <<< "$out")" "profile rm --yes gone blank ghost"
echo

printf '\033[1m%s\033[0m\n' "$pass passed$([ "$fail" -gt 0 ] && echo ", $fail failed")"
[ "$fail" -eq 0 ]
