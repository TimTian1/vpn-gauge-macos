import Darwin
import Foundation

enum DiagnosticClient: String {
    case aw, clashMi, unrecognized

    var label: String {
        switch self {
        case .aw: return "阿伟云"
        case .clashMi: return "Clash Mi"
        case .unrecognized: return "未确认客户端"
        }
    }
}

enum DiagnosticReason: String {
    case ready, baseline, noVPN, awCoreUnavailable, awSettingsUnavailable, awListenerMismatch
    case sampleMissing, identifyingRelay, unverifiedRelay, needsConfiguration, configurationUnreadable
    case controllerUnavailable, unknown

    var label: String {
        switch self {
        case .ready: return "采样已就绪"
        case .baseline: return "正在建立流量基线"
        case .noVPN: return "未识别到已连接的 VPN"
        case .awCoreUnavailable: return "未确认阿伟云内核"
        case .awSettingsUnavailable: return "无法使用阿伟云当前配置"
        case .awListenerMismatch: return "本机代理与阿伟云监听端口未匹配"
        case .sampleMissing: return "未取得流量计数"
        case .identifyingRelay: return "正在识别代理节点"
        case .unverifiedRelay: return "代理路径尚未确认"
        case .needsConfiguration: return "Clash Mi 需要连接配置"
        case .configurationUnreadable: return "无法读取 Clash Mi 连接配置"
        case .controllerUnavailable: return "Clash Mi 统计接口暂时不可用"
        case .unknown: return "原因待确认"
        }
    }
}

enum DiagnosticProbeFailure: String {
    case pathUnverified, nodeChanged, timedOut, transferFailed, cancelled

    var label: String {
        switch self {
        case .pathUnverified: return "测速路径未确认"
        case .nodeChanged: return "测速期间节点发生变化"
        case .timedOut: return "测速超时"
        case .transferFailed: return "部分或全部测速传输未完成"
        case .cancelled: return "测速已取消"
        }
    }
}

final class TelemetryDiagnostics {
    private struct Instant {
        let tick: TimeInterval
        let date: Date
    }

    private struct Direction: OptionSet {
        let rawValue: Int
        static let down = Self(rawValue: 1)
        static let up = Self(rawValue: 2)
        var code: String { self == .down ? "down" : self == .up ? "up" : "both" }
        var label: String { self == .down ? "下载" : self == .up ? "上传" : "上下行" }
    }

    private struct Gap {
        let since: Instant
        let firstClient: DiagnosticClient
        let firstReason: DiagnosticReason
        var direction: Direction
        var reason: DiagnosticReason
        var announced = false
        var reportedReasons: Set<DiagnosticReason> = []
    }

    private struct Poll {
        let since: Instant
        var announced = false
    }

    private let directory: URL
    private var currentFile: URL { directory.appendingPathComponent("Diagnostics.log") }
    private let threshold: TimeInterval
    private let maxBytes: Int
    private let uptime: () -> TimeInterval
    private let wallTime: () -> Date
    private let queue = DispatchQueue(label: "local.vpngauge.diagnostics", qos: .utility)
    private let timer: DispatchSourceTimer
    private let formatter = ISO8601DateFormatter()
    private var active = false
    private var sleeping = false
    private var client: DiagnosticClient = .unrecognized
    // Directions with the same onset share an entry until one of them recovers.
    private var gaps: [Gap] = []
    private var poll: Poll?
    private var shortGaps: [(since: Instant, direction: Direction)] = []
    private var nextShortGapReport: TimeInterval = 0

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/VPNGauge", isDirectory: true),
         threshold: TimeInterval = 10, maxBytes: Int = 262144,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         wallTime: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.threshold = threshold
        self.maxBytes = maxBytes
        self.uptime = uptime
        self.wallTime = wallTime
        timer = DispatchSource.makeTimerSource(queue: queue)
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = self.now()
            self.check(at: now)
            self.armTimer()
        }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
    }

    deinit { timer.cancel() }

    private func now() -> Instant { Instant(tick: uptime(), date: wallTime()) }

    // Capture observation time on arrival. A busy disk must not lengthen a recorded outage.
    private func enqueue(_ body: @escaping (Instant) -> Void) {
        let instant = now()
        queue.async {
            body(instant)
            self.armTimer()
        }
    }

    func start() {
        enqueue { now in
            guard !self.active else { return }
            self.active = true
            self.sleeping = false
            self.client = .unrecognized
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            self.log("start", at: now, fields: version.map { "version=\($0)" } ?? "", description: "组件已启动")
        }
    }

    func sleep() {
        enqueue { now in
            guard self.active, !self.sleeping else { return }
            self.check(at: now)
            self.endAllGaps(at: now, end: "sleep")
            self.poll = nil
            self.sleeping = true
            self.log("sleep", at: now, description: "Mac 进入睡眠")
        }
    }

    func wake() {
        enqueue { now in
            guard self.active else { return }
            // Some wake notifications arrive without a matching sleep notification.
            self.endAllGaps(at: now, end: "wake")
            self.poll = nil
            self.sleeping = false
            self.client = .unrecognized
            self.log("wake", at: now, description: "Mac 已唤醒")
        }
    }

    func stop() {
        let instant = now()
        queue.sync {
            guard active else { return }
            check(at: instant)
            endAllGaps(at: instant, end: "stop")
            poll = nil
            active = false
            log("stop", at: instant, description: "组件已退出")
            armTimer()
        }
    }

    func pollStarted() {
        enqueue { now in
            guard self.active, !self.sleeping, self.poll == nil else { return }
            self.poll = Poll(since: now)
        }
    }

    func observe(client next: DiagnosticClient, reason: DiagnosticReason, download: Double?, upload: Double?) {
        var missing: Direction = []
        if !Self.hasRate(download) { missing.insert(.down) }
        if !Self.hasRate(upload) { missing.insert(.up) }
        enqueue { now in
            guard self.active, !self.sleeping else { return }
            self.check(at: now)
            if let poll = self.poll, poll.announced {
                self.log("sample_resumed", at: now, fields: self.interval(since: poll.since, until: now),
                         description: "采样已返回")
            }
            self.poll = nil
            self.updateGaps(missing: missing, client: next, reason: reason, at: now)
        }
    }

    private func updateGaps(missing: Direction, client next: DiagnosticClient, reason: DiagnosticReason, at now: Instant) {
        let previous = client
        if previous != next { clearShortGaps() }
        var newMissing = missing
        var pending: [Gap] = []
        for var gap in gaps {
            let restored = gap.direction.subtracting(missing)
            if !restored.isEmpty, gap.announced {
                var completed = gap
                completed.direction = restored
                finish(completed, client: previous, at: now, end: previous == next ? nil : "clientChanged")
            } else if !restored.isEmpty, previous == next, !gap.announced {
                recordShortGap(gap, restored: restored, at: now)
            }
            gap.direction.formIntersection(missing)
            guard !gap.direction.isEmpty else { continue }
            newMissing.subtract(gap.direction)
            gap.reason = reason
            if gap.announced, gap.reportedReasons.insert(reason).inserted {
                gapEvent("blank_status", gap, client: next, at: now, description: "空白状态更新")
            }
            pending.append(gap)
        }
        if !newMissing.isEmpty {
            pending.append(Gap(since: now, firstClient: next, firstReason: reason, direction: newMissing, reason: reason))
        }
        client = next
        gaps = pending
    }

    private func clearShortGaps() {
        shortGaps.removeAll(keepingCapacity: true)
        nextShortGapReport = 0
    }

    // Record a cluster of short dropouts that would each fall below the long-gap threshold.
    private func recordShortGap(_ gap: Gap, restored: Direction, at now: Instant) {
        guard now.tick >= nextShortGapReport, client != .unrecognized, gap.firstClient == client,
              now.tick > gap.since.tick, gap.firstReason != .baseline || gap.reason != .baseline else { return }
        shortGaps.removeAll { now.tick - $0.since.tick > 60 }
        if let index = shortGaps.firstIndex(where: { $0.since.tick == gap.since.tick }) {
            shortGaps[index].direction.formUnion(restored)
        } else {
            shortGaps.append((gap.since, restored))
        }
        guard shortGaps.count >= 3, let start = shortGaps.map(\.since).min(by: { $0.tick < $1.tick }) else { return }
        let directions = shortGaps.reduce(Direction()) { $0.union($1.direction) }
        let reason = gap.reason == .baseline ? gap.firstReason : gap.reason
        let fields = "client=\(client.rawValue) direction=\(directions.code) episodes=\(shortGaps.count) reason=\(reason.rawValue) "
            + interval(since: start, until: now)
        log("intermittent_samples", at: now, fields: fields, description: "\(client.label) · 一分钟内多次短暂缺少读数 · \(reason.label)")
        shortGaps.removeAll(keepingCapacity: true)
        nextShortGapReport = now.tick + 60
    }

    private static func hasRate(_ value: Double?) -> Bool {
        guard let value else { return false }
        return value.isFinite && value >= 0
    }

    func checkNow() { enqueue { self.check(at: $0) } }

    func bandwidthFailed(client: DiagnosticClient, reason: DiagnosticProbeFailure) {
        enqueue { now in
            guard self.active else { return }
            self.log("bandwidth_failed", at: now, fields: "client=\(client.rawValue) reason=\(reason.rawValue)",
                     description: "\(client.label) · \(reason.label)")
        }
    }

    private func check(at now: Instant) {
        for index in gaps.indices where !gaps[index].announced && now.tick - gaps[index].since.tick >= threshold {
            gaps[index].announced = true
            gaps[index].reportedReasons.insert(gaps[index].reason)
            gapEvent("blank_start", gaps[index], client: client, at: now, description: "持续空白")
        }
        if var poll, !poll.announced, now.tick - poll.since.tick >= threshold {
            poll.announced = true
            self.poll = poll
            log("sample_stalled", at: now,
                fields: "client=\(client.rawValue) reason=pollStalled " + interval(since: poll.since, until: now),
                description: "\(client.label) · 采样迟迟未返回")
        }
    }

    private func armTimer() {
        var due = gaps.filter { !$0.announced }.map { $0.since.tick + threshold }.min()
        if let poll, !poll.announced { due = min(due ?? .infinity, poll.since.tick + threshold) }
        if let due {
            timer.schedule(deadline: .now() + max(0, due - uptime()), leeway: .milliseconds(150))
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    private func endAllGaps(at now: Instant, end: String) {
        clearShortGaps()
        for gap in gaps where gap.announced { finish(gap, client: client, at: now, end: end) }
        gaps.removeAll()
    }

    private func finish(_ gap: Gap, client: DiagnosticClient, at now: Instant, end: String?) {
        let fields = end.map { " end=\($0)" } ?? ""
        gapEvent(end == nil ? "blank_recovered" : "blank_end", gap, client: client, at: now, extra: fields,
                 description: end == nil ? "读数已恢复" : "本次观测已结束")
    }

    private func interval(since start: Instant, until end: Instant) -> String {
        let seconds = Int(max(0, end.tick - start.tick).rounded(.down))
        return "since=\(formatter.string(from: start.date)) seconds=\(seconds)"
    }

    private func gapEvent(_ event: String, _ gap: Gap, client: DiagnosticClient, at now: Instant, extra: String = "", description: String) {
        let fields = "client=\(client.rawValue) direction=\(gap.direction.code) reason=\(gap.reason.rawValue) "
            + interval(since: gap.since, until: now) + extra
            + (client == gap.firstClient ? "" : " first_client=\(gap.firstClient.rawValue)")
            + (gap.reason == gap.firstReason ? "" : " first_reason=\(gap.firstReason.rawValue)")
        let detail = event == "blank_recovered" || event == "blank_end" ? "此前的状态为" + gap.reason.label : gap.reason.label
        log(event, at: now, fields: fields,
            description: "\(client.label) · \(gap.direction.label)\(description) · \(detail)")
    }

    private func log(_ event: String, at now: Instant, fields: String = "", description: String) {
        let line = "\(formatter.string(from: now.date)) event=\(event) \(fields) | \(description)\n"
        try? accessFile(appending: Data(line.utf8))
    }

    func openLog() throws -> URL {
        try queue.sync {
            try accessFile(appending: nil)
            return currentFile
        }
    }

    // Lock the private directory so rotation and append also agree across app instances.
    private func accessFile(appending data: Data?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let dir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw posixError() }
        defer { Darwin.close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        if info.st_mode & 0o777 != 0o700, fchmod(dir, 0o700) != 0 { throw posixError() }
        guard flock(dir, LOCK_EX) == 0 else { throw posixError() }
        defer { flock(dir, LOCK_UN) }

        func openCurrent() throws -> FileHandle {
            let fd = openat(dir, "Diagnostics.log", O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw posixError() }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1 else { throw CocoaError(.fileWriteNoPermission) }
            if info.st_mode & 0o777 != 0o600, fchmod(fd, 0o600) != 0 { throw posixError() }
            return file
        }

        var file = try openCurrent()
        guard let data else { return }
        if info.st_size > 0 && info.st_size + Int64(data.count) > Int64(maxBytes) {
            guard renameat(dir, "Diagnostics.log", dir, "Diagnostics.previous.log") == 0 else { throw posixError() }
            file = try openCurrent()
        }
        try file.write(contentsOf: data)
    }

    private func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
