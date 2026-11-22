import AppKit

private func byteText(_ n: Double, rate: Bool = false) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var scaled = max(0, n), index = 0
    while scaled >= 1000 && index < units.count - 1 { scaled /= 1000; index += 1 }
    let digits = index == 0 || scaled >= 100 ? 0 : 1
    return String(format: "%.*f %@%@", digits, scaled, units[index], rate ? "/s" : "")
}

private struct ActiveSource: Equatable {
    var config: ControllerConfig?
    var endpoint: AWEndpoint?
    var label: String
}

private struct LiveSample {
    var source: ActiveSource
    var summary: String
    var reading: TrafficReading?
}

// Each instance is confined to the statistics queue (or the synchronous diagnostic).
private final class Monitor: @unchecked Sendable {
    private var previous: ActiveSource?
    private var controller: Controller?
    private var meter = FlowMeter()
    private let tunnel = AWMonitor()

    func refresh() { tunnel.refresh() }

    func sample() -> LiveSample {
        let mi = clashMiIsActive()
        let config = mi ? activeClashMi() : nil
        if let config = config {
            let source = ActiveSource(config: config, endpoint: nil, label: config.label)
            if previous != source {
                meter = FlowMeter()
                controller = Controller(config)
            }
            previous = source
            if let items = try? controller?.proxyConnections() {
                return LiveSample(source: source, summary: config.label, reading: meter.update(items))
            }
            meter = FlowMeter()
            return LiveSample(source: source, summary: config.label + " · 统计接口未就绪")
        }
        controller = nil
        if mi {
            let source = ActiveSource(config: nil, endpoint: nil, label: "Clash Mi")
            previous = source
            return LiveSample(source: source, summary: "Clash Mi · 等待本机统计接口")
        }
        let sample = tunnel.sample()
        let source = ActiveSource(config: nil, endpoint: sample.endpoint, label: "阿伟云")
        previous = source
        return LiveSample(source: source, summary: sample.label, reading: sample.reading)
    }
}

private struct RouteProbe {
    let proxy: String
    let test: TestPath
    init?(_ source: ActiveSource) {
        if let c = source.config, c.usable, (1...65535).contains(c.proxyPort) {
            let controller = Controller(c)
            proxy = "http://\(c.address):\(c.proxyPort)"
            test = TestPath { controller.path(localPort: $0) }
        } else if let endpoint = source.endpoint {
            let proof = AWProof(endpoint)
            proxy = endpoint.proxy
            test = TestPath(proof.check)
            test.prepare = proof.prepare
            test.finish = proof.finish
        } else { return nil }
    }
}
private struct Measurement {
    var latency: Double?
    var down: Double?
    var up: Double?
    var node: String?
    var issue: String?
}
private func testSource(_ source: ActiveSource, run: ProbeRun,
                        update: (ProbeStage, Double, String) -> Void) -> Measurement {
    guard let probe = RouteProbe(source) else { return Measurement(issue: "等待可验证的 VPN 路径") }
    var result = Measurement()
    for stage in run.bandwidth ? ProbeStage.allCases : [.latency] {
        guard run.beginStage(stage) else { break }
        let attempts = run.bandwidth && source.endpoint != nil ? 3 : 1
        var response = ProbeResult(state: -1, value: 0)
        for attempt in 0..<attempts {
            let remaining = run.remaining()
            guard remaining > 0 else { break }
            response = probe.test.measure(mode: Int32(stage.rawValue), proxy: probe.proxy,
                                          timeout: remaining, isCancelled: { run.stopReason() != nil })
            // Ambiguous pre-request attribution can be retried within this stage's deadline.
            if response.state != -2 || attempt + 1 == attempts { break }
            Thread.sleep(forTimeInterval: min(0.15, run.remaining()))
        }
        if run.stopReason() != nil { break }
        guard response.state == 0, let node = probe.test.identity else {
            switch response.state {
            case -4: result.issue = stage.timeoutText
            case -3: return Measurement(issue: "节点已切换，请重测")
            case -2: result.issue = "路径未确认，请重试"
            default: result.issue = stage == .upload ? "上传失败，可重试" : (stage == .download ? "下载失败，可重试" : "延迟探测失败，可重试")
            }
            break
        }
        if let old = result.node, old != node { return Measurement(issue: "节点已切换，请重测") }
        result.node = node
        switch stage {
        case .latency: result.latency = response.value
        case .download: result.down = response.value
        case .upload: result.up = response.value
        }
        update(stage, response.value, node)
    }
    if case let .timedOut(stage)? = run.stopReason() { result.issue = stage.timeoutText }
    return result
}

@MainActor
private final class App: NSObject, NSApplicationDelegate {
    private var ui: WidgetUI!
    private let monitor = Monitor()
    private let polling = DispatchQueue(label: "VPNGauge.statistics", qos: .utility)
    private var timer: Timer?
    private var pollingNow = false
    private var source: ActiveSource?
    private var view = WidgetSnapshot(canTest: false)
    private var summary = ""
    private var schedule = ProbeSchedule()
    private let probeWorker = DispatchQueue(label: "VPNGauge.measurement", qos: .utility)
    private var watchdogReported: ProbeRun?
    private var deadlineTimer: DispatchSourceTimer?
    private var measurementActivity: NSObjectProtocol?
    private var lastLatency = Date.distantPast
    private var nextLatency = Date.distantPast
    private var capacityNode: String?
    private var measureOnLaunch = CommandLine.arguments.contains("--measure-once")
    private var capacityStamp = ""
    private var probeStatus = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        ui = WidgetUI()
        ui.onSpeedTest = { [weak self] in self?.requestBandwidth() }
        ui.onRefresh = { [weak self] in
            guard let self else { return }
            self.nextLatency = .distantPast
            let monitor = self.monitor
            self.polling.async { monitor.refresh() }
            self.tick()
        }
        ui.onQuit = { NSApplication.shared.terminate(nil) }
        ui.render(view)
        ui.show()
        tick()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ui?.reveal()
        return true
    }
    private func clearCapacity() {
        view.upCapacity = "—"
        view.downCapacity = "—"
        capacityNode = nil
        capacityStamp = ""
    }
    private func tick() {
        guard !pollingNow else { return }
        pollingNow = true
        let monitor = self.monitor
        polling.async {
            let result = monitor.sample()
            DispatchQueue.main.async { self.receive(result) }
        }
    }
    private func receive(_ sample: LiveSample) {
        pollingNow = false
        if source != sample.source {
            source = sample.source
            view = WidgetSnapshot()
            clearCapacity()
            schedule.invalidate()
            disarmWatchdog()
            probeStatus = ""
            nextLatency = .distantPast
            lastLatency = .distantPast
        }
        summary = sample.summary
        let r = sample.reading
        if Date().timeIntervalSince(lastLatency) >= 120 { view.latency = "—" }
        view.download = r?.down.map { byteText($0, rate: true) } ?? "—"
        view.upload = r?.up.map { byteText($0, rate: true) } ?? "—"
        view.total = r.map { byteText($0.bytes) } ?? "—"
        view.canTest = r != nil && (sample.source.endpoint != nil || (sample.source.config?.proxyPort ?? 0) > 0)
        view.downSamples = Array((view.downSamples + [r?.down]).suffix(60))
        view.upSamples = Array((view.upSamples + [r?.up]).suffix(60))
        if view.canTest && measureOnLaunch {
            measureOnLaunch = false
            requestBandwidth()
        }
        if r == nil {
            schedule.invalidate()
            disarmWatchdog()
            view.busy = false
            view.latency = "—"
            view.retry = false
            probeStatus = ""
            clearCapacity()
        } else if !view.busy && schedule.worker == nil && Date() >= nextLatency {
            nextLatency = Date().addingTimeInterval(60)
            if view.canTest { startTest(bandwidth: false) }
        }
        paint()
    }
    private func paint() {
        view.status = summary
        if view.busy, schedule.pendingUntil != nil { view.timestamp = "正在准备测速" }
        else if view.busy, let worker = schedule.worker { view.timestamp = worker.progress() }
        else { view.timestamp = probeStatus.isEmpty ? capacityStamp : probeStatus }
        ui.render(view)
    }

    private func armWatchdog(userInitiated: Bool) {
        if userInitiated && measurementActivity == nil {
            measurementActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "测量 VPN 带宽")
        }
        guard deadlineTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(80))
        timer.setEventHandler { [weak self] in self?.checkWatchdog() }
        deadlineTimer = timer
        timer.resume()
    }

    private func disarmWatchdog() {
        deadlineTimer?.cancel()
        deadlineTimer = nil
        if let activity = measurementActivity {
            ProcessInfo.processInfo.endActivity(activity)
            measurementActivity = nil
        }
    }

    private func checkWatchdog(at now: TimeInterval = probeNow()) {
        if schedule.expirePending(at: now) {
            view.busy = false
            view.retry = true
            probeStatus = "上次测速清理中，可重试"
        }
        if let worker = schedule.worker, watchdogReported !== worker,
           case let .timedOut(stage)? = worker.stopReason(at: now) {
            watchdogReported = worker
            if worker.bandwidth && schedule.pendingUntil == nil {
                view.busy = false
                view.retry = true
                probeStatus = stage.timeoutText
            }
        }
        if schedule.pendingUntil == nil && schedule.worker?.stopReason(at: now) != nil { disarmWatchdog() }
        paint()
    }

    private func requestBandwidth() {
        guard view.canTest, !view.busy else { return }
        if schedule.worker != nil {
            guard schedule.queueManual() else { return }
            armWatchdog(userInitiated: true)
            view.busy = true
            view.retry = false
            paint()
        } else { startTest(bandwidth: true) }
    }

    private func apply(_ stage: ProbeStage, value: Double, node: String) {
        if let old = capacityNode, old != node { clearCapacity() }
        switch stage {
        case .latency:
            lastLatency = Date()
            view.latency = String(format: "%.0f ms", value)
            let stamp = DateFormatter()
            stamp.dateFormat = "HH:mm"
            view.latencyDetail = "经代理到 Cloudflare 的 HTTPS 往返（不含握手），" + stamp.string(from: lastLatency) + " 测得"
        case .download:
            capacityNode = node
            view.downCapacity = String(format: "%.1f Mbps", value)
            let time = DateFormatter()
            time.dateFormat = "HH:mm"
            capacityStamp = time.string(from: Date()) + " 测得"
        case .upload:
            view.upCapacity = String(format: "%.1f Mbps", value)
        }
    }

    private func startTest(bandwidth: Bool) {
        guard let source, view.canTest, let run = schedule.begin(bandwidth: bandwidth) else { return }
        watchdogReported = nil
        armWatchdog(userInitiated: bandwidth)
        if bandwidth {
            clearCapacity()
            view.busy = true
            view.retry = false
            probeStatus = ""
            paint()
        }
        probeWorker.async {
            let result = testSource(source, run: run) { stage, value, node in
                DispatchQueue.main.async {
                    guard self.source == source, self.schedule.accepts(run) else { return }
                    self.apply(stage, value: value, node: node)
                    self.paint()
                }
            }
            DispatchQueue.main.async {
                guard self.schedule.worker === run else { return }
                let now = probeNow()
                self.checkWatchdog(at: now)
                let present = self.source == source && self.schedule.accepts(run, at: now)
                let next = self.schedule.release(run, at: now)
                self.disarmWatchdog()
                self.watchdogReported = nil
                if self.source == source { self.nextLatency = Date().addingTimeInterval(60) }
                self.view.busy = false
                if present {
                    if result.latency == nil && Date().timeIntervalSince(self.lastLatency) >= 120 { self.view.latency = "—" }
                    if result.issue == "节点已切换，请重测" { self.clearCapacity() }
                    if bandwidth {
                        self.probeStatus = result.issue ?? ""
                        self.view.retry = result.issue != nil
                    }
                }
                self.paint()
                if next && self.view.canTest { self.startTest(bandwidth: true) }
            }
        }
    }
}

private func diagnostic() {
    let monitor = Monitor()
    var live = monitor.sample()
    // Allow asynchronous relay calibration to complete on clients without a controller.
    let deadline = Date().addingTimeInterval(22)
    while live.reading == nil && live.summary.contains("正在识别") && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.4)
        live = monitor.sample()
    }
    print("client=\(live.source.label) telemetry=\(live.reading == nil ? "unavailable" : "connected")")
    if CommandLine.arguments.contains("--test-bandwidth") {
        let result = testSource(live.source, run: ProbeRun(bandwidth: true, at: probeNow())) { _, _, _ in }
        print("https_ms=\(result.latency.map { String(format: "%.0f", $0) } ?? "—") down_Mbps=\(result.down.map { String(format: "%.1f", $0) } ?? "—") up_Mbps=\(result.up.map { String(format: "%.1f", $0) } ?? "—")")
        if let issue = result.issue { print(issue); exit(2) }
    }
    if live.reading == nil { exit(1) }
}

if CommandLine.arguments.contains("--diagnose") {
    diagnostic()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = App()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
