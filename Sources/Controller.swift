import Foundation

struct ControllerConfig: Codable, Equatable {
    var label: String
    var host: String
    var port: Int
    var secret: String
    var proxyPort: Int
    var serviceIdentity: ClashMiFileIdentity? = nil

    var usable: Bool {
        return ["127.0.0.1", "::1", "localhost"].contains(host) && (1...65535).contains(port)
    }
    var address: String { host == "::1" ? "[::1]" : host }

    func sameController(as other: ControllerConfig) -> Bool {
        host == other.host && port == other.port && secret == other.secret && serviceIdentity == other.serviceIdentity
    }
}

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct Connection: Decodable {
    struct Metadata: Decodable {
        var sourcePort: String?
        var sourceIP: String?
        var host: String?
        var destinationPort: String?
    }
    var id: String
    var upload: Int64
    var download: Int64
    var chains: [String]?
    var metadata: Metadata?
}
private struct Listing: Decodable { var connections: [Connection]? }
private struct Proxy: Decodable { var type: String }
private struct Catalogue: Decodable { var proxies: [String: Proxy] }
private struct RuntimePorts: Decodable {
    let mixed: Int?
    let http: Int?

    enum CodingKeys: String, CodingKey {
        case mixed = "mixed-port", http = "port"
    }
}

// Calls run on a worker queue. Controller data never goes to disk.
final class Controller {
    let config: ControllerConfig
    private let session: URLSession
    private var nodes = Set<String>()
    private var nextUpdate = Date.distantPast
    init(_ config: ControllerConfig) {
        self.config = config
        let options = URLSessionConfiguration.ephemeral
        options.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false]
        options.urlCredentialStorage = nil
        options.httpCookieStorage = nil
        options.timeoutIntervalForRequest = 2
        session = URLSession(configuration: options, delegate: LocalOnly(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    private final class Reply: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        var data: Data?
    }
    private func read<T: Decodable>(_ path: String, as: T.Type, until: TimeInterval?,
                                    cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) throws -> T {
        guard config.usable, let url = URL(string: "http://\(config.address):\(config.port)/\(path)") else {
            throw URLError(.badURL)
        }
        let budget = ProbeBudget.current
        let deadline = min(until ?? .infinity, budget?.deadline ?? .infinity, ProcessInfo.processInfo.systemUptime + 2)
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, budget?.stopState == nil else { throw URLError(.timedOut) }
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        request.timeoutInterval = remaining
        if !config.secret.isEmpty { request.setValue("Bearer " + config.secret, forHTTPHeaderField: "Authorization") }
        let reply = Reply()
        let task = session.dataTask(with: request) { data, response, error in
            if error == nil && (response as? HTTPURLResponse)?.statusCode == 200 { reply.data = data }
            reply.ready.signal()
        }
        task.resume()
        while true {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0, budget?.stopState == nil else {
                task.cancel()
                throw URLError(.timedOut)
            }
            if reply.ready.wait(timeout: .now() + min(left, 0.1)) == .success { break }
        }
        guard let data = reply.data else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func runtimeProxyPort() throws -> Int {
        guard !config.secret.isEmpty else { throw URLError(.userAuthenticationRequired) }
        let ports = try read("configs", as: RuntimePorts.self, until: nil, cachePolicy: .reloadIgnoringLocalCacheData)
        return [ports.mixed, ports.http].compactMap { $0 }.first { (1...65535).contains($0) } ?? 0
    }

    private static let transports: Set<String> = [
        "shadowsocks", "shadowsocksr", "snell", "socks5", "http", "https", "vmess", "vless",
        "trojan", "hysteria", "hysteria2", "wireguard", "tuic", "ssh", "mieru", "anytls",
        "sudoku", "masque", "trusttunnel", "shadowquic", "openvpn", "tailscale", "zerotier", "easytier", "gostrelay"
    ]

    func proxyConnections(forceTypes: Bool = false, until: TimeInterval? = nil) throws -> [Connection] {
        if forceTypes || Date() >= nextUpdate {
            let map = try read("proxies", as: Catalogue.self, until: until)
            nodes = Set(map.proxies.compactMap { Self.transports.contains($0.value.type.lowercased()) ? $0.key : nil })
            nextUpdate = Date().addingTimeInterval(10)
        }
        let listing = try read("connections", as: Listing.self, until: until)
        return (listing.connections ?? []).filter { conn in conn.chains?.first.map(nodes.contains) == true }
    }

    // Test the specific established socket, including its local port, rather than guessing a rule.
    func path(localPort: Int) -> String? {
        let deadline = min(ProcessInfo.processInfo.systemUptime + 1.5, ProbeBudget.current?.deadline ?? .infinity)
        for attempt in 0..<4 {
            guard ProcessInfo.processInfo.systemUptime < deadline, ProbeBudget.current?.stopState == nil,
                  let flows = try? proxyConnections(forceTypes: attempt == 0, until: deadline) else { return nil }
            if let found = flows.first(where: { c in
                   guard let m = c.metadata else { return false }
                   return m.sourcePort == String(localPort) && m.host?.lowercased() == "speed.cloudflare.com" &&
                          m.destinationPort == "443" && ["::1", "127.0.0.1", "::ffff:127.0.0.1"].contains(m.sourceIP ?? "")
               }) { return found.chains?.first }
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.08) }
        }
        return nil
    }
}

struct TrafficReading {
    var down: Double?
    var up: Double?
    var bytes: Double
    var sampledAt: TimeInterval
    var elapsed: TimeInterval?
}

// The listener is rediscovered from the authenticated controller. A short
// read failure can keep the last confirmed port; a confirmed zero disables it.
struct ClashProxyPort {
    private var port: Int?
    private var expires: TimeInterval = -.infinity
    private var nextCheck: TimeInterval = -.infinity

    mutating func refresh() { nextCheck = -.infinity }

    func known(at now: TimeInterval) -> Int? { now < expires ? port : nil }

    mutating func resolve(at now: TimeInterval, read: () throws -> Int) -> Int? {
        if now >= nextCheck {
            if let value = try? read() {
                port = value
                let interval: TimeInterval = value > 0 ? 30 : 5
                nextCheck = now + interval
                expires = nextCheck + (value > 0 ? FlowMeter.maximumGap : 0)
            } else {
                nextCheck = now + 5
            }
        }
        return known(at: now)
    }
}

struct FlowMeter {
    static let maximumGap: TimeInterval = 15
    private struct Counters {
        let upload: Int64
        let download: Int64
        let node: String?
    }
    private var old: [String: Counters] = [:]
    private var previous: TimeInterval?
    private var total = 0.0
    private var missed = false

    // Retain the observed session total across system sleep. The first fresh
    // reading starts a new baseline, so sleep never creates a false speed.
    mutating func resetBaseline() {
        old.removeAll(keepingCapacity: true)
        previous = nil
        missed = false
    }

    // A failed read is never a speed sample. Repeated failures cannot extend
    // the deadline beyond the last actual observation.
    @discardableResult
    mutating func missing(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let previous, time >= previous, time - previous <= Self.maximumGap else {
            resetBaseline()
            return false
        }
        missed = true
        return true
    }

    mutating func update(_ live: [Connection], at time: TimeInterval = ProcessInfo.processInfo.systemUptime,
                         maximumInterval: TimeInterval = .infinity) -> TrafficReading {
        let dt = previous.map { time - $0 }
        let limit = missed ? min(maximumInterval, Self.maximumGap) : maximumInterval
        var continuous = dt.map { $0.isFinite && $0 > 0 && $0 <= limit } == true
        var uploaded = 0.0, downloaded = 0.0
        var matched = false
        var next: [String: Counters] = [:]
        for c in live where c.upload >= 0 && c.download >= 0 {
            let now = Counters(upload: c.upload, download: c.download, node: c.chains?.first)
            next[c.id] = now
            guard continuous else { continue }
            if let last = old[c.id] {
                if missed && (last.node != now.node || c.upload < last.upload || c.download < last.download) {
                    continuous = false
                    continue
                }
                matched = true
                uploaded += Double(max(0, c.upload - last.upload))
                downloaded += Double(max(0, c.download - last.download))
            } else if !missed {
                uploaded += Double(c.upload)
                downloaded += Double(c.download)
            }
        }
        // Across a gap, new IDs may contain earlier lifetime bytes. Only a
        // surviving verified counter pair supports an interval measurement.
        if missed && !matched { continuous = false }
        previous = time
        old = next
        missed = false
        if continuous { total += uploaded + downloaded }
        return TrafficReading(down: continuous ? downloaded / dt! : nil,
                              up: continuous ? uploaded / dt! : nil, bytes: total,
                              sampledAt: time, elapsed: continuous ? dt : nil)
    }
}

// libcurl calls the pre-request proof synchronously. Local controller reads
// and OS snapshots on that same worker share its deadline and cancellation.
final class ProbeBudget {
    static let threadKey = "VPNGauge.activeProbeBudget"
    static var current: ProbeBudget? { Thread.current.threadDictionary[threadKey] as? ProbeBudget }
    let deadline: TimeInterval
    let isCancelled: () -> Bool
    init(timeout: TimeInterval, isCancelled: @escaping () -> Bool) {
        deadline = ProcessInfo.processInfo.systemUptime + timeout
        self.isCancelled = isCancelled
    }
    var remaining: TimeInterval { deadline - ProcessInfo.processInfo.systemUptime }
    var stopState: Int32? {
        if isCancelled() { return -5 }
        return remaining <= 0 ? -4 : nil
    }
}

final class TestPath {
    let check: (Int) -> String?
    var identity: String?
    var prepare: (() -> Void)?
    var finish: (() -> Bool)?
    private let recheck: ((Int) -> String?)?
    private let session: OpaquePointer?
    private var sessionProxy: String?
    private var sessionNode: String?
    private var verifiedPort: Int?
    private var changed = false

    init(_ check: @escaping (Int) -> String?) {
        self.check = check
        self.recheck = nil
        self.session = nil
    }

    init(check: @escaping (Int) -> String?, recheck: @escaping (Int) -> String?) {
        self.check = check
        self.recheck = recheck
        self.session = createProbeSession()
    }

    deinit { if let session { destroyProbeSession(session) } }

    private func authorize(port: Int, reused: Bool) -> Int32 {
        identity = nil
        let previousPort = verifiedPort
        verifiedPort = nil
        guard ProbeBudget.current?.stopState == nil, (1...65535).contains(port) else { return 0 }
        let node: String?
        if reused {
            guard previousPort == port, sessionNode != nil else { return 0 }
            node = recheck?(port)
        } else {
            node = check(port)
        }
        guard let node, !node.isEmpty else { return 0 }
        if recheck != nil {
            if let prior = sessionNode, prior != node {
                changed = true
                return 0
            }
            sessionNode = node
            verifiedPort = port
        }
        identity = node
        return 1
    }

    func measure(mode: Int32, proxy: String, timeout: TimeInterval? = nil,
                 isCancelled: @escaping () -> Bool = { false }) -> ProbeResult {
        identity = nil
        if recheck != nil {
            if let previous = sessionProxy, previous != proxy { changed = true }
            guard !changed else { return ProbeResult(state: -3, value: 0) }
            sessionProxy = proxy
        }
        let limit = timeout ?? (mode == 0 ? 6 : 18)
        guard limit.isFinite, limit > 0 else { return ProbeResult(state: -4, value: 0) }
        let budget = ProbeBudget(timeout: min(60, limit), isCancelled: isCancelled)
        let saved = Thread.current.threadDictionary[ProbeBudget.threadKey]
        Thread.current.threadDictionary[ProbeBudget.threadKey] = budget
        defer { Thread.current.threadDictionary[ProbeBudget.threadKey] = saved }

        let total = mode == 2 ? 4 * 1024 * 1024 : 8 * 1024 * 1024
        let firstBytes = mode == 0 ? 0 : 32 * 1024
        let first = sample(mode, proxy: proxy, bytes: firstBytes, limit: budget.remaining, budget: budget)
        guard mode != 0, first.state == 0, let firstNode = identity else { return first }

        // A small completed exchange also measures slow links. On faster
        // links, scale a fresh verified exchange toward two seconds of data.
        let target = Int(min(Double(total - firstBytes), first.value * 1_000_000 / 8 * 2))
        guard target >= firstBytes * 2, budget.remaining >= 3 else { return first }
        let larger = sample(mode, proxy: proxy, bytes: target, limit: min(9, budget.remaining - 0.8), budget: budget)
        if let stopped = budget.stopState { identity = nil; return ProbeResult(state: stopped, value: 0) }
        if let current = identity, current != firstNode { identity = nil; return ProbeResult(state: -3, value: 0) }
        if larger.state == 0 { return larger }
        // Keep a completed sample if the optional request could not prove its
        // route, but only when the source independently confirms the session
        // is still active. A failed optional request contributes zero bytes
        // to the reported speed.
        if [-1, -2, -4].contains(larger.state) {
            let confirmed = finish?()
            if let stopped = budget.stopState { identity = nil; return ProbeResult(state: stopped, value: 0) }
            if confirmed == false { identity = nil; return ProbeResult(state: -3, value: 0) }
            if identity == firstNode || confirmed == true {
                identity = firstNode
                return first
            }
        }
        return larger
    }

    private func sample(_ mode: Int32, proxy: String, bytes: Int, limit: TimeInterval,
                        budget: ProbeBudget) -> ProbeResult {
        identity = nil
        let end = min(budget.deadline, ProcessInfo.processInfo.systemUptime + limit)
        if let stopped = budget.stopState { return ProbeResult(state: stopped, value: 0) }
        prepare?()
        let left = end - ProcessInfo.processInfo.systemUptime
        if let stopped = budget.stopState { return ProbeResult(state: stopped, value: 0) }
        guard left > 0 else { return ProbeResult(state: -4, value: 0) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let milliseconds = max(1, Int(left * 1000))
        let cancelled: ProbeCancellation = { _ in ProbeBudget.current?.isCancelled() == true ? 1 : 0 }
        if changed { return ProbeResult(state: -3, value: 0) }
        var result: ProbeResult
        if let session {
            result = measurePathSampleInSession(session, mode, proxy, { raw, port, reused in
                guard let raw else { return 0 }
                return Unmanaged<TestPath>.fromOpaque(raw).takeUnretainedValue()
                    .authorize(port: Int(port), reused: reused != 0)
            }, context, milliseconds, cancelled, bytes)
        } else {
            result = measurePathSample(mode, proxy, { raw, port in
                guard let raw else { return 0 }
                return Unmanaged<TestPath>.fromOpaque(raw).takeUnretainedValue()
                    .authorize(port: Int(port), reused: false)
            }, context, milliseconds, cancelled, bytes)
        }
        if changed { result = ProbeResult(state: -3, value: 0); identity = nil }
        if result.state == 0 && finish?() == false { result.state = -3; identity = nil }
        if let stopped = budget.stopState { result = ProbeResult(state: stopped, value: 0); identity = nil }
        return result
    }
}
