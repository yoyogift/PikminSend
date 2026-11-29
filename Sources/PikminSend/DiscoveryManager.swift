import Darwin
import Foundation

@MainActor
final class DiscoveryManager: ObservableObject {
    @Published private(set) var peers: [LocalSendPeer] = []
    @Published private(set) var isScanning = false
    @Published var savedIPs: [String] = UserDefaults.standard.stringArray(forKey: "PikminSend.SavedIPs") ?? []

    private let multicastAddress = "224.0.0.167"
    private let multicastPort: UInt16 = 53317
    private let savedIPsKey = "PikminSend.SavedIPs"

    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let socketQueue = DispatchQueue(label: "com.kokoa.PikminSend.multicast")
    private var localPort: Int = 53318

    func addSavedIP(_ rawIP: String) {
        let trimmed = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !savedIPs.contains(trimmed) else { return }
        savedIPs.append(trimmed)
        UserDefaults.standard.set(savedIPs, forKey: savedIPsKey)
        Task { await refreshAll() }
    }

    func removeSavedIP(_ ip: String) {
        savedIPs.removeAll { $0 == ip }
        UserDefaults.standard.set(savedIPs, forKey: savedIPsKey)
    }

    func start(localPort: Int) {
        self.localPort = localPort
        startMulticastListener()
        // 官方 LocalSend 啟動時也會連發三次 announce，降低封包遺失造成的漏看
        for delay in [0.1, 0.6, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.sendMulticastAnnouncement()
            }
        }
        Task {
            await refreshAll()
        }
        startHeartbeat()
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        readSource?.cancel()
        readSource = nil
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
    }

    // MARK: - 心跳：定期重新 announce 並主動 register 到已知裝置
    //
    // 手機端官方 LocalSend 的 HTTP 子網掃描只會打 53317 埠，所以同台 Mac 上只會掃到官方版；
    // PikminSend（53318）只能靠「多播 announce → 手機回 register」或「我們主動 POST /register」
    // 讓手機把我們加入清單。定期重送可讓手機端的清單在官方版刷新後仍能看到 PikminSend。

    private var heartbeatTimer: Timer?
    private let heartbeatInterval: TimeInterval = 25

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.heartbeat()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func heartbeat() async {
        sendMulticastAnnouncement()
        let targets = peers.filter { Date().timeIntervalSince($0.lastSeen) < 180 }
        guard !targets.isEmpty else { return }
        let myPort = localPort
        await withTaskGroup(of: (String, Bool).self) { group in
            for peer in targets {
                group.addTask {
                    let ok = await LocalSendClient.shared.register(
                        ip: peer.ip, port: peer.port, scheme: peer.protocolScheme,
                        localPort: myPort, logFailures: false
                    ) != nil
                    return (peer.id, ok)
                }
            }
            for await (peerID, ok) in group where ok {
                if let idx = peers.firstIndex(where: { $0.id == peerID }) {
                    peers[idx].lastSeen = Date()
                }
            }
        }
    }

    func updateLocalPort(_ port: Int) {
        localPort = port
    }

    func registerOrUpdatePeer(info: LocalSendInfo, ip: String, isTailscale: Bool? = nil) {
        let cleanIP = ip.components(separatedBy: "%").first ?? ip
        guard info.fingerprint != LocalIdentity.fingerprint else { return }
        guard !Self.localIPAddresses().contains(cleanIP) else { return }

        let tailscale = isTailscale ?? cleanIP.hasPrefix("100.")
        let peer = LocalSendPeer(
            alias: info.alias,
            deviceModel: info.deviceModel,
            deviceType: info.deviceType,
            fingerprint: info.fingerprint,
            ip: cleanIP,
            port: info.port,
            protocolScheme: info.protocolScheme,
            isTailscale: tailscale,
            lastSeen: Date()
        )
        upsertPeer(peer)
    }

    private var tailscaleCooldownUntil: Date = .distantPast
    private static let helperQueue = DispatchQueue(label: "com.kokoa.PikminSend.discoveryHelper", qos: .utility, attributes: .concurrent)

    func refreshAll() async {
        guard !isScanning else { return }
        isScanning = true
        sendMulticastAnnouncement()
        async let lanTask: Void = scanLANPeersFromARP()
        async let savedTask: Void = scanSavedIPs()
        async let tsTask: Void = scanTailscalePeers()
        _ = await (lanTask, savedTask, tsTask)
        pruneStalePeers()
        isScanning = false
    }

    private func upsertPeer(_ peer: LocalSendPeer) {
        if let idx = peers.firstIndex(where: { $0.id == peer.id }) {
            peers[idx] = peer
        } else {
            peers.append(peer)
        }
        peers.sort { lhs, rhs in
            if lhs.isTailscale != rhs.isTailscale {
                return !lhs.isTailscale
            }
            return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
        }
    }

    private func pruneStalePeers() {
        let cutoff = Date().addingTimeInterval(-120)
        peers.removeAll { $0.lastSeen < cutoff }
    }

    // MARK: - 本機 IP 過濾（避免列到同台 Mac 上的官方 LocalSend）

    nonisolated private static func localIPAddresses() -> Set<String> {
        var result: Set<String> = ["127.0.0.1", "::1"]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return result
        }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            if let addr = current.pointee.ifa_addr {
                let family = Int32(addr.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let addrLen = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
                    if getnameinfo(addr, addrLen, &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ipStr = String(cString: hostBuffer).components(separatedBy: "%").first ?? ""
                        if !ipStr.isEmpty {
                            result.insert(ipStr)
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return result
    }

    /// 所有可多播的 IPv4 介面位址（Wi‑Fi、有線、熱點…）。
    /// macOS 在 Tailscale 等 VPN 開啟時，224.0.0.0/4 可能同時路由到 utun，
    /// 若只用預設介面，announce 會送錯網卡、加入群組也只會加在單一介面上。
    nonisolated static func multicastIPv4Interfaces() -> [(name: String, addr: in_addr)] {
        var result: [(String, in_addr)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_MULTICAST != 0,
                  flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            // 略過 169.254 自動私有位址
            let host = UInt32(bigEndian: sin.sin_addr.s_addr)
            if host >> 16 == 0xA9FE { continue }
            result.append((name, sin.sin_addr))
        }
        return result
    }

    // MARK: - UDP Multicast (LAN)

    private func startMulticastListener() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = multicastPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            PikminLog.write("multicast bind(53317) failed: errno=\(errno)")
            close(fd)
            return
        }

        // 每個實體介面都加入多播群組（INADDR_ANY 只會加在預設路由介面上）
        var joined: [String] = []
        for iface in Self.multicastIPv4Interfaces() {
            var mreq = ip_mreq()
            inet_pton(AF_INET, multicastAddress, &mreq.imr_multiaddr)
            mreq.imr_interface = iface.addr
            if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                joined.append(iface.name)
            }
        }
        if joined.isEmpty {
            var mreq = ip_mreq()
            inet_pton(AF_INET, multicastAddress, &mreq.imr_multiaddr)
            mreq.imr_interface = in_addr(s_addr: INADDR_ANY.bigEndian)
            setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
            joined.append("default")
        }
        PikminLog.write("multicast listener ready on 53317 (shared with official LocalSend), joined: \(joined.joined(separator: ", "))")

        let nonBlock = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, nonBlock | O_NONBLOCK)

        socketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: socketQueue)
        source.setEventHandler { [weak self] in
            self?.drainMulticastSocket()
        }
        source.resume()
        readSource = source
    }

    private func drainMulticastSocket() {
        guard socketFD >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var senderAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        while true {
            let bytesRead = withUnsafeMutablePointer(to: &senderAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                    recvfrom(socketFD, &buffer, buffer.count, 0, ptr, &addrLen)
                }
            }
            if bytesRead <= 0 { break }

            let data = Data(buffer[0..<bytesRead])
            var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = senderAddr.sin_addr
            inet_ntop(AF_INET, &addrCopy, &ipBuffer, socklen_t(INET_ADDRSTRLEN))
            let senderIP = String(cString: ipBuffer)

            guard let msg = try? JSONDecoder().decode(MulticastAnnouncement.self, from: data),
                  msg.fingerprint != LocalIdentity.fingerprint else {
                continue
            }

            let info = LocalSendInfo(
                alias: msg.alias,
                version: msg.version,
                deviceModel: msg.deviceModel,
                deviceType: msg.deviceType,
                fingerprint: msg.fingerprint,
                port: msg.port,
                protocolScheme: msg.protocolScheme,
                download: msg.download
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                // 同台 Mac 上官方 LocalSend 的 announce 不需處理
                guard !Self.localIPAddresses().contains(senderIP) else { return }
                self.registerOrUpdatePeer(info: info, ip: senderIP, isTailscale: false)
                if msg.announce == true {
                    // 依協定：先用 HTTP POST /register 回應；失敗才退回多播 announce:false
                    let ok = await LocalSendClient.shared.register(
                        ip: senderIP,
                        port: msg.port,
                        scheme: msg.protocolScheme,
                        localPort: self.localPort
                    ) != nil
                    if !ok {
                        self.sendMulticastAnnouncement(announce: false)
                    }
                    PikminLog.write("announce from \(msg.alias) @ \(senderIP):\(msg.port) -> replied via \(ok ? "HTTP register" : "multicast")")
                }
            }
        }
    }

    func sendMulticastAnnouncement(announce: Bool = true) {
        let info = LocalIdentity.info(port: localPort)
        let announcement = MulticastAnnouncement(
            alias: info.alias,
            version: info.version,
            deviceModel: info.deviceModel,
            deviceType: info.deviceType,
            fingerprint: info.fingerprint,
            port: info.port,
            protocolScheme: info.protocolScheme,
            download: false,
            announce: announce
        )
        guard let data = try? JSONEncoder().encode(announcement) else { return }

        socketQueue.async { [multicastAddress, multicastPort] in
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = multicastPort.bigEndian
            inet_pton(AF_INET, multicastAddress, &dest.sin_addr)

            var interfaces: [in_addr?] = Self.multicastIPv4Interfaces().map { Optional($0.addr) }
            if interfaces.isEmpty { interfaces = [nil] }

            for ifaceAddr in interfaces {
                let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard fd >= 0 else { continue }
                defer { close(fd) }

                var ttl: UInt8 = 4
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
                if var addr = ifaceAddr {
                    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, socklen_t(MemoryLayout<in_addr>.size))
                }

                data.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    withUnsafePointer(to: &dest) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                            _ = sendto(fd, base, data.count, 0, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }

    // MARK: - 主動區網 ARP 掃描（避免官方版佔用 UDP 53317 時漏掉設備）

    private func scanLANPeersFromARP() async {
        let selfIPs = Self.localIPAddresses()
        let arpIPs = await Task.detached(priority: .utility) { () -> [String] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
            process.arguments = ["-an"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()

            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(data: data, encoding: .utf8) ?? ""
                var ips: [String] = []
                for line in output.components(separatedBy: .newlines) {
                    guard let start = line.firstIndex(of: "("),
                          let end = line.firstIndex(of: ")"),
                          start < end else { continue }
                    let ip = String(line[line.index(after: start)..<end])
                    if ip.hasPrefix("169.254.") || ip.hasPrefix("224.") || ip.hasPrefix("239.") || ip.hasSuffix(".255") || ip.hasPrefix("100.") {
                        continue
                    }
                    if !selfIPs.contains(ip) {
                        ips.append(ip)
                    }
                }
                return Array(Set(ips))
            } catch {
                return []
            }
        }.value

        guard !arpIPs.isEmpty else { return }
        let myPort = localPort

        await withTaskGroup(of: LocalSendPeer?.self) { group in
            for ip in arpIPs {
                group.addTask {
                    await Self.probePeer(ip: ip, fallbackName: ip, isTailscale: false, myPort: myPort)
                }
            }
            for await peer in group {
                if let peer {
                    upsertPeer(peer)
                }
            }
        }
    }

    // MARK: - 手動記憶 IP 掃描（Tailscale / 跨網段常用裝置）

    private func scanSavedIPs() async {
        let ips = savedIPs
        guard !ips.isEmpty else { return }
        let myPort = localPort

        await withTaskGroup(of: LocalSendPeer?.self) { group in
            for ip in ips {
                let isTS = ip.hasPrefix("100.")
                group.addTask {
                    await Self.probePeer(ip: ip, fallbackName: ip, isTailscale: isTS, myPort: myPort)
                }
            }
            for await peer in group {
                if let peer {
                    upsertPeer(peer)
                }
            }
        }
    }

    // MARK: - Tailscale Peer Discovery

    private func scanTailscalePeers() async {
        let candidates = await fetchOnlineTailscaleIPs()
        PikminLog.write("Tailscale online candidates: \(candidates.map { "\($0.hostName)(\($0.ip))" }.joined(separator: ", "))")
        guard !candidates.isEmpty else { return }

        let myPort = localPort
        await withTaskGroup(of: LocalSendPeer?.self) { group in
            for candidate in candidates {
                group.addTask {
                    await Self.probePeer(
                        ip: candidate.ip,
                        fallbackName: candidate.hostName,
                        isTailscale: true,
                        myPort: myPort
                    )
                }
            }

            for await peer in group {
                if let peer {
                    PikminLog.write("Tailscale peer found: \(peer.alias) @ \(peer.protocolScheme)://\(peer.ip):\(peer.port)")
                    upsertPeer(peer)
                }
            }
        }
    }

    private static func probePeer(ip: String, fallbackName: String, isTailscale: Bool, myPort: Int) async -> LocalSendPeer? {
        let targets: [(scheme: String, port: Int)] = [
            ("https", 53317),
            ("http", 53317),
            ("https", 53318),
            ("http", 53318)
        ]

        return await withTaskGroup(of: LocalSendPeer?.self) { group in
            for target in targets {
                group.addTask {
                    if let resp = await LocalSendClient.shared.register(
                        ip: ip,
                        port: target.port,
                        scheme: target.scheme,
                        localPort: myPort,
                        connectTimeout: 1,
                        maxTime: 2,
                        logFailures: false
                    ) {
                        if resp.fingerprint == LocalIdentity.fingerprint {
                            return nil
                        }
                        return LocalSendPeer(
                            alias: resp.alias.isEmpty ? fallbackName : resp.alias,
                            deviceModel: resp.deviceModel,
                            deviceType: resp.deviceType,
                            fingerprint: resp.fingerprint ?? ip,
                            ip: ip,
                            port: target.port,
                            protocolScheme: target.scheme,
                            isTailscale: isTailscale,
                            lastSeen: Date()
                        )
                    }
                    return nil
                }
            }

            for await result in group {
                if let peer = result {
                    group.cancelAll()
                    return peer
                }
            }
            return nil
        }
    }

    private func fetchOnlineTailscaleIPs() async -> [(hostName: String, ip: String)] {
        if Date() < tailscaleCooldownUntil {
            return []
        }
        let (result, shouldCooldown) = await withCheckedContinuation { (continuation: CheckedContinuation<([(hostName: String, ip: String)], Bool), Never>) in
            Self.helperQueue.async {
                let cliPaths = [
                    "/opt/homebrew/bin/tailscale",
                    "/usr/local/bin/tailscale",
                    "/usr/bin/tailscale",
                    "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
                ]

                guard let cliPath = cliPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                    PikminLog.write("Tailscale CLI not found")
                    continuation.resume(returning: ([], true))
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: cliPath)
                process.arguments = ["status", "--json"]
                let pipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = pipe
                process.standardError = errPipe

                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        let errStr = String(data: errData, encoding: .utf8) ?? ""
                        PikminLog.write("tailscale status failed (\(process.terminationStatus)): \(errStr)")
                        continuation.resume(returning: ([], true))
                        return
                    }

                    let jsonData: Data
                    if let braceIdx = data.firstIndex(of: UInt8(ascii: "{")) {
                        jsonData = data.subdata(in: braceIdx..<data.endIndex)
                    } else {
                        let preview = String(data: data.prefix(160), encoding: .utf8) ?? "<binary>"
                        PikminLog.write("tailscale status returned non-JSON: \(preview)")
                        continuation.resume(returning: ([], true))
                        return
                    }

                    guard let json = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                          let peerMap = json["Peer"] as? [String: [String: Any]] else {
                        continuation.resume(returning: ([], false))
                        return
                    }

                    var result: [(String, String)] = []
                    for (_, info) in peerMap {
                        let online = info["Online"] as? Bool ?? false
                        guard online else { continue }
                        let hostName = (info["HostName"] as? String) ?? "Tailscale Node"
                        if let ips = info["TailscaleIPs"] as? [String],
                           let ipv4 = ips.first(where: { !$0.contains(":") }) {
                            result.append((hostName, ipv4))
                        }
                    }
                    continuation.resume(returning: (result, false))
                } catch {
                    PikminLog.write("tailscale status error: \(error.localizedDescription)")
                    continuation.resume(returning: ([], true))
                }
            }
        }
        if shouldCooldown {
            tailscaleCooldownUntil = Date().addingTimeInterval(300)
        }
        return result
    }
}
