// ferry-cri: a CRI runtime that gives every pod its own virtual machine.

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2

// Unbuffered: this process can be killed by the VM subsystem, and a buffered
// stdout would discard exactly the log that says how far it got.
setvbuf(stdout, nil, _IONBF, 0)

// A task scheduled on an event loop that has shut down is, by default, a
// printed line and a dropped closure -- whoever was waiting on it waits
// forever. That is how a stress run ended: the same NIO error 534 times, and
// then a dead runtime. Strict mode makes it a crash instead: pods no
// longer shut down loops anyone else uses (see PodRuntime.eventLoops), so the
// only way left to reach this is a runtime that is already broken, and a
// process that exits non-zero is one a supervisor can restart. Set before any
// event loop exists; an explicit SWIFTNIO_STRICT from the environment wins.
setenv("SWIFTNIO_STRICT", "1", 0)

// Every pod is a VM, and every VM holds descriptors on the host: vsock
// connections to its agent, one per stdio stream, virtiofs and vmnet handles.
// The inherited soft limit is often 256, which fourteen pods can exhaust, and
// what that looks like from inside is process launches failing for no stated
// reason. Raised to what the hard limit and the kernel allow.
raiseDescriptorLimit()

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String, _ fallback: String) -> String {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return fallback }
    return args[i + 1]
}

// A hardware smoke test for the darwin VM sandbox, off the CRI path: boot a
// guest from a golden bundle, run a command in it over the agent, and print what
// came back. This is how the DarwinSandbox boot/agent/exec path is exercised on
// a real Mac (a golden image and the virtualization entitlement, which the CRI
// server cannot get in CI).
//
//   ferry-cri darwin-smoke <golden-bundle> [command...]   (default: sw_vers)
//   ferry-cri darwin-smoke <golden-bundle> --chroot <root> [command...]
if args.first == "darwin-smoke" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ferry-cri darwin-smoke <golden-bundle> [--chroot <root>] [command...]\n".data(using: .utf8)!)
        exit(2)
    }
    let golden = args[1]
    var rest = Array(args.dropFirst(2))
    var chroot: String?
    if rest.first == "--chroot", rest.count >= 2 { chroot = rest[1]; rest = Array(rest.dropFirst(2)) }
    // --scriptfile <host path>: run the file's contents as /bin/sh in the guest,
    // for debugging multi-step guest work without a complex host command line.
    var cmd: [String]
    if rest.first == "--scriptfile", rest.count >= 2 {
        let script = (try? String(contentsOfFile: rest[1], encoding: .utf8)) ?? ""
        cmd = ["/bin/sh", "-c", script]
    } else {
        cmd = rest.isEmpty ? ["/usr/bin/sw_vers"] : rest
    }
    let work = URL(filePath: NSTemporaryDirectory()).appendingPathComponent("ferry-darwin-smoke-\(UUID().uuidString)")
    let sb = DarwinSandbox(id: "smoke", golden: URL(filePath: golden), workDir: work,
                           cpus: 4, memoryBytes: 4 << 30)
    func ms(_ s: Date) -> String { String(format: "%.2fs", Date().timeIntervalSince(s)) }
    do {
        let t0 = Date()
        FileHandle.standardError.write("==> cloning + booting \(golden)\n".data(using: .utf8)!)
        try await sb.boot()
        FileHandle.standardError.write("==> ready to run a container in \(ms(t0)) (clone + boot + agent)\n".data(using: .utf8)!)
        let tExec = Date()
        let (code, out, err) = try await sb.exec(DarwinRunRequest(argv: cmd, chroot: chroot))
        FileHandle.standardOutput.write(out)
        if !err.isEmpty { FileHandle.standardError.write(err) }
        FileHandle.standardError.write("==> command ran in \(ms(tExec)); exit \(code); total to result \(ms(t0))\n".data(using: .utf8)!)
        await sb.shutdown()
        FileHandle.standardError.write("==> torn down; whole cycle \(ms(t0))\n".data(using: .utf8)!)
        exit(code == 0 ? 0 : 1)
    } catch {
        FileHandle.standardError.write("darwin-smoke failed: \(error)\n".data(using: .utf8)!)
        await sb.shutdown()
        exit(1)
    }
}

let socketPath = option("--endpoint", "/tmp/ferry-cri.sock")
let execSocketPath = option("--exec-socket", "/tmp/ferry-exec.sock")
let streamerControl = option("--streamer-control", "/tmp/ferry-streamer.sock")
let config = RuntimeConfig(
    stateDir: URL(filePath: option("--state", "/tmp/ferry-cri")),
    kernelPath: option("--kernel", "experiments/03-vm-ceiling/assets/vmlinux-arm64"),
    podSubnet: option("--pod-subnet", "192.168.66.1/24"),
    networkOwnerSocket: {
        let path = option("--network-owner", "")
        return path.isEmpty ? nil : path
    }(),
    loopHelper: {
        let path = option("--loop-helper", "")
        return path.isEmpty ? nil : path
    }(),
    snapshotsDir: {
        let path = option("--snapshots", "")
        return path.isEmpty ? nil : URL(filePath: path)
    }(),
    initImage: option("--init-image", "ghcr.io/apple/containerization/vminit:0.57.0"),
    defaultCPUs: Int(option("--pod-cpus", "2")) ?? 2,
    defaultMemoryBytes: (UInt64(option("--pod-memory-mib", "512")) ?? 512) * 1024 * 1024,
    nftBundlePath: {
        let path = option("--nft-bundle", "")
        return path.isEmpty ? nil : path
    }(),
    proxydSocket: {
        let path = option("--proxyd-socket", "")
        return path.isEmpty ? nil : path
    }(),
    netpolSocket: {
        let path = option("--netpol-socket", "")
        return path.isEmpty ? nil : path
    }(),
    gpudSocket: {
        let path = option("--gpud-socket", "")
        return path.isEmpty ? nil : path
    }(),
    clusterCIDR: {
        let cidr = option("--cluster-cidr", "")
        return cidr.isEmpty ? nil : cidr
    }(),
    nodeIndex: Int(option("--node-index", "0")) ?? 0,
    relayPort: UInt16(option("--relay-port", "0")) ?? 0,
    peers: {
        let list = option("--peers", "")
        return list.isEmpty ? [] : list.split(separator: ",").map(String.init)
    }(),
    peersFile: {
        let path = option("--peers-file", "")
        return path.isEmpty ? nil : path
    }(),
    relayEndpoint: {
        let endpoint = option("--relay-endpoint", "")
        return endpoint.isEmpty ? nil : endpoint
    }(),
    machineSwitch: {
        let endpoint = option("--machine-switch", "")
        return endpoint.isEmpty ? nil : endpoint
    }(),
    cniBinary: {
        let path = option("--cni", "")
        return path.isEmpty ? nil : path
    }(),
    cniConflist: {
        let path = option("--cni-conflist", "")
        return path.isEmpty ? nil : path
    }(),
    cniHostPlugins: {
        let path = option("--cni-host-plugins", "")
        return path.isEmpty ? nil : path
    }(),
    cniGuestPlugins: {
        let path = option("--cni-guest-plugins", "")
        return path.isEmpty ? nil : path
    }(),
    execSocket: execSocketPath,
    extraKernelArgs: option("--kernel-args", "").split(separator: " ").map(String.init),
    podReadAheadKB: ReadAhead.parse(option("--pod-read-ahead-kb", "")) ?? ReadAhead.defaultKB,
    hostPaths: HostPathPolicy(
        kubeletRoot: { let p = option("--kubelet-root", ""); return p.isEmpty ? nil : p }(),
        storageRoot: { let p = option("--storage-root", ""); return p.isEmpty ? nil : p }(),
        claimsRoot: { let p = option("--claims-root", ""); return p.isEmpty ? nil : p }(),
        ownerRoots: option("--host-path-roots", "").split(separator: ":").map(String.init))
)

guard FileManager.default.fileExists(atPath: config.kernelPath) else {
    FileHandle.standardError.write(
        "no kernel at \(config.kernelPath); run experiments/03-vm-ceiling/fetch-kernel.sh\n".data(using: .utf8)!)
    exit(1)
}

let runtimeVersion = FerryVersion.resolve()

print("==> ferry-cri \(runtimeVersion)")
print("    endpoint  unix://\(socketPath)")
print("    state     \(config.stateDir.path())")
print("    kernel    \(config.kernelPath)")
print("    pod size  \(config.defaultCPUs) cpu, \(config.defaultMemoryBytes / 1024 / 1024) MiB")
if args.first == "builder" {
    // One container, no volumes; see Builder.swift.
} else if config.hostPaths.kubeletRoot == nil {
    print("    host mounts NONE: started without --kubelet-root, so every pod will fail to start")
} else {
    let offered = config.hostPaths.ownerRoots
    print("    hostPath  \(offered.isEmpty ? "none offered" : offered.joined(separator: ", "))")
    for ignored in config.hostPaths.ignoredRoots {
        print("    hostPath  NOT offering \(ignored)")
    }
}

let runtime = try PodRuntime(config: config)
// The builder has no pod spec to read; see Builder.swift.
if args.first != "builder" { await runtime.setStreamer(StreamerClient(socketPath: streamerControl)) }
do {
    try await runtime.prepare()
} catch {
    FileHandle.standardError.write("failed to prepare runtime: \(error)\n".data(using: .utf8)!)
    exit(1)
}
print("    network   \(await runtime.subnet), gateway \(await runtime.gateway)")

// The image builder alone, for `ferry image build` with no cluster up. See
// Builder.swift.
if args.first == "builder" {
    await StandaloneBuilder.run(runtime: runtime, stateDir: config.stateDir,
                                image: option("--builder-image", "moby/buildkit:v0.29.0"),
                                certs: option("--builder-certs", ""),
                                addressFile: option("--builder-address-file", ""),
                                dns: option("--builder-dns", "").split(separator: " ").map(String.init),
                                kubeletRoot: config.hostPaths.kubeletRoot,
                                idle: (Int(option("--builder-idle-minutes", "0")) ?? 0) > 0
                                    ? .seconds(60 * (Int(option("--builder-idle-minutes", "0")) ?? 0)) : nil)
}

// The darwin side: macOS VM sandboxes on this host (docs/design/macos-cri-sandbox.md).
// --mac-image is the golden bundle every sandbox is cloned from; without it,
// ferry-macos-vm pods are unavailable and only Linux pods run. Built after the
// runtime is prepared so it can share the same pod-network fabric (the L2 switch
// and cluster addressing), which is how a macOS pod reaches every other pod.
let macImage = option("--mac-image", "")
let darwinFabric = await runtime.darwinFabric()
let darwinRuntime = DarwinRuntime(config: DarwinRuntime.Config(
    golden: macImage.isEmpty ? nil : macImage,
    stateDir: config.stateDir,
    // A macOS guest needs 4 GiB to install and touches all it is given; size a
    // sandbox at a darwin-sane floor above the Linux pod default.
    defaultCPUs: max(4, config.defaultCPUs),
    defaultMemoryBytes: max(4 << 30, config.defaultMemoryBytes),
    maxGuests: Int(option("--max-mac-guests", "2")) ?? 2,
    // The node's advertised address (host of --relay-endpoint, e.g. 192.168.1.29):
    // the fallback macOS pod IP when there is no fabric, so a sandbox still reports
    // an address the kubelet accepts. Falls back to --node-ip if given.
    nodeIP: {
        let explicit = option("--node-ip", "")
        if !explicit.isEmpty { return explicit }
        let endpoint = option("--relay-endpoint", "")
        return endpoint.split(separator: ":").first.map(String.init) ?? ""
    }(),
    fabric: darwinFabric,
    // The cluster's ClusterIP range, so a macOS pod routes it to the host-side
    // Service DNAT. Defaults to the ferry control-plane default when unset.
    serviceCIDR: darwinFabric == nil ? "" : option("--service-cidr", "10.96.0.0/16"),
    // The interactive guest agent binary (kubectl exec -i/-it). Defaults to
    // ferry-macagent-i next to the ferry-cri executable; nil if not present.
    interactiveAgent: {
        let explicit = option("--interactive-agent", "")
        let path = explicit.isEmpty
            ? URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("ferry-macagent-i").path()
            : explicit
        return FileManager.default.contents(atPath: path)
    }(),
    // The search-list DNS forwarder binary, beside the ferry-cri executable.
    dnsForwarder: {
        let explicit = option("--dns-forwarder", "")
        let path = explicit.isEmpty
            ? URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
                .appendingPathComponent("ferry-macdns").path()
            : explicit
        return FileManager.default.contents(atPath: path)
    }()))
if !macImage.isEmpty { print("    mac image \(macImage)") }
if let f = darwinFabric { print("    mac net   \(f.macSlice) on the pod switch") }

// kubectl exec arrives over SPDY, which ferry-streamer terminates; it reaches
// pods through this socket.
let execServer = ExecServer(path: execSocketPath, runtime: runtime, darwin: darwinRuntime)
do {
    try execServer.start()
    print("    exec      unix://\(execSocketPath)")
} catch {
    print("    exec      unavailable: \(error)")
}

try? FileManager.default.removeItem(atPath: socketPath)
// The kubelet's PINGs need a raised flood limit; see CRITransport.swift.
let server = GRPCServer(
    transport: .http2NIOPosix(
        address: .unixDomainSocket(path: socketPath),
        transportSecurity: .plaintext,
        config: CRITransport.config
    ),
    services: [
        FerryRuntimeService(runtime: runtime, version: runtimeVersion,
                            streamer: StreamerClient(socketPath: streamerControl),
                            darwin: darwinRuntime),
        FerryImageService(runtime: runtime, darwin: darwinRuntime),
    ]
)

// Shut down cleanly on signal. A ferry-cri that is simply killed leaves its
// pods running and its vmnet network claimed, and the next process to ask for
// the same subnet is refused.
//
// The handler is built by `onShutdownSignal` rather than written here, and that
// is not tidiness: a closure written in top-level code inherits `@MainActor`,
// dispatch calls signal handlers off the main queue, and Swift traps on the
// isolation check. This handler used to crash on every SIGTERM without ever
// reaching its first line. See Shutdown.swift.
//
// beginGracefulShutdown is part of that, and not decoration: the kubelet is
// very likely mid-RPC when `ferry down` arrives, and without it those calls are
// cut by exit(0) and the kubelet sees a connection reset where it should have
// seen an answer.
let shutdownSocketPath = socketPath
let shutdownSignals = onShutdownSignal {
    shutdownRequested.store(true, ordering: .sequentiallyConsistent)
    Task.detached {
        announce("\n==> stopping pods and releasing the pod network")
        await runtime.shutdown()
        server.beginGracefulShutdown()
        try? FileManager.default.removeItem(atPath: shutdownSocketPath)
        announce("==> stopped")
        exit(0)
    }
}
_ = shutdownSignals

if config.nftBundlePath != nil, let proxyd = config.proxydSocket {
    print("    services  kube-proxy rules applied in-guest (from \(proxyd))")
    // Poll rather than subscribe: the ruleset is small, changes are rare, and
    // this keeps ferry-cri free of an API client of its own.
    // Service rules follow the cluster rather than a clock: each pass asks
    // ferry-proxyd for something newer than it last saw, and ferry-proxyd holds
    // the request until a Service actually changes. The only sleeping is a
    // backoff for when ferry-proxyd is not up yet.
    //
    // The fetch runs on a thread of its own rather than on the runtime actor.
    // It blocks for as long as the cluster is quiet, and the actor has pods to
    // start and stop in the meantime.
    // NetworkPolicy, one pod at a time. Same bargain as the Service ruleset: ask
    // for something newer than what we have and be held until there is some.
    if let netpol = runtime.netpolClient {
        Task {
            while true {
                let seen = await runtime.seenPolicyGeneration()
                guard let next = try? await fetchRuleset(netpol, after: seen, path: "/rules") else {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                let doc = String(data: next.body, encoding: .utf8) ?? ""
                await runtime.applyPolicies(doc, generation: next.generation)
                // The macOS pods can't load the nft policy (no Linux kernel);
                // ferry-cri translates each one's ingress section to pf in-guest.
                await darwinRuntime.applyPolicies(doc)
            }
        }
    }

    if let proxyd = runtime.proxydClient {
        Task {
            if let first = try? await fetchRuleset(proxyd, after: nil) {
                await runtime.cacheRuleset(first.body, generation: first.generation)
                // The macOS pods can't load kube-proxy's nft rules (no Linux
                // kernel); ferry-cri DNATs their ClusterIP traffic host-side from
                // the same ruleset (MacServiceNAT).
                await darwinRuntime.applyServiceRules(String(decoding: first.body, as: UTF8.self))
            }
            while true {
                let seen = await runtime.seenGeneration()
                guard let next = try? await fetchRuleset(proxyd, after: seen) else {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                await runtime.applyRuleset(next.body, generation: next.generation)
                await darwinRuntime.applyServiceRules(String(decoding: next.body, as: UTF8.self))
            }
        }
    }
}

/// Fetches a ruleset off the calling actor, because the read blocks until
/// ferry-proxyd has something to say.
func fetchRuleset(_ proxyd: StreamerClient, after generation: UInt64?,
                  path: String = "/ruleset") async throws -> StreamerClient.Ruleset {
    try await Task.detached(priority: .utility) {
        try proxyd.ruleset(after: generation, path: path)
    }.value
}

print("    serving")
// serve() only returns when the server stops, and the one intended way to stop
// it is the signal handler above, which exits on its own. Anything else --
// the transport failing, its listener closing underneath it -- leaves a process
// that looks alive to its supervisor and answers nothing, so it exits non-zero
// to be restarted rather than lingering.
do {
    try await server.serve()
    if !shutdownRequested.load(ordering: .sequentiallyConsistent) {
        announce("ferry-cri: the CRI server stopped unexpectedly; exiting")
        exit(1)
    }
} catch {
    if !shutdownRequested.load(ordering: .sequentiallyConsistent) {
        announce("ferry-cri: the CRI server failed: \(error); exiting")
        exit(1)
    }
}
// A requested stop: the signal handler is still stopping pods and exits 0 when
// it is done, so this waits for it rather than cutting it short.
while true { try? await Task.sleep(for: .seconds(60)) }

/// See the call above for why.
func raiseDescriptorLimit() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    // macOS refuses RLIM_INFINITY here, and anything above
    // kern.maxfilesperproc, so the ceiling is the smaller of the two.
    var perProcess: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let kernelMax = sysctlbyname("kern.maxfilesperproc", &perProcess, &size, nil, 0) == 0
        ? rlim_t(perProcess) : rlim_t(OPEN_MAX)
    let target = min(limit.rlim_max, kernelMax)
    guard target > limit.rlim_cur else { return }
    limit.rlim_cur = target
    _ = setrlimit(RLIMIT_NOFILE, &limit)
}
