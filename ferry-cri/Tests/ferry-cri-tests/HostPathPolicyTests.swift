// Which Mac directories a pod's mounts may come from (HostPathPolicy.swift).
// Each case is a mount the policy must allow, or one it must refuse.

import Foundation
import Testing
@testable import ferry_cri

@Suite struct HostPathPolicyTests {
    /// A scratch tree laid out like a node: a kubelet root with two pods, a
    /// storage root with two namespaces' volumes, a directory the owner
    /// offers, and a "home" nothing offers.
    struct Tree {
        let base: String
        var kubelet: String { "\(base)/kubelet" }
        var storage: String { "\(base)/volumes" }
        var claims: String { "\(base)/volume-claims" }
        var offered: String { "\(base)/offered" }
        var home: String { "\(base)/home" }
        let pod = "11111111-aaaa"
        let other = "22222222-bbbb"

        init() throws {
            // /tmp is a symlink to /private/tmp on macOS, so the roots must be
            // compared resolved; building under it is part of the test.
            base = NSTemporaryDirectory() + "hostpath-\(UUID().uuidString)"
            let fm = FileManager.default
            for dir in [
                "kubelet/pods/\(pod)/volumes/kubernetes.io~empty-dir/scratch",
                "kubelet/pods/\(pod)/volumes/kubernetes.io~projected/token",
                "kubelet/pods/\(other)/volumes/kubernetes.io~projected/token",
                "volumes/pvc-mine", "volumes/pvc-theirs", "volumes/pvc-unrecorded",
                "volume-claims", "offered/config", "home/Library/LaunchAgents",
            ] {
                try fm.createDirectory(atPath: "\(base)/\(dir)", withIntermediateDirectories: true)
            }
            try "app\n".write(toFile: "\(base)/volume-claims/pvc-mine", atomically: true, encoding: .utf8)
            try "kube-system\n".write(toFile: "\(base)/volume-claims/pvc-theirs", atomically: true, encoding: .utf8)
        }

        var policy: HostPathPolicy {
            HostPathPolicy(kubeletRoot: kubelet, storageRoot: storage, claimsRoot: claims, ownerRoots: [offered])
        }

        func check(_ path: String) -> HostPathPolicy.Verdict {
            policy.check(path, podUID: pod, namespace: "app")
        }
    }

    func allowed(_ v: HostPathPolicy.Verdict) -> Bool {
        if case .allowed = v { return true }
        return false
    }

    @Test func thePodsOwnVolumesAreAllowed() throws {
        let t = try Tree()
        #expect(allowed(t.check("\(t.kubelet)/pods/\(t.pod)/volumes/kubernetes.io~empty-dir/scratch")))
        #expect(allowed(t.check("\(t.kubelet)/pods/\(t.pod)/volumes/kubernetes.io~projected/token")))
    }

    @Test func anotherPodsTokenIsRefused() throws {
        let t = try Tree()
        #expect(!allowed(t.check("\(t.kubelet)/pods/\(t.other)/volumes/kubernetes.io~projected/token")))
        #expect(!allowed(t.check("\(t.kubelet)/pods")))
        #expect(!allowed(t.check(t.kubelet)))
    }

    @Test func aVolumeIsAllowedOnlyToTheNamespaceThatClaimedIt() throws {
        let t = try Tree()
        #expect(allowed(t.check("\(t.storage)/pvc-mine")))
        #expect(!allowed(t.check("\(t.storage)/pvc-theirs")))
        #expect(!allowed(t.check("\(t.storage)/pvc-unrecorded")))
    }

    @Test func theStorageRootAndItsRecordsAreRefused() throws {
        let t = try Tree()
        #expect(!allowed(t.check(t.storage)))
        #expect(!allowed(t.check(t.claims)))
        #expect(!allowed(t.check("\(t.claims)/pvc-mine")))
    }

    @Test func aRecordInsideTheVolumesDirectoryIsNotBelieved() throws {
        // The volumes directory is shared into machines, whose pods could
        // write one there. Only the claims root is read.
        let t = try Tree()
        try FileManager.default.createDirectory(atPath: "\(t.storage)/.claims", withIntermediateDirectories: true)
        try "app\n".write(toFile: "\(t.storage)/.claims/pvc-theirs", atomically: true, encoding: .utf8)
        #expect(!allowed(t.check("\(t.storage)/pvc-theirs")))
        #expect(!allowed(t.check("\(t.storage)/.claims")))
    }

    @Test func offeringADirectoryThatHoldsFerrysOwnDoesNotOfferThem() throws {
        // hostPathRoots=/tmp, with the kubelet's root and the volumes under it.
        let t = try Tree()
        let policy = HostPathPolicy(kubeletRoot: t.kubelet, storageRoot: t.storage,
                                    claimsRoot: t.claims, ownerRoots: [t.base])
        func check(_ p: String) -> Bool { allowed(policy.check(p, podUID: t.pod, namespace: "app")) }
        #expect(!check("\(t.kubelet)/pods/\(t.other)/volumes/kubernetes.io~projected/token"))
        #expect(!check(t.kubelet))
        #expect(!check("\(t.storage)/pvc-theirs"))
        #expect(!check(t.storage))
        #expect(!check("\(t.claims)/pvc-theirs"))
        #expect(check("\(t.kubelet)/pods/\(t.pod)/volumes/kubernetes.io~projected/token"))
        #expect(check("\(t.storage)/pvc-mine"))
        #expect(check("\(t.offered)/config"))
    }

    @Test func aRelativeRootIsIgnored() throws {
        let policy = HostPathPolicy(kubeletRoot: "/nonexistent", storageRoot: nil, claimsRoot: nil,
                                    ownerRoots: [".", "data", "~/src", ""])
        #expect(policy.ownerRoots.isEmpty)
        #expect(policy.ignoredRoots.count == 3)
    }

    @Test func aMissingSourceSaysSo() throws {
        let t = try Tree()
        guard case .refused(let why) = t.check("\(t.kubelet)/pods/\(t.pod)/volumes/nope") else {
            Issue.record("allowed"); return
        }
        #expect(why.contains("does not exist"))
    }

    @Test func anOfferedDirectoryIsAllowedAndNothingElse() throws {
        let t = try Tree()
        #expect(allowed(t.check("\(t.offered)/config")))
        #expect(!allowed(t.check("\(t.home)/Library/LaunchAgents")))
        #expect(!allowed(t.check(t.home)))
        #expect(!allowed(t.check("/")))
    }

    @Test func aSiblingWithTheSamePrefixIsNotBeneath() throws {
        let t = try Tree()
        try FileManager.default.createDirectory(atPath: "\(t.offered)-not", withIntermediateDirectories: true)
        #expect(!allowed(t.check("\(t.offered)-not")))
    }

    @Test func aSymlinkOutOfTheVolumeIsResolvedAndRefused() throws {
        let t = try Tree()
        let link = "\(t.kubelet)/pods/\(t.pod)/volumes/kubernetes.io~empty-dir/scratch/escape"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: t.home)
        #expect(!allowed(t.check(link)))
    }

    @Test func dotDotOutOfTheVolumeIsRefused() throws {
        let t = try Tree()
        #expect(!allowed(t.check("\(t.kubelet)/pods/\(t.pod)/../\(t.other)/volumes")))
    }

    @Test func theSharedPathIsTheResolvedOne() throws {
        let t = try Tree()
        let inside = "\(t.offered)/config"
        let link = "\(t.kubelet)/pods/\(t.pod)/volumes/kubernetes.io~empty-dir/scratch/cfg"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: inside)
        // A link inside the pod's own directory that points at an offered one
        // is allowed, and what is shared is where it points, not the link.
        guard case .allowed(let shared) = t.check(link) else { Issue.record("refused"); return }
        #expect(shared == HostPathPolicy.resolve(inside))
    }

    @Test func aRootCreatedAfterStartupStillCounts() throws {
        // ferry-storage makes the volumes directory after ferry-cri starts.
        let t = try Tree()
        let late = "\(t.base)/late-volumes"
        let lateClaims = "\(t.base)/late-claims"
        let policy = HostPathPolicy(kubeletRoot: t.kubelet, storageRoot: late, claimsRoot: lateClaims, ownerRoots: [])
        try FileManager.default.createDirectory(atPath: "\(late)/pvc-mine", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: lateClaims, withIntermediateDirectories: true)
        try "app\n".write(toFile: "\(lateClaims)/pvc-mine", atomically: true, encoding: .utf8)
        #expect(allowed(policy.check("\(late)/pvc-mine", podUID: t.pod, namespace: "app")))
        #expect(!allowed(policy.check("\(late)/pvc-mine", podUID: t.pod, namespace: "other")))
    }

    @Test func withoutTheKubeletRootEverythingIsRefused() throws {
        let t = try Tree()
        let closed = HostPathPolicy(kubeletRoot: nil, storageRoot: t.storage, claimsRoot: t.claims, ownerRoots: [t.offered])
        #expect(!allowed(closed.check("\(t.kubelet)/pods/\(t.pod)/volumes", podUID: t.pod, namespace: "app")))
        #expect(!allowed(closed.check("\(t.offered)/config", podUID: t.pod, namespace: "app")))
    }
}
