import Foundation

struct ControllerConfig: Codable, Equatable {
    var label: String
    var host: String
    var port: Int
    var secret: String
    var proxyPort: Int

    var usable: Bool {
        return ["127.0.0.1", "::1", "localhost"].contains(host) && (1...65535).contains(port)
    }
    var address: String { host == "::1" ? "[::1]" : host }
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
    private func read<T: Decodable>(_ path: String, as: T.Type) throws -> T {
        guard config.usable, let url = URL(string: "http://\(config.address):\(config.port)/\(path)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        if !config.secret.isEmpty { request.setValue("Bearer " + config.secret, forHTTPHeaderField: "Authorization") }
        let reply = Reply()
        let task = session.dataTask(with: request) { data, response, error in
            if error == nil && (response as? HTTPURLResponse)?.statusCode == 200 { reply.data = data }
            reply.ready.signal()
        }
        task.resume()
        guard reply.ready.wait(timeout: .now() + 3) == .success else {
            task.cancel()
            throw URLError(.timedOut)
        }
        guard let data = reply.data else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static let transports: Set<String> = [
        "shadowsocks", "shadowsocksr", "snell", "socks5", "http", "https", "vmess", "vless",
        "trojan", "hysteria", "hysteria2", "wireguard", "tuic", "ssh", "mieru", "anytls",
        "sudoku", "masque", "trusttunnel", "shadowquic", "openvpn", "tailscale", "zerotier", "easytier", "gostrelay"
    ]

    func proxyConnections(forceTypes: Bool = false) throws -> [Connection] {
        if forceTypes || Date() >= nextUpdate {
            let map = try read("proxies", as: Catalogue.self)
            nodes = Set(map.proxies.compactMap { Self.transports.contains($0.value.type.lowercased()) ? $0.key : nil })
            nextUpdate = Date().addingTimeInterval(10)
        }
        let listing = try read("connections", as: Listing.self)
        return (listing.connections ?? []).filter { conn in conn.chains?.first.map(nodes.contains) == true }
    }

    // Test the specific established socket, including its local port, rather than guessing a rule.
    func path(localPort: Int) -> String? {
        for attempt in 0..<4 {
            if let flows = try? proxyConnections(forceTypes: attempt == 0),
               let found = flows.first(where: { c in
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
}

struct FlowMeter {
    private var old: [String: (Int64, Int64)] = [:]
    private var previous: TimeInterval?
    private var total = 0.0

    mutating func update(_ live: [Connection], at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TrafficReading {
        let dt = previous.map { time - $0 }
        let continuous = dt.map { $0 > 0 && $0 < 5 } == true
        var uploaded = 0.0, downloaded = 0.0
        var next: [String: (Int64, Int64)] = [:]
        for c in live where c.upload >= 0 && c.download >= 0 {
            if continuous {
                let baseline = old[c.id] ?? (0, 0)
                uploaded += Double(max(0, c.upload - baseline.0))
                downloaded += Double(max(0, c.download - baseline.1))
            }
            next[c.id] = (c.upload, c.download)
        }
        previous = time
        old = next
        total += uploaded + downloaded
        return TrafficReading(down: continuous ? downloaded / dt! : nil,
                              up: continuous ? uploaded / dt! : nil, bytes: total)
    }
}

final class TestPath {
    let check: (Int) -> String?
    var identity: String?
    var prepare: (() -> Void)?
    var finish: (() -> Bool)?
    init(_ check: @escaping (Int) -> String?) { self.check = check }

    func measure(mode: Int32, proxy: String) -> ProbeResult {
        identity = nil
        prepare?()
        var result = measurePath(mode, proxy, { raw, port in
            guard let raw = raw else { return 0 }
            let path = Unmanaged<TestPath>.fromOpaque(raw).takeUnretainedValue()
            path.identity = path.check(Int(port))
            return path.identity == nil ? 0 : 1
        }, Unmanaged.passUnretained(self).toOpaque())
        if result.state == 0 && finish?() == false { result.state = -3; identity = nil }
        return result
    }
}
