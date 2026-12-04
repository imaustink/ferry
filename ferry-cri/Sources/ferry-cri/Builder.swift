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
        cfg.metadata.uid = UUID().uuidString.lowercased()
        cfg.hostname = "ferry-builder"
        cfg.logDirectory = logDirectory
        cfg.labels = ["app.kubernetes.io/name": "ferry-builder"]
        cfg.dnsConfig.servers = dns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : dns
        return cfg
    }

    static func containerConfig(image: String, env: [Runtime_V1_KeyValue]) -> Runtime_V1_ContainerConfig {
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
        return cfg
    }

    /// Starts the builder and serves until a signal stops it. Never returns.
    static func run(runtime: PodRuntime, stateDir: URL, image: String, certs: String,
                    addressFile: String, dns: [String]) async -> Never {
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

            let sandbox = try await runtime.runPodSandbox(config: sandboxConfig(logDirectory: logs.path(), dns: dns))
            let container = try await runtime.createContainer(
                sandboxID: sandbox, config: containerConfig(image: image, env: env))
            try await runtime.startContainer(container)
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

        while true { try? await Task.sleep(for: .seconds(3600)) }
    }
}
