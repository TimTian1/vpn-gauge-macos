import AppKit
import CryptoKit
import Darwin
import SystemConfiguration

struct AWFlow {
    let key: String
    let peer: String
    let peerPort: Int
    let received: Double
    let sent: Double
}

struct AWObservation {
    let flows: [AWFlow]
    let localReceived: Double?
    let localSent: Double?
    // Kernel counters for every non-loopback UDP socket, including wildcard
    // sockets. A different dictionary rejects the calibration interval.
    let udpCounters: [String: [Double]]
}

struct SocketRow {
    var key: String
    var local: (host: String, port: Int)?
    var remote: (host: String, port: Int)?
    var interface: String
    var state: String
    var received: Double?
    var sent: Double?
}

private func awCorePID(of app: NSRunningApplication) -> pid_t? {
    guard let bundle = app.bundleURL else { return nil }
    let expected = bundle.appendingPathComponent("Contents/MacOS/AWCloudCore").resolvingSymlinksInPath().path
    var pids = [pid_t](repeating: 0, count: 64)
    let result = pids.withUnsafeMutableBytes { proc_listchildpids(app.processIdentifier, $0.baseAddress, Int32($0.count)) }
    guard result > 0, result < pids.count else { return nil }
    let candidates = pids.prefix(Int(result)).filter { child in
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(child, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path) == expected
    }
    return candidates.count == 1 ? candidates.first : nil
}

private func endpoint(_ text: Substring, ipv6: Bool) -> (host: String, port: Int)? {
    // nettop renders IPv6 as address.port and IPv4 as address:port.
    let delimiter: Character = ipv6 && !text.contains("]") ? "." : ":"
    guard let i = text.lastIndex(of: delimiter), let port = Int(text[text.index(after: i)...]),
          (1...65535).contains(port) else { return nil }
    let host = String(text[..<i]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    return (host, port)
}

// Drain stdout while the child is running. Waiting for EOF first would leave
// the statistics worker stuck forever if nettop stopped writing or exiting.
func boundedOutput(_ command: Process, timeout: TimeInterval) -> Data? {
    let budget = ProbeBudget.current
    let deadline = min(ProcessInfo.processInfo.systemUptime + timeout, budget?.deadline ?? .infinity)
    guard deadline.isFinite, deadline > ProcessInfo.processInfo.systemUptime, budget?.stopState == nil else { return nil }
    let pipe = Pipe(), finished = DispatchSemaphore(value: 0)
    command.standardOutput = pipe
    command.standardError = FileHandle.nullDevice
    command.terminationHandler = { _ in finished.signal() }
    let fd = pipe.fileHandleForReading.fileDescriptor
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
    do { try command.run() } catch { return nil }
    var exited = false
    defer {
        if !exited && command.isRunning {
            // SIGKILL also handles a suspended reader. Foundation reaps the
            // child via its termination handler even if kernel exit is delayed.
            _ = Darwin.kill(command.processIdentifier, SIGKILL)
            _ = finished.wait(timeout: .now() + 0.12)
        }
        try? pipe.fileHandleForReading.close()
    }
    var bytes = Data(), chunk = [UInt8](repeating: 0, count: 32 * 1024)
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    while budget?.stopState == nil {
        let left = deadline - ProcessInfo.processInfo.systemUptime
        guard left > 0 else { return nil }
        let ready = poll(&descriptor, 1, Int32(max(1, min(60, left * 1000))))
        if ready < 0 && errno == EINTR { continue }
        if ready == 0 { continue }
        guard ready > 0, descriptor.revents & Int16(POLLNVAL | POLLERR) == 0 else { return nil }
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
        guard n >= 0, bytes.count + n <= 4 * 1024 * 1024 else { return nil }
        if n > 0 {
            bytes.append(contentsOf: chunk.prefix(n))
            continue
        }
        while budget?.stopState == nil {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            if finished.wait(timeout: .now() + min(0.05, remaining)) == .success {
                exited = true
                return command.terminationStatus == 0 ? bytes : nil
            }
        }
        return nil
    }
    return nil
}

let awCounterTimeout: TimeInterval = 0.75

private func awRows(_ pid: pid_t) -> [SocketRow]? {
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
    command.arguments = ["-n", "-L", "1", "-p", String(pid), "-x", "-J", "interface,state,bytes_in,bytes_out"]
    guard let bytes = boundedOutput(command, timeout: awCounterTimeout),
          let data = String(data: bytes, encoding: .utf8) else { return nil }
    let lines = data.split(whereSeparator: \.isNewline)
    guard let header = lines.first, lines.dropFirst().first?.hasPrefix("AWCloudCore.\(pid),") == true else { return nil }
    let columns = header.split(separator: ",", omittingEmptySubsequences: false)
    guard let i = columns.firstIndex(of: "interface"), let s = columns.firstIndex(of: "state"),
          let r = columns.firstIndex(of: "bytes_in"), let w = columns.firstIndex(of: "bytes_out") else { return nil }
    var rows = [SocketRow]()
    for line in lines.dropFirst(2) {
        let fields = line.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count > max(i,s,r,w), let key = fields.first else { return nil }
        let ipv6 = key.hasPrefix("tcp6 ") || key.hasPrefix("udp6 ")
        guard ipv6 || key.hasPrefix("tcp4 ") || key.hasPrefix("udp4 "),
              let arrow = key.range(of: "<->") else { return nil }
        let localText = key[key.index(key.startIndex, offsetBy: 5)..<arrow.lowerBound]
        let local = endpoint(localText, ipv6: ipv6)
        let remote = endpoint(key[arrow.upperBound...], ipv6: ipv6)
        rows.append(SocketRow(key: String(key), local: local, remote: remote,
                              interface: String(fields[i]), state: String(fields[s]),
                              received: Double(fields[r]), sent: Double(fields[w])))
    }
    return rows
}

private func loopback(_ host: String) -> Bool {
    if host == "localhost" || host == "::1" { return true }
    let prefix = "::ffff:"
    let candidate = host.hasPrefix(prefix) ? String(host.dropFirst(prefix.count)) : host
    var address = in_addr()
    return inet_pton(AF_INET, candidate, &address) == 1 && UInt32(bigEndian: address.s_addr) >> 24 == 127
}

struct AWSnapshot {
    let id: String
    let proxyPort: Int
    let rows: [SocketRow]
    var corePID: pid_t? = nil

    // Only passive readings may ignore other peers. A completed, unrelated
    // socket sometimes appears with empty counters for one kernel snapshot.
    func passiveCounters(for endpoint: AWEndpoint) -> AWObservation? {
        guard id == endpoint.session, proxyPort == endpoint.proxyPort else { return nil }
        let relevant = rows.filter { row in
            guard row.key.hasPrefix("tcp"), row.interface != "lo0", row.state != "Listen" else { return false }
            guard let remote = row.remote else { return true } // An unknown TCP peer cannot safely be excluded.
            return remote.host == endpoint.peer && remote.port == endpoint.port
        }
        return AWSnapshot(id: id, proxyPort: proxyPort, rows: relevant).observation()
    }

    // This can justify discarding an incomplete *pre-handshake* baseline and
    // reading once more. The filtered table itself can never authorize traffic.
    var hasOnlyClosedHTTPSCounterGaps: Bool {
        let other = rows.filter { row in
            !(row.key.hasPrefix("tcp") && row.state == "Closed" && row.remote?.port == 443 &&
              (row.received == nil || row.sent == nil))
        }
        return other.count < rows.count && AWSnapshot(id: id, proxyPort: proxyPort, rows: other).observation() != nil
    }

    // An active route proof additionally requires the accepted loopback
    // connection and the external counters from this very same kernel read.
    func observation(localPort: Int? = nil) -> AWObservation? {
        var localReceived: Double?
        var localSent: Double?
        if let localPort {
            let accepted = rows.filter {
                $0.key.hasPrefix("tcp") && $0.state == "Established" && $0.interface == "lo0"
                    && $0.local?.port == proxyPort && $0.local.map { loopback($0.host) } == true
                    && $0.remote?.port == localPort && $0.remote.map { loopback($0.host) } == true
            }
            guard accepted.count == 1, let socket = accepted.first,
                  let received = socket.received, let sent = socket.sent else { return nil }
            localReceived = received
            localSent = sent
        }
        var udp = [String: [Double]](), flows = [AWFlow]()
        var tcpKeys = Set<String>()
        for row in rows where row.interface != "lo0" {
            if row.remote.map({ loopback($0.host) }) == true { continue }
            guard row.state != "Listen" else { continue }
            guard let received = row.received, let sent = row.sent,
                  received.isFinite, sent.isFinite, received >= 0, sent >= 0 else { return nil }
            if row.key.hasPrefix("udp") {
                let identifier = row.key + "|" + row.interface
                guard udp[identifier] == nil else { return nil }
                udp[identifier] = [received, sent]
            } else {
                guard let peer = row.remote, tcpKeys.insert(row.key).inserted else { return nil }
                flows.append(AWFlow(key: row.key, peer: peer.host, peerPort: peer.port, received: received, sent: sent))
            }
        }
        return AWObservation(flows: flows, localReceived: localReceived, localSent: localSent, udpCounters: udp)
    }
}

enum AWCapture {
    case inactive(DiagnosticReason)
    case missingCounters(session: String)
    case verified(AWSnapshot)

    var sessionID: String? {
        switch self {
        case .inactive: return nil
        case let .missingCounters(session): return session
        case let .verified(snapshot): return snapshot.id
        }
    }

    var snapshot: AWSnapshot? {
        if case let .verified(value) = self { return value }
        return nil
    }
}

// The system proxy, owning app/core PID and selected configuration identify
// the session independently of the statistics subprocess. Only a verified
// listener in a fresh socket table can supply a proof or byte counters.
func awCapture() -> AWCapture {
    guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return .inactive(.unknown) }
    guard (settings["HTTPSEnable"] as? NSNumber)?.boolValue == true,
          let host = settings["HTTPSProxy"] as? String, loopback(host),
          let port = settings["HTTPSPort"] as? Int, (1...65535).contains(port) else { return .inactive(.noVPN) }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.awcloud.client")
    guard !apps.isEmpty else { return .inactive(.noVPN) }
    guard apps.count == 1, let app = apps.first, let pid = awCorePID(of: app) else {
        return .inactive(.awCoreUnavailable)
    }
    let prefs = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/com.awcloud.client.plist")
    guard let data = try? Data(contentsOf: prefs),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let raw = plist["flutter.config"] as? String,
          let config = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
          let current = config["currentProfileId"] as? String,
          let profiles = config["profiles"] as? [[String: Any]],
          let profile = profiles.first(where: { $0["id"] as? String == current }),
          let map = profile["selectedMap"] as? [String: String], !map.isEmpty,
          let clash = config["patchClashConfig"] as? [String: Any], let mode = clash["mode"] as? String,
          ["rule","global"].contains(mode.lowercased()) else { return .inactive(.awSettingsUnavailable) }
    let identity: [String: Any] = ["pid": pid, "port": port, "profile": current, "map": map, "mode": mode]
    guard let serialized = try? JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys]) else {
        return .inactive(.awSettingsUnavailable)
    }
    let fingerprint = Data(SHA256.hash(data: serialized)).base64EncodedString()
    guard let rows = awRows(pid) else { return .missingCounters(session: fingerprint) }
    guard rows.contains(where: {
        $0.state == "Listen" && $0.local?.port == port && $0.local.map { loopback($0.host) } == true
    }) else { return .inactive(.awListenerMismatch) }
    return .verified(AWSnapshot(id: fingerprint, proxyPort: port, rows: rows, corePID: pid))
}

func awSnapshot() -> AWSnapshot? { awCapture().snapshot }

// A cheap wake-up hint only. CPU time never supplies a network reading.
func awCoreWork(_ pid: pid_t) -> UInt64? {
    var usage = rusage_info_v0()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
        }
    }
    guard status == 0 else { return nil }
    return usage.ri_user_time + usage.ri_system_time
}
