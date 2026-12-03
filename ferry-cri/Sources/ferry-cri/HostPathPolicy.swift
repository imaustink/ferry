// Which directories on the Mac a pod's mounts may come from.
//
// Every mount the kubelet hands ferry-cri is a directory on the Mac, shared
// into the pod's VM over virtiofs. Virtualization.framework's virtiofs server
// runs as the Mac's user, so a shared directory is read and written as that
// user. Nothing checked the path, and so a pod in any namespace could name any
// directory the user can read -- `hostPath: {path: /Users/<you>}` -- and write
// ~/.zshrc or a LaunchAgent, which is code execution as the user at the next
// shell or login. On a cluster other Macs have joined, that is
// anyone who may create a pod, on every Mac.
//
// The kubelet's own volumes (ServiceAccount tokens, ConfigMaps, Secrets,
// emptyDir, /etc/hosts, the termination log) all live beneath one directory
// per pod, and ferry-storage's volumes beneath one directory per claim. So a
// mount is allowed when its source, with every symlink resolved, is:
//
//   - beneath this pod's own directory in the kubelet's root, and not
//     another pod's;
//   - a ferry-storage volume that ferry-storage recorded for this pod's
//     namespace (in <storage root>/.claims/<volume>, which no pod can reach);
//   - beneath a directory the Mac's owner listed (FERRY_HOST_PATH_ROOTS),
//     which is how a hostPath this Mac means to offer is offered.
//
// Anything else fails CreateContainer with a reason that says how to allow it.
//
// It fails closed: a ferry-cri started without the kubelet's root refuses every
// host mount, rather than allowing every one.
//
// Not covered: a container that swaps a directory for a symlink in a volume it
// can write, between this check and the share, for a subPath beneath it. The
// share is of the path as resolved here, which closes the case of a symlink
// already in place.

import Foundation

struct HostPathPolicy: Sendable {
    /// Resolved. Nil refuses every host mount.
    let kubeletRoot: String?
    let storageRoot: String?
    let ownerRoots: [String]

    /// Where ferry-storage records the namespace each volume belongs to. A
    /// volume's name is a PersistentVolume's, which cannot begin with a dot.
    static let claimsDirectory = ".claims"

    init(kubeletRoot: String?, storageRoot: String?, ownerRoots: [String]) {
        self.kubeletRoot = kubeletRoot.flatMap(Self.resolveRoot)
        self.storageRoot = storageRoot.flatMap(Self.resolveRoot)
        self.ownerRoots = ownerRoots.compactMap(Self.resolveRoot)
    }

    /// A root resolved as `resolve` does, or, when it does not exist yet, its
    /// parent resolved with the last component added. ferry-cri starts before
    /// ferry-storage creates the volumes directory and before the kubelet
    /// creates its pods directory, and a root dropped for not existing at
    /// startup would refuse every volume in it for good.
    static func resolveRoot(_ path: String) -> String? {
        if let resolved = resolve(path) { return resolved }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != "..",
              let parent = resolve(url.deletingLastPathComponent().path) else { return nil }
        return parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    enum Verdict: Equatable {
        /// Allowed, as this path: the source with its symlinks resolved, which
        /// is what gets shared.
        case allowed(String)
        case refused(String)
    }

    func check(_ hostPath: String, podUID: String, namespace: String) -> Verdict {
        guard let kubeletRoot else {
            return .refused("ferry-cri was started without --kubelet-root, so it allows no host mounts; restart ferry")
        }
        guard let resolved = Self.resolve(hostPath) else {
            return .refused("mount source \(hostPath) cannot be resolved")
        }
        if !podUID.isEmpty, Self.isBeneath(resolved, "\(kubeletRoot)/pods/\(podUID)") {
            return .allowed(resolved)
        }
        for root in ownerRoots where Self.isBeneath(resolved, root) {
            return .allowed(resolved)
        }
        if let storageRoot, let volume = Self.firstComponent(of: resolved, beneath: storageRoot) {
            if !volume.hasPrefix("."),
               let owner = try? String(contentsOfFile: "\(storageRoot)/\(Self.claimsDirectory)/\(volume)", encoding: .utf8),
               owner.trimmingCharacters(in: .whitespacesAndNewlines) == namespace {
                return .allowed(resolved)
            }
            return .refused("mount source \(hostPath) is volume \(volume), which is not one of namespace \(namespace)'s claims")
        }
        return .refused(
            "hostPath \(hostPath) is not offered by this Mac; "
            + "its owner can offer a directory by listing it in FERRY_HOST_PATH_ROOTS")
    }

    // MARK: -

    static func resolve(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func isBeneath(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// The first path component of `path` below `root`, or nil when `path` is
    /// not strictly beneath it.
    static func firstComponent(of path: String, beneath root: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let rest = path.dropFirst(prefix.count)
        return rest.split(separator: "/").first.map(String.init)
    }
}
