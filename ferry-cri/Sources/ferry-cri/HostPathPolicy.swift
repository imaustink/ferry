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
//     namespace (in <claims root>/<volume>, beside the volumes directory and
//     not in it: ferry-machined shares the volumes directory into machines,
//     whose pods have no policy like this one);
//   - beneath a directory the Mac's owner listed (FERRY_HOST_PATH_ROOTS),
//     which is how a hostPath this Mac means to offer is offered.
//
// The first two are checked first, and decide alone: a source in the
// kubelet's root or the volumes directory is allowed only by its own rule,
// even when an offered directory contains it. Otherwise offering /tmp, which
// holds the kubelet's root, would offer every pod's ServiceAccount token.
//
// Not covered here: the kubelet sets up a hostPath volume before this runs,
// as the Mac's user, so `type: DirectoryOrCreate` or `FileOrCreate` still
// creates the path on the Mac even when this then refuses the mount
// (docs/GAPS.md).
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
    /// Where ferry-storage records the namespace each volume belongs to, one
    /// file per volume. Nil allows no ferry-storage volume.
    let claimsRoot: String?
    let ownerRoots: [String]
    /// Entries of ownerRoots that were not used, and why, for the log.
    let ignoredRoots: [String]

    init(kubeletRoot: String?, storageRoot: String?, claimsRoot: String?, ownerRoots: [String]) {
        self.kubeletRoot = kubeletRoot.flatMap(Self.resolveRoot)
        self.storageRoot = storageRoot.flatMap(Self.resolveRoot)
        self.claimsRoot = claimsRoot.flatMap(Self.resolveRoot)
        var roots: [String] = [], ignored: [String] = []
        for root in ownerRoots where !root.isEmpty {
            // A relative entry would resolve against ferry-cri's working
            // directory, which is nothing the owner chose.
            guard root.hasPrefix("/") else { ignored.append("\(root) (not an absolute path)"); continue }
            guard let resolved = Self.resolveRoot(root) else { ignored.append("\(root) (cannot be resolved)"); continue }
            roots.append(resolved)
        }
        self.ownerRoots = roots
        self.ignoredRoots = ignored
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
        let resolved: String
        switch Self.resolveReporting(hostPath) {
        case .success(let path): resolved = path
        case .failure(let error):
            // ENOENT is the kubelet not having made a volume it said it made:
            // a bug on ferry's side, not the pod's.
            return .refused(error.code == ENOENT
                ? "mount source \(hostPath) does not exist; the kubelet should have created it, so this is a bug in ferry"
                : "mount source \(hostPath) cannot be resolved: \(String(cString: strerror(error.code)))")
        }
        // Ferry's own directories first, each allowed only by its own rule.
        if Self.isBeneath(resolved, kubeletRoot) {
            if !podUID.isEmpty, Self.isBeneath(resolved, "\(kubeletRoot)/pods/\(podUID)") {
                return .allowed(resolved)
            }
            return .refused("mount source \(hostPath) belongs to another pod or to the kubelet")
        }
        if let claimsRoot, Self.isBeneath(resolved, claimsRoot) {
            return .refused("mount source \(hostPath) is ferry-storage's record of claims")
        }
        if let storageRoot, Self.isBeneath(resolved, storageRoot) {
            if let volume = Self.firstComponent(of: resolved, beneath: storageRoot),
               !volume.hasPrefix("."), let claimsRoot,
               let owner = try? String(contentsOfFile: "\(claimsRoot)/\(volume)", encoding: .utf8),
               owner.trimmingCharacters(in: .whitespacesAndNewlines) == namespace {
                return .allowed(resolved)
            }
            let what = Self.firstComponent(of: resolved, beneath: storageRoot).map { "volume \($0)" } ?? "the volumes directory"
            return .refused("mount source \(hostPath) is \(what), which is not one of namespace \(namespace)'s claims")
        }
        for root in ownerRoots where Self.isBeneath(resolved, root) {
            return .allowed(resolved)
        }
        return .refused(
            "hostPath \(hostPath) is not offered by this Mac; "
            + "its owner can offer a directory by listing it in FERRY_HOST_PATH_ROOTS")
    }

    // MARK: -

    static func resolve(_ path: String) -> String? {
        try? resolveReporting(path).get()
    }

    struct ResolveError: Error { let code: Int32 }

    static func resolveReporting(_ path: String) -> Result<String, ResolveError> {
        guard let resolved = realpath(path, nil) else { return .failure(ResolveError(code: errno)) }
        defer { free(resolved) }
        return .success(String(cString: resolved))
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
