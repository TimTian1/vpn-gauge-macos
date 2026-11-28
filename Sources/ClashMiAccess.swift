import AppKit
import LocalAuthentication
import Security
import UniformTypeIdentifiers

enum ClashMiAccess {
    private static let selectionKey = "VPNGauge.clashMiLinked"
    private static let lock = NSLock()
    private static var cached: ControllerConfig?
    private static var nextRead: TimeInterval = 0
    @MainActor private static var currentPanel: NSOpenPanel?

    private struct LocalCredential: Codable {
        var port: Int
        var secret: String
    }

    private static var keychainItem: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.vpngauge.desktop.clashmi",
         kSecAttrAccount as String: "loopback-controller"]
    }

    static var hasSelection: Bool { UserDefaults.standard.bool(forKey: selectionKey) }

    static func selectedConfig() -> ControllerConfig? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let now = ProcessInfo.processInfo.systemUptime
        guard hasSelection, now >= nextRead else { return nil }
        nextRead = now + 5
        var query = keychainItem
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data,
              let record = try? JSONDecoder().decode(LocalCredential.self, from: data),
              (1...65535).contains(record.port), !record.secret.isEmpty else { return nil }
        let config = ControllerConfig(label: "Clash Mi", host: "127.0.0.1", port: record.port,
                                      secret: record.secret, proxyPort: 0)
        cached = config
        return config
    }

    private static func remember(_ config: ControllerConfig) -> Bool {
        guard let data = try? JSONEncoder().encode(LocalCredential(port: config.port, secret: config.secret)) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrLabel as String: "VPN Gauge · Clash Mi"]
        var item = keychainItem
        item.merge(attrs) { _, new in new }
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(keychainItem as CFDictionary, attrs as CFDictionary)
        }
        guard status == errSecSuccess else { return false }
        cached = config
        UserDefaults.standard.set(true, forKey: selectionKey)
        return true
    }

    @MainActor static func choose(completion: @escaping (Bool) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        if let currentPanel { currentPanel.makeKeyAndOrderFront(nil); return }
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.nebula.clashmi", isDirectory: true)
        let expected = folder.appendingPathComponent("service.json")
        let panel = NSOpenPanel()
        currentPanel = panel
        panel.title = "连接 Clash Mi"
        panel.message = "选择 Clash Mi 的 service.json。本机控制端口和口令将保存到这台 Mac 的钥匙串。"
        panel.prompt = "连接"
        panel.directoryURL = folder
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            currentPanel = nil
            guard response == .OK, let selected = panel.url else { completion(false); return }
            let scoped = selected.startAccessingSecurityScopedResource()
            defer { if scoped { selected.stopAccessingSecurityScopedResource() } }
            let problem: String?
            if selected.standardizedFileURL.path != expected.standardizedFileURL.path {
                problem = "请选择 Clash Mi 目录中的 service.json。"
            } else if let config = clashMiServiceConfig(at: selected) {
                problem = remember(config) ? nil : "无法将连接信息存入登录钥匙串。请解锁钥匙串后重试。"
            } else {
                problem = "无法读取有效的本机控制端口和口令。请确认 Clash Mi 已连接，再选择 service.json。"
            }
            if let problem {
                let alert = NSAlert()
                alert.messageText = "未能连接 Clash Mi"
                alert.informativeText = problem
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
            completion(problem == nil)
        }
    }
}
