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

func clashMiServiceConfig(at url: URL) -> ControllerConfig? {
    guard let service = decodeFile(url, as: ClashMiService.self),
          (1...65535).contains(service.control_port),
          !service.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          service.secret.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
    // Only the selected file is authorized. Obtain the proxy port separately
    // from the authenticated controller, and never take its host from this file.
    return ControllerConfig(label: "Clash Mi", host: "127.0.0.1", port: service.control_port,
                            secret: service.secret, proxyPort: 0)
}

func clashMiConnection(connected: Bool) -> ClashMiConnection? {
    guard connected else { return nil }
    if ClashMiAccess.hasSelection {
        return ClashMiAccess.selectedConfig().map(ClashMiConnection.service)
    }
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
