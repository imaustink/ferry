// The image builder, with no cluster.
//
// `ferry image build` runs buildkitd as a pod: one VM, its own kernel, and
// buildctl on the Mac dialling it at its pod address. Nothing in that needs
// Kubernetes. The kubelet only turns the pod spec into the CRI calls below,
// and ferry-cri only needs a kernel, a state directory and a subnet to answer
// them. So with no cluster up, ferry-cri makes the same calls on itself: one
// sandbox, one container, then it waits to be stopped.
//
// The server certificates arrive in the environment rather than as a mount.
// A mount is a host path, and the host path policy exists for pods the
// kubelet describes; this one is described here, and three small files are
// easier to hand over than to justify.
//
//   ferry-cri builder --state <dir> --kernel <vmlinux> --pod-subnet <cidr>
//                     --pod-cpus N --pod-memory-mib M
//                     --builder-image <ref> --builder-certs <dir>
//                     --builder-address-file <path> --builder-dns "<ip> <ip>"
//                     [--kubelet-root <dir>]          keep buildkit's cache there
//                     [--builder-idle-minutes N]      stop after N idle minutes

import Foundation

enum StandaloneBuilder {
    /// buildkitd's flags, the same ones the cluster's builder pod is given.
    static let buildkitdArgs = [
        "--addr", "tcp://0.0.0.0:1234",
        "--tlscacert", "/certs/ca.crt",
        "--tlscert", "/certs/tls.crt",
        "--tlskey", "/certs/tls.key",
    ]

    /// Writes the certificates out of the environment, then becomes buildkitd.
    /// printf rather than echo: a PEM's trailing newline must survive.
    static let entrypoint = """
        mkdir -p /certs && \
        printf '%s\\n' "$FERRY_BUILDER_CA" > /certs/ca.crt && \
        printf '%s\\n' "$FERRY_BUILDER_CERT" > /certs/tls.crt && \
        printf '%s\\n' "$FERRY_BUILDER_KEY" > /certs/tls.key && \
        chmod 600 /certs/tls.key && \
        unset FERRY_BUILDER_CA FERRY_BUILDER_CERT FERRY_BUILDER_KEY && \
        exec buildkitd "$@"
        """

    static func certificates(in dir: String) throws -> [Runtime_V1_KeyValue] {
        let files = [("FERRY_BUILDER_CA", "ca.crt"), ("FERRY_BUILDER_CERT", "server.crt"),
                     ("FERRY_BUILDER_KEY", "server.key")]
        return try files.map { name, file in
            let path = URL(filePath: dir).appending(component: file).path()
            let text = try String(contentsOfFile: path, encoding: .utf8)
            var kv = Runtime_V1_KeyValue()
            kv.key = name
            kv.value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return kv
        }
    }

    /// The Mac's own resolvers, as CoreDNS forwards to: with no cluster there
    /// is no CoreDNS, and a pod with no DNS configuration gets no resolv.conf,
    /// so every FROM fails to find its registry.
    static func sandboxConfig(logDirectory: String, dns: [String]) -> Runtime_V1_PodSandboxConfig {
        var cfg = Runtime_V1_PodSandboxConfig()
        cfg.metadata.name = "ferry-builder"
        cfg.metadata.namespace = "ferry"
        // Fixed, because the cache lives in this pod's directory under the
        // kubelet root, and the next builder has to find it there.
        cfg.metadata.uid = uid
        cfg.hostname = "ferry-builder"
        cfg.logDirectory = logDirectory
        cfg.labels = ["app.kubernetes.io/name": "ferry-builder"]
        cfg.dnsConfig.servers = dns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : dns
        return cfg
    }

    static let uid = "ferry-builder"

    /// Where buildkit's cache lives on the Mac: shaped like an emptyDir, so
    /// ferry-cri backs it with a sparse ext4 disk of its own (BlockVolume)
    /// rather than a virtiofs share, which overlayfs cannot sit on. Unlike a
    /// pod's emptyDir nothing tears it down, so the next builder starts with
    /// the last one's layers. `ferry image build --prune` deletes it.
    static func cacheDirectory(kubeletRoot: String) -> String {
        "\(kubeletRoot)/pods/\(uid)/volumes/kubernetes.io~empty-dir/buildkit"
    }

    static func containerConfig(image: String, env: [Runtime_V1_KeyValue],
                                cache: String?) -> Runtime_V1_ContainerConfig {
        var cfg = Runtime_V1_ContainerConfig()
        cfg.metadata.name = "buildkitd"
        cfg.image.image = image
        cfg.command = ["/bin/sh", "-c", entrypoint, "buildkitd"]
        cfg.args = buildkitdArgs
        cfg.envs = env
        cfg.logPath = "buildkitd.log"
        // Privileged for the same reason as in the cluster: buildkitd makes
        // namespaces and mounts overlayfs. The VM is its own, so the kernel it
        // has the run of is one nothing else shares.
        cfg.linux.securityContext.privileged = true
        if let cache {
            var mount = Runtime_V1_Mount()
            mount.hostPath = cache
            mount.containerPath = "/var/lib/buildkit"
            cfg.mounts = [mount]
        }
        return cfg
    }

    /// Starts the builder and serves until a signal stops it. Never returns.
    static func run(runtime: PodRuntime, stateDir: URL, image: String, certs: String,
                    addressFile: String, dns: [String], kubeletRoot: String?,
                    idle: Duration?) async -> Never {
        let signals = onShutdownSignal {
            shutdownRequested.store(true, ordering: .sequentiallyConsistent)
            Task.detached {
                announce("==> stopping the builder")
                await runtime.shutdown()
                if !addressFile.isEmpty { try? FileManager.default.removeItem(atPath: addressFile) }
                announce("==> stopped")
                exit(0)
            }
        }
        _ = signals

        var buildkitd = ""
        do {
            guard !certs.isEmpty else { throw RuntimeFailure.invalid("--builder-certs is required") }
            let env = try certificates(in: certs)

            if await runtime.imageStatus(image) == nil {
                announce("    pulling \(image)")
                _ = try await runtime.pullImage(image)
            }

            let logs = stateDir.appending(component: "builder-logs")
            try? FileManager.default.removeItem(at: logs)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)

            var cache: String?
            if let kubeletRoot {
                let dir = cacheDirectory(kubeletRoot: kubeletRoot)
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                cache = dir
            }

            let sandbox = try await runtime.runPodSandbox(config: sandboxConfig(logDirectory: logs.path(), dns: dns))
            let container = try await runtime.createContainer(
                sandboxID: sandbox, config: containerConfig(image: image, env: env, cache: cache))
            try await runtime.startContainer(container)
            buildkitd = container
            guard let address = await runtime.sandboxAddress(sandbox) else {
                throw RuntimeFailure.invalid("the builder has no address")
            }
            announce("    builder   \(address):1234")
            if !addressFile.isEmpty {
                // Written last and renamed into place: its presence is what
                // `ferry image build` takes to mean the builder has an address.
                let tmp = addressFile + ".tmp"
                try address.write(toFile: tmp, atomically: false, encoding: .utf8)
                _ = rename(tmp, addressFile)
            }
        } catch {
            announce("ferry-cri builder: \(error)")
            await runtime.shutdown()
            exit(1)
        }

        guard let idle else {
            while true { try? await Task.sleep(for: .seconds(3600)) }
        }
        await stopWhenIdle(runtime: runtime, container: buildkitd, after: idle)
        announce("==> idle for \(idle), stopping the builder")
        await runtime.shutdown()
        if !addressFile.isEmpty { try? FileManager.default.removeItem(atPath: addressFile) }
        exit(0)
    }

    /// CPU buildkitd may spend in a window and still count as idle. Measured
    /// at rest it spends almost none; a build, or a client sending context,
    /// spends far more than this within seconds.
    static let idleCPU: UInt64 = 200_000  // microseconds

    /// Returns once buildkitd has spent less than idleCPU in each of the
    /// windows that make up `after`. Also returns if buildkitd has gone, since
    /// a builder that is not running is not worth keeping a VM for.
    static func stopWhenIdle(runtime: PodRuntime, container: String, after: Duration) async {
        let window = min(after, .seconds(30))
        let needed = max(1, Int((after / window).rounded(.up)))
        var quiet = 0
        // Read once before the first window, so the first one counts.
        var last = await runtime.containerStatistics(ids: [container]).first?.stats.cpu?.usageUsec
        while quiet < needed {
            try? await Task.sleep(for: window)
            guard let stats = await runtime.containerStatistics(ids: [container]).first?.stats,
                  let used = stats.cpu?.usageUsec else { return }
            if let last, used &- last < idleCPU { quiet += 1 } else { quiet = 0 }
            last = used
        }
    }
}

extension Duration {
    static func / (lhs: Duration, rhs: Duration) -> Double {
        let l = Double(lhs.components.seconds) + Double(lhs.components.attoseconds) / 1e18
        let r = Double(rhs.components.seconds) + Double(rhs.components.attoseconds) / 1e18
        return l / r
    }
}
