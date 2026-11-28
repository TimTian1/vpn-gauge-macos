import AppKit
import UniformTypeIdentifiers

enum ClashMiAccess {
    private static let bookmarkKey = "VPNGauge.clashMiServiceBookmark"
    private static let lock = NSLock()
    private static var file: SelectedFile?
    private static var needsReselection = false
    @MainActor private static var currentPanel: NSOpenPanel?

    private static var expectedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Group Containers/group.com.nebula.clashmi/service.json")
    }

    // Store the bookmark and its identity together. Existing installations
    // saved the raw bookmark bytes; bind the identity on their first verified,
    // non-stale restoration. No controller credentials are persisted here.
    private struct StoredBookmark: Codable {
        let bookmark: Data
        let identity: ClashMiFileIdentity

        func save() -> Bool {
            guard let data = try? PropertyListEncoder().encode(self) else { return false }
            UserDefaults.standard.set(data, forKey: bookmarkKey)
            return true
        }
    }

    final class SelectedFile {
        let url: URL
        private var identity: ClashMiFileIdentity?
        private let scoped: Bool

        init?(_ candidate: URL, expectedURL: URL, identity: ClashMiFileIdentity?, restoring: Bool,
              start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }) {
            guard candidate.isFileURL, candidate.standardizedFileURL.path == expectedURL.standardizedFileURL.path
            else { return nil }
            let acquired = start(candidate)
            // The interactive Open panel can already have granted access.
            // A restored bookmark must explicitly activate its scope before
            // even checking the protected path's metadata.
            guard !restoring || acquired else { return nil }
            url = candidate
            scoped = acquired
            self.identity = identity
        }

        func read() -> ClashMiServiceRead? {
            guard let result = readClashMiService(at: url, matching: identity) else { return nil }
            identity = result.identity
            return result
        }

        deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    }

    static var hasSelection: Bool { UserDefaults.standard.data(forKey: bookmarkKey) != nil }

    private static func makeBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                             includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func selectedConfig() -> ControllerConfig? {
        lock.lock()
        defer { lock.unlock() }
        guard !needsReselection else { return nil }
        if let file {
            guard let result = file.read() else { return invalidateSelection() }
            return result.config
        }
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        let record = try? PropertyListDecoder().decode(StoredBookmark.self, from: data)
        let bookmark = record?.bookmark ?? data
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              !stale || record != nil,
              let restored = SelectedFile(url, expectedURL: expectedURL, identity: record?.identity, restoring: true),
              let result = restored.read() else { return invalidateSelection() }
        if stale || record == nil {
            let saved = stale ? (try? makeBookmark(for: restored.url)) : bookmark
            guard let saved, StoredBookmark(bookmark: saved, identity: result.identity).save() else {
                return invalidateSelection()
            }
        }
        file = restored
        return result.config
    }

    private static func invalidateSelection() -> ControllerConfig? {
        file = nil
        needsReselection = true
        return nil
    }

    private static func remember(_ selected: URL) -> String? {
        guard let granted = SelectedFile(selected, expectedURL: expectedURL, identity: nil, restoring: false)
        else { return "请选择 Clash Mi 目录中的 service.json。" }
        guard let result = granted.read(), result.config != nil else {
            return "无法读取本机控制端口和口令。请确认 Clash Mi 已连接，再选择 service.json。"
        }
        guard let data = try? makeBookmark(for: granted.url) else {
            return "macOS 未能保存此文件的读取授权，请重新选择 service.json。"
        }
        lock.lock()
        defer { lock.unlock() }
        guard StoredBookmark(bookmark: data, identity: result.identity).save() else {
            return "未能保存所选文件的授权，请重试。"
        }
        file = granted
        needsReselection = false
        UserDefaults.standard.removeObject(forKey: "VPNGauge.clashMiLinked")
        return nil
    }

    @MainActor static func choose(completion: @escaping (Bool) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        if let currentPanel { currentPanel.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        currentPanel = panel
        panel.title = "连接 Clash Mi"
        panel.message = "选择 Clash Mi 的 service.json。组件仅保存这个文件的只读授权。"
        panel.prompt = "连接"
        panel.directoryURL = expectedURL.deletingLastPathComponent()
        panel.resolvesAliases = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            currentPanel = nil
            guard response == .OK, let selected = panel.url else { completion(false); return }
            if let problem = remember(selected) {
                let alert = NSAlert()
                alert.messageText = "未能连接 Clash Mi"
                alert.informativeText = problem
                alert.addButton(withTitle: "好")
                alert.runModal()
                completion(false)
            } else { completion(true) }
        }
    }
}
