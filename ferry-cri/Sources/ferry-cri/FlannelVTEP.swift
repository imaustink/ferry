// A flannel VXLAN endpoint on ferry's switch, for joining a cluster whose other
// nodes run flannel (k3s by default). Experiment 44; off unless
// FERRY_FLANNEL_PORT is set.
//
// ferry's own network is one flat layer-2 segment: a pod's eth1 holds the whole
// cluster CIDR on-link and ARPs for every peer directly. flannel's VXLAN backend
// is routed instead. Each node owns a /24, has one VTEP MAC, and reaches another
// node's /24 by sending to that node's VTEP MAC inside VXLAN to its public IP.
// The Linux kernel does the routing at each end.
//
// So this endpoint stands in for a router between the two:
//
//   pod ARPs for a remote pod  -> answered with this node's VTEP MAC
//   pod sends to the VTEP MAC  -> MACs rewritten, wrapped in VXLAN, sent to
//                                 the node that owns the destination's /24
//   VXLAN arrives              -> unwrapped, MACs rewritten to the local pod's,
//                                 handed to the switch
//
// The remote /24s come from a file of "cidr vtep-mac ip" lines, which whoever
// reads the Node objects keeps current (in the experiment, a script; in a real
// version, ferry-streamer, which already publishes and reads node annotations).

import Foundation

final class FlannelVTEP: @unchecked Sendable {
    struct Route {
        let network: UInt32
        let mask: UInt32
        let mac: [UInt8]
        let address: String
    }

    let mac: [UInt8]
    let macValue: UInt64
    private let port: UInt16
    private let vni: UInt32
    private var socketFD: Int32 = -1
    private let lock = NSLock()
    private var routes: [Route] = []
    private weak var podSwitch: PodSwitch?

    private(set) var framesOut = 0
    private(set) var framesIn = 0

    static func fromEnvironment() -> FlannelVTEP? {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["FERRY_FLANNEL_PORT"].flatMap(UInt16.init), port > 0 else { return nil }
        let mac = env["FERRY_FLANNEL_VTEP_MAC"].flatMap(parseMAC) ?? [0x0e, 0xfe, 0x44, 0x00, 0x00, 0x01]
        let vni = env["FERRY_FLANNEL_VNI"].flatMap(UInt32.init) ?? 1
        let file = env["FERRY_FLANNEL_ROUTES"]
        return FlannelVTEP(port: port, bind: env["FERRY_FLANNEL_BIND"], mac: mac, vni: vni, routesFile: file)
    }

    /// The address to listen on. Linux flannel always sends to udp/8472, and
    /// another ferry cluster on this Mac may already hold *:8472 for its own
    /// switch. Binding the one address the flannel nodes send to is more
    /// specific than that wildcard, so their datagrams come here instead.
    private let bindAddress: String?

    init(port: UInt16, bind: String?, mac: [UInt8], vni: UInt32, routesFile: String?) {
        self.port = port
        self.bindAddress = bind
        self.mac = mac
        self.macValue = mac.reduce(0) { ($0 << 8) | UInt64($1) }
        self.vni = vni
        if let routesFile { watch(routesFile) }
    }

    func start(on podSwitch: PodSwitch) {
        self.podSwitch = podSwitch
        socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFD >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var size: Int32 = 4 * 1024 * 1024
        setsockopt(socketFD, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        if let bindAddress { inet_pton(AF_INET, bindAddress, &addr.sin_addr) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            FileHandle.standardError.write("flannel: could not bind udp/\(port)\n".data(using: .utf8)!)
            close(socketFD); socketFD = -1; return
        }
        print("    flannel   vxlan \(bindAddress ?? "*"):\(port) vni \(vni), vtep \(Self.format(mac))")
        Thread.detachNewThread { [self] in receiveLoop() }
    }

    // MARK: - From a pod

    /// Takes the frames that belong to flannel: ARP for a remote pod, and
    /// anything sent to this VTEP's MAC. Returns false for everything else, which
    /// the switch handles as before.
    func egress(_ frame: Data, reply: (Data) -> Void) -> Bool {
        guard frame.count >= 14 else { return false }
        let b = frame.startIndex
        let type = UInt16(frame[b + 12]) << 8 | UInt16(frame[b + 13])
        let dst = Self.mac(frame, 0)

        if type == 0x0806, frame.count >= 42 {
            let op = UInt16(frame[b + 20]) << 8 | UInt16(frame[b + 21])
            let target = Self.u32(frame, 38)
            if op == 1, route(for: target) != nil {
                reply(arpReply(to: frame))
                return true
            }
            // A pod answering an ARP this endpoint sent for an inbound frame.
            // The switch has already learned the address from it.
            return dst == macValue
        }
        guard dst == macValue else { return false }
        guard type == 0x0800, frame.count >= 34, let r = route(for: Self.u32(frame, 30)) else { return true }

        var inner = frame
        for i in 0..<6 { inner[b + i] = r.mac[i]; inner[b + 6 + i] = mac[i] }
        send(inner, to: r.address)
        lock.lock(); framesOut += 1; lock.unlock()
        return true
    }

    // MARK: - From the wire

    private func receiveLoop() {
        var buffer = [UInt8](repeating: 0, count: 65_550)
        while socketFD >= 0 {
            let n = recv(socketFD, &buffer, buffer.count, 0)
            guard n >= 8 + 34, buffer[0] & 0x08 != 0 else { continue }
            let got = UInt32(buffer[4]) << 16 | UInt32(buffer[5]) << 8 | UInt32(buffer[6])
            guard got == vni else { continue }
            let inner = Data(buffer[8..<n])
            lock.lock(); framesIn += 1; lock.unlock()
            podSwitch?.deliverFromVTEP(inner, vtep: self)
        }
    }

    private func send(_ inner: Data, to host: String) {
        guard socketFD >= 0 else { return }
        var packet = Data([0x08, 0, 0, 0, UInt8((vni >> 16) & 0xff), UInt8((vni >> 8) & 0xff), UInt8(vni & 0xff), 0])
        packet.append(inner)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        _ = packet.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socketFD, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    // MARK: - Routes

    func route(for ip: UInt32) -> Route? {
        lock.lock(); defer { lock.unlock() }
        return routes.first { ip & $0.mask == $0.network }
    }

    private func watch(_ file: String) {
        Thread.detachNewThread { [self] in
            var last = ""
            while true {
                if let text = try? String(contentsOfFile: file, encoding: .utf8), text != last {
                    last = text
                    let parsed = text.split(whereSeparator: \.isNewline).compactMap(Self.parseRoute)
                    lock.lock(); routes = parsed; lock.unlock()
                    let shown = parsed.map { "\(Self.formatIP($0.network))/\(32 - $0.mask.trailingZeroBitCount) via \($0.address)" }
                    print("    flannel: routes \(shown.isEmpty ? "none" : shown.joined(separator: ", "))")
                }
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    /// "10.42.0.0/24 aa:bb:cc:dd:ee:ff 192.168.105.2"
    static func parseRoute(_ line: Substring) -> Route? {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        guard f.count == 3 else { return nil }
        let cidr = f[0].split(separator: "/")
        guard cidr.count == 2, let len = UInt32(cidr[1]), len <= 32,
              let net = parseIP(String(cidr[0])), let m = parseMAC(String(f[1])) else { return nil }
        let mask: UInt32 = len == 0 ? 0 : ~UInt32(0) << (32 - len)
        return Route(network: net & mask, mask: mask, mac: m, address: String(f[2]))
    }

    // MARK: - Frames

    private func arpReply(to request: Data) -> Data {
        let b = request.startIndex
        var f = Data(count: 42)
        for i in 0..<6 {
            f[i] = request[b + 22 + i]          // to the asker
            f[6 + i] = mac[i]
            f[22 + i] = mac[i]                  // sender: this VTEP
            f[32 + i] = request[b + 22 + i]     // target: the asker
        }
        f[12] = 0x08; f[13] = 0x06
        f[14] = 0; f[15] = 1; f[16] = 0x08; f[17] = 0; f[18] = 6; f[19] = 4; f[20] = 0; f[21] = 2
        for i in 0..<4 {
            f[28 + i] = request[b + 38 + i]     // the address asked about
            f[38 + i] = request[b + 28 + i]
        }
        return f
    }

    static func mac(_ d: Data, _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<6 { v = (v << 8) | UInt64(d[d.startIndex + o + i]) }
        return v
    }

    static func u32(_ d: Data, _ o: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(d[d.startIndex + o + i]) }
        return v
    }

    static func parseMAC(_ s: String) -> [UInt8]? {
        let parts = s.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        return parts.count == 6 ? parts : nil
    }

    static func parseIP(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
        return parts.reduce(0) { ($0 << 8) | $1 }
    }

    static func format(_ m: [UInt8]) -> String { m.map { String(format: "%02x", $0) }.joined(separator: ":") }
    static func formatIP(_ ip: UInt32) -> String { (0..<4).map { String((ip >> (8 * (3 - $0))) & 0xff) }.joined(separator: ".") }
}
