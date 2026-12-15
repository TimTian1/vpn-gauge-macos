import Darwin
import Foundation
import SystemConfiguration

// Match the provider's bundle ID in the current network set. A running GUI or
// the presence of an old profile does not establish that this tunnel is active.
func clashMiIsActive() -> Bool {
    guard let store = SCDynamicStoreCreate(nil, "VPNGauge" as CFString, nil, nil),
          let interfaces = SCDynamicStoreCopyMultiple(
              store, nil, ["Setup:/Network/Service/[^/]+/Interface"] as CFArray
          ) as? [String: [String: Any]] else { return false }

    for (path, info) in interfaces where info["SubType"] as? String == "com.nebula.clashmi" {
        let parts = path.split(separator: "/")
        guard parts.count == 5, let connection = SCNetworkConnectionCreateWithServiceID(
            nil, String(parts[3]) as CFString, nil, nil
        ) else { continue }
        if SCNetworkConnectionGetStatus(connection) == .connected { return true }
    }
    return false
}

private struct ClashMiService: Decodable {
    let control_port: Int
    let secret: String
}

enum ClashMiConnection {
    case configured(ControllerConfig)
    case service(ControllerConfig)
}

private struct ClashMiCore: Decodable {
    let controller: String?
    let mixed: Int?
    let http: Int?
    let secret: String?

    enum CodingKeys: String, CodingKey {
        case controller = "external-controller", mixed = "mixed-port", http = "port", secret
    }
}

private func decodeFile<T: Decodable>(_ url: URL, as type: T.Type) -> T? {
    guard url.isFileURL, let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
}

struct ClashMiFileIdentity: Codable, Equatable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(_ entry: stat) {
        guard entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == getuid(),
              entry.st_nlink == 1, entry.st_mode & 0o002 == 0 else { return nil }
        device = entry.st_dev
        inode = entry.st_ino
        birthSeconds = entry.st_birthtimespec.tv_sec
        birthNanoseconds = entry.st_birthtimespec.tv_nsec
    }
}

struct ClashMiServiceRead {
    let identity: ClashMiFileIdentity
    let config: ControllerConfig?
}

// Compare the directory entry with the open descriptor both before and after
// reading. JSON is always decoded from that descriptor, never by reopening the path.
func readClashMiService(at url: URL, matching expected: ClashMiFileIdentity?) -> ClashMiServiceRead? {
    guard url.isFileURL else { return nil }
    let path = url.path
    var entry = stat(), opened = stat()
    guard lstat(path, &entry) == 0, let identity = ClashMiFileIdentity(entry),
          expected == nil || identity == expected else { return nil }
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { _ = close(fd) }
    guard fstat(fd, &opened) == 0, ClashMiFileIdentity(opened) == identity else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let data: Data
    do { data = try handle.readToEnd() ?? Data() } catch { return nil }
    guard lstat(path, &entry) == 0, ClashMiFileIdentity(entry) == identity else { return nil }
    guard let service = try? JSONDecoder().decode(ClashMiService.self, from: data),
          (1...65535).contains(service.control_port),
          !service.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          service.secret.rangeOfCharacter(from: .controlCharacters) == nil else {
        // The writer may be updating this same file in place. Its identity and
        // read grant are still valid, and a later sample can see the full JSON.
        return ClashMiServiceRead(identity: identity, config: nil)
    }
    let config = ControllerConfig(label: "Clash Mi", host: "127.0.0.1", port: service.control_port,
                                  secret: service.secret, proxyPort: 0, serviceIdentity: identity)
    return ClashMiServiceRead(identity: identity, config: config)
}

func clashMiServiceConfig(at url: URL) -> ControllerConfig? {
    readClashMiService(at: url, matching: nil)?.config
}

func clashMiConnection(connected: Bool) -> ClashMiConnection? {
    guard connected else { return nil }
    if ClashMiAccess.hasSelection {
        return ClashMiAccess.selectedConfig().map(ClashMiConnection.service)
    }
    // Modern macOS protects other apps' containers. Wait for an explicit
    // single-file selection instead of asking the system from the polling loop.
    if #available(macOS 15, *) { return nil }
    return activeClashMi(connected: true).map(ClashMiConnection.configured)
}

func activeClashMi(connected: Bool = clashMiIsActive(), folder: URL? = nil) -> ControllerConfig? {
    guard connected else { return nil }
    let folder = folder ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.nebula.clashmi", isDirectory: true)
    return clashMiConfiguration(in: folder)
}

func clashMiConfiguration(in folder: URL) -> ControllerConfig? {
    guard let service = decodeFile(folder.appendingPathComponent("service.json"), as: ClashMiService.self) else { return nil }
    let core = decodeFile(folder.appendingPathComponent("service_core_patch_final.json"), as: ClashMiCore.self)
        ?? decodeFile(folder.appendingPathComponent("service_core_setting.json"), as: ClashMiCore.self)
    let endpoint = core?.controller ?? "127.0.0.1:\(service.control_port)"
    guard let separator = endpoint.lastIndex(of: ":"), let port = Int(endpoint[endpoint.index(after: separator)...]),
          port == service.control_port, (1...65535).contains(port) else { return nil }

    let loopback: String
    switch endpoint[..<separator].lowercased() {
    case "127.0.0.1", "localhost", "0.0.0.0", "", "*": loopback = "127.0.0.1"
    case "[::1]", "[::]": loopback = "::1"
    default: return nil
    }
    // The effective configuration is generated at service start. During a
    // rewrite inconsistent settings are retried on the next discovery pass.
    if let secret = core?.secret, secret != service.secret { return nil }
    let proxyPort = [core?.mixed, core?.http].compactMap { $0 }.first { (1...65535).contains($0) } ?? 0
    return ControllerConfig(label: "Clash Mi", host: loopback, port: port,
                            secret: service.secret, proxyPort: proxyPort)
}
