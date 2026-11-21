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
private func testSource(_ source: ActiveSource, bandwidth: Bool,
                        stage: @escaping (String) -> Void) -> Measurement {
    guard let probe = RouteProbe(source) else { return Measurement(issue: "等待可验证的 VPN 路径") }
    var result = Measurement()
    for mode in (bandwidth ? [0, 1, 2] : [0]) {
        if bandwidth { stage(["验证路径", "正在测下载", "正在测上传"][mode]) }
        var response = probe.test.measure(mode: Int32(mode), proxy: probe.proxy)
        // A gated-out handshake never sent a request body. Retry ambiguous
        // attribution for manual tests when other connections open concurrently.
        if bandwidth, source.endpoint != nil {
            for _ in 0..<4 where response.state == -2 {
                Thread.sleep(forTimeInterval: 0.15)
                response = probe.test.measure(mode: Int32(mode), proxy: probe.proxy)
            }
        }
        guard response.state == 0, let node = probe.test.identity else {
            result.issue = response.state == -3 ? "节点已切换，请重测" : (response.state == -2 ? "路径未确认" : "测速服务未响应")
            break
        }
        if let old = result.node, old != node { return Measurement(issue: "节点已切换，请重测") }
        result.node = node
        switch mode {
        case 0: result.latency = response.value
        case 1: result.down = response.value
        default: result.up = response.value
        }
    }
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
    private var probeID: UUID?
    private var lastLatency = Date.distantPast
    private var nextLatency = Date.distantPast
    private var capacityNode: String?
    private var pendingTest = false
    private var measureOnLaunch = CommandLine.arguments.contains("--measure-once")
    private var capacityStamp = ""
    private var probeStatus = ""
    private var bannerUntil = Date.distantPast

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
            probeID = nil
            pendingTest = false
            probeStatus = ""
            bannerUntil = .distantPast
            nextLatency = .distantPast
            lastLatency = .distantPast
        }
        summary = sample.summary
        let r = sample.reading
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
            view.latency = "—"
            clearCapacity()
        } else if !view.busy && probeID == nil && Date() >= nextLatency {
            nextLatency = Date().addingTimeInterval(60)
            if view.canTest { startTest(bandwidth: false) }
        }
        paint()
    }
    private func paint() {
        view.status = summary
        view.timestamp = view.busy || Date() < bannerUntil ? probeStatus : capacityStamp
        ui.render(view)
    }
    private func requestBandwidth() {
        guard !view.busy else { return }
        if probeID != nil {
            pendingTest = true
            view.busy = true
            probeStatus = "等待延迟探测"
            paint()
        } else { startTest(bandwidth: true) }
    }
    private func startTest(bandwidth: Bool) {
        guard let s = source else { return }
        let id = UUID()
        probeID = id
        if bandwidth { view.busy = true; probeStatus = "验证路径"; paint() }
        DispatchQueue.global(qos: .utility).async {
            let measurement = testSource(s, bandwidth: bandwidth) { text in
                DispatchQueue.main.async {
                    guard self.probeID == id else { return }
                    self.probeStatus = text
                    self.paint()
                }
            }
            DispatchQueue.main.async {
                guard self.probeID == id else { return }
                self.probeID = nil
                self.view.busy = false
                self.nextLatency = Date().addingTimeInterval(60)
                if let latency = measurement.latency {
                    self.lastLatency = Date()
                    self.view.latency = String(format: "%.0f ms", latency)
                    let stamp = DateFormatter()
                    stamp.dateFormat = "HH:mm:ss"
                    self.view.latencyDetail = "经代理到 Cloudflare 的 HTTPS 往返（不含握手），" + stamp.string(from: self.lastLatency) + " 测得"
                } else if Date().timeIntervalSince(self.lastLatency) >= 120 { self.view.latency = "—" }
                if let old = self.capacityNode, let new = measurement.node, old != new { self.clearCapacity() }
                if bandwidth {
                    self.clearCapacity()
                    self.capacityNode = measurement.node
                    if let down = measurement.down { self.view.downCapacity = String(format: "%.1f Mbps", down) }
                    if let up = measurement.up { self.view.upCapacity = String(format: "%.1f Mbps", up) }
                    if let issue = measurement.issue {
                        self.probeStatus = issue
                        self.bannerUntil = Date().addingTimeInterval(20)
                    }
                    if measurement.down != nil || measurement.up != nil {
                        let time = DateFormatter()
                        time.dateFormat = "HH:mm"
                        self.capacityStamp = time.string(from: Date()) + " 测得"
                    }
                }
                self.paint()
                if self.pendingTest {
                    self.pendingTest = false
                    self.startTest(bandwidth: true)
                }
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
        let result = testSource(live.source, bandwidth: true, stage: { _ in })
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
