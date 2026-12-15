import AppKit
import UniformTypeIdentifiers

enum ClashMiAccess {
    private static let bookmarkKey = "VPNGauge.clashMiServiceBookmark"
    static let serviceReplaced = Notification.Name("VPNGauge.clashMiServiceReplaced")
    private static let selection = Selection(expectedURL: expectedURL, defaults: .standard)
    @MainActor private static var currentPanel: NSOpenPanel?

    private static var expectedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Group Containers/group.com.nebula.clashmi/service.json")
    }

    // Persist only the single-file read grant and its identity, never credentials.
    private struct StoredBookmark: Codable {
        let bookmark: Data
        let identity: ClashMiFileIdentity
    }

    final class SelectedFile {
        let url: URL
        private var identity: ClashMiFileIdentity?
        private let scoped: Bool
        private var replacement: DispatchSourceFileSystemObject?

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

        // Wake a deeply idle widget when Clash Mi swaps the file. The event
        // is only a hint. Reading the replacement still requires a fresh scope.
        func watchReplacement() {
            guard let identity else { return }
            let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { return }
            var entry = stat()
            guard fstat(fd, &entry) == 0, ClashMiFileIdentity(entry) == identity else {
                close(fd)
                return
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.rename, .delete, .revoke], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler {
                NotificationCenter.default.post(name: ClashMiAccess.serviceReplaced, object: identity)
            }
            replacement = source
            source.resume()
        }

        deinit {
            replacement?.cancel()
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    final class Selection {
        private let expectedURL: URL
        private let defaults: UserDefaults
        private let lock = NSLock()
        private var file: SelectedFile?
        private var nextRestore: TimeInterval = 0
        private var retryDelay: TimeInterval = 1

        init(expectedURL: URL, defaults: UserDefaults) {
            self.expectedURL = expectedURL
            self.defaults = defaults
        }

        var hasSelection: Bool { defaults.data(forKey: bookmarkKey) != nil }

        func read(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ControllerConfig? {
            lock.lock()
            defer { lock.unlock() }
            if let file, let result = file.read() { return result.config }
            // A missing file during replacement is temporary. Keep the saved
            // bookmark and retry without opening a chooser or polling the disk in a loop.
            file = nil
            guard now >= nextRestore, let data = defaults.data(forKey: bookmarkKey) else { return nil }
            if let config = restore(data) { return config }
            nextRestore = now + retryDelay
            retryDelay = min(8, retryDelay * 2)
            return nil
        }

        private func restore(_ data: Data) -> ControllerConfig? {
            let record = try? PropertyListDecoder().decode(StoredBookmark.self, from: data)
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: record?.bookmark ?? data,
                                     options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }

            // A stale bookmark can describe the new file at the same path.
            // Rebind only after macOS has granted the exact service.json URL
            // and its current descriptor has supplied a complete configuration.
            let expected = stale ? nil : record?.identity
            guard let granted = SelectedFile(url, expectedURL: expectedURL, identity: expected, restoring: true),
                  let result = granted.read(), let config = result.config else { return nil }
            if stale || record == nil {
                guard save(granted, result: result) else { return nil }
            }
            adopt(granted)
            return config
        }

        private func save(_ granted: SelectedFile, result: ClashMiServiceRead) -> Bool {
            guard let data = try? granted.url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                           includingResourceValuesForKeys: nil, relativeTo: nil),
                  let current = granted.read(), current.identity == result.identity, current.config == result.config,
                  let encoded = try? PropertyListEncoder().encode(StoredBookmark(bookmark: data, identity: result.identity))
            else { return false }
            defaults.set(encoded, forKey: bookmarkKey)
            return true
        }

        private func adopt(_ granted: SelectedFile) {
            file = granted
            nextRestore = 0
            retryDelay = 1
            granted.watchReplacement()
        }

        func remember(_ selected: URL) -> String? {
            guard let granted = SelectedFile(selected, expectedURL: expectedURL, identity: nil, restoring: false)
            else { return "请选择 Clash Mi 目录中的 service.json。" }
            guard let result = granted.read(), result.config != nil else {
                return "无法读取本机控制端口和口令。请确认 Clash Mi 已连接，再选择 service.json。"
            }
            lock.lock()
            defer { lock.unlock() }
            guard save(granted, result: result) else {
                return "macOS 未能保存此文件的读取授权，请重新选择 service.json。"
            }
            adopt(granted)
            defaults.removeObject(forKey: "VPNGauge.clashMiLinked")
            return nil
        }
    }

    static var hasSelection: Bool { selection.hasSelection }
    static func selectedConfig() -> ControllerConfig? { selection.read() }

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
            if let problem = selection.remember(selected) {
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
