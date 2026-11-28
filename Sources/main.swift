import AppKit
import OSLog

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
    var setupAction: ClashMiSetupAction?
    var transient = false
}

// Each instance is confined to the statistics queue (or the synchronous diagnostic).
private final class Monitor: @unchecked Sendable {
    private var previous: ActiveSource?
    private var controller: Controller?
    private var meter = FlowMeter()
    private var tunnel = AWMonitor()
    private var runtimePort: Int?
    private var nextPortCheck = Date.distantPast
    private var lastClashReading: TimeInterval?

    func refresh() {
        nextPortCheck = .distantPast
        tunnel.refresh()
    }

    func resetSamplingBaseline() {
        meter.resetBaseline()
        lastClashReading = nil
        nextPortCheck = .distantPast
        tunnel.resetSamplingBaseline()
    }

    private func sampleClashMi(_ config: ControllerConfig, discoverPort: Bool) -> LiveSample {
        if controller?.config != config {
            controller = Controller(config)
            meter = FlowMeter()
            lastClashReading = nil
            runtimePort = nil
            nextPortCheck = .distantPast
        }
        var effective = config
        guard let controller, let flows = try? controller.proxyConnections() else {
            meter.resetBaseline()
            nextPortCheck = .distantPast
            if let lastClashReading, ProcessInfo.processInfo.systemUptime - lastClashReading < 5,
               let previous, (previous.config?.proxyPort ?? 0) > 0 {
                return LiveSample(source: previous, summary: "Clash Mi · 暂缺采样", transient: true)
            }
            runtimePort = nil
            effective.proxyPort = 0
            let source = ActiveSource(config: effective, endpoint: nil, label: config.label)
            return LiveSample(source: source, summary: "Clash Mi · 无法访问统计接口", setupAction: .reselect)
        }

        // Read traffic before querying optional speed-test settings. Either API
        // can be unavailable independently; only the transfer needs a proxy port.
        let reading = meter.update(flows)
        lastClashReading = reading.sampledAt
        if discoverPort || !(1...65535).contains(config.proxyPort) {
            if Date() >= nextPortCheck {
                runtimePort = try? controller.runtimeProxyPort()
                nextPortCheck = Date().addingTimeInterval((runtimePort ?? 0) > 0 ? 30 : 5)
            }
            effective.proxyPort = runtimePort ?? 0
        }

        let source = ActiveSource(config: effective, endpoint: nil, label: config.label)
        if effective.proxyPort == 0 {
            if runtimePort == 0 {
                return LiveSample(source: source, summary: "Clash Mi · 请开启 HTTP 或混合端口", reading: reading)
            }
            return LiveSample(source: source, summary: "Clash Mi · 无法读取测速端口", reading: reading,
                              setupAction: .reselect)
        }
        return LiveSample(source: source, summary: config.label, reading: reading)
    }

    func sample() -> LiveSample {
        let mi = clashMiIsActive()
        if mi && previous?.label == "阿伟云" {
            tunnel.resetSamplingBaseline()
            tunnel = AWMonitor()
        }
        if mi {
            let sample: LiveSample
            switch clashMiConnection(connected: true) {
            case let .configured(config):
                sample = sampleClashMi(config, discoverPort: false)
            case let .service(config):
                sample = sampleClashMi(config, discoverPort: true)
            case nil:
                controller = nil
                let source = ActiveSource(config: nil, endpoint: nil, label: "Clash Mi")
                if ClashMiAccess.hasSelection {
                    sample = LiveSample(source: source, summary: "Clash Mi · 无法读取所选配置", setupAction: .reselect)
                } else {
                    sample = LiveSample(source: source, summary: "Clash Mi · 需要连接配置", setupAction: .connect)
                }
            }
            previous = sample.source
            return sample
        }
        controller = nil
        let sample = tunnel.sample()
        let source = ActiveSource(config: nil, endpoint: sample.endpoint, label: "阿伟云")
        previous = source
        return LiveSample(source: source, summary: sample.label, reading: sample.reading, transient: sample.transient)
    }
}

private struct RouteProbe {
    let proxy: String
    let test: TestPath
    init?(_ source: ActiveSource) {
        if let c = source.config, c.usable, (1...65535).contains(c.proxyPort) {
            let controller = Controller(c)
            proxy = "http://\(c.address):\(c.proxyPort)"
            test = TestPath(check: controller.path(localPort:), recheck: controller.path(localPort:))
        } else if let endpoint = source.endpoint {
            let proof = AWProof(endpoint)
            proxy = endpoint.proxy
            test = TestPath(check: proof.check, recheck: proof.recheck)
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
    let report = runProbeStages(run, retryPath: source.endpoint != nil, request: { stage, seconds, cancelled in
        let response = probe.test.measure(mode: Int32(stage.rawValue), proxy: probe.proxy,
                                          timeout: seconds, isCancelled: cancelled)
        return StageResponse(state: response.state, value: response.value, node: probe.test.identity)
    }, update: update)
    return Measurement(latency: report.values[.latency], down: report.values[.download],
                       up: report.values[.upload], node: report.node, issue: report.issue)
}

@MainActor
private final class App: NSObject, NSApplicationDelegate {
    private var ui: WidgetUI!
    private let monitor = Monitor()
    private let polling = DispatchQueue(label: "VPNGauge.statistics", qos: .utility)
    private var timer: Timer?
    private var pollingNow = false
    private var sleeping = false
    private var pollGeneration: UInt = 0
    private let samplingLog = Logger(subsystem: "local.vpngauge.desktop", category: "Sampling")
    private var lastScheduledInterval: TimeInterval = 1
    private var cadence = SamplingCadence()
    private var history = RateHistory()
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
    private var choosingConfig = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        ui = WidgetUI()
        ui.onSpeedTest = { [weak self] in self?.requestBandwidth() }
        ui.onClashMiSetup = { [weak self] in self?.chooseClashMi() }
        ui.onRefresh = { [weak self] in
            guard let self else { return }
            self.nextLatency = .distantPast
            let monitor = self.monitor
            self.polling.async { monitor.refresh() }
            self.sampleImmediately()
        }
        ui.onQuit = { NSApplication.shared.terminate(nil) }
        ui.render(view)
        ui.show()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        tick()
        if CommandLine.arguments.contains("--connect-clash-mi") {
            DispatchQueue.main.async { self.chooseClashMi() }
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ui?.reveal()
        return true
    }
    private func chooseClashMi() {
        guard !choosingConfig, !view.busy else { return }
        choosingConfig = true
        paint()
        ClashMiAccess.choose { [weak self] selected in
            guard let self else { return }
            self.choosingConfig = false
            if selected {
                // An outstanding sample might still refer to the old selection.
                self.pollGeneration &+= 1
                self.schedule.invalidate()
                self.disarmWatchdog()
                self.nextLatency = .distantPast
                self.view.canTest = false
                let monitor = self.monitor
                self.polling.async { monitor.refresh() }
                self.sampleImmediately()
            }
            self.paint()
        }
    }

    private func clearCapacity() {
        view.upCapacity = "—"
        view.downCapacity = "—"
        capacityNode = nil
        capacityStamp = ""
    }
    private func recordInterval() {
        guard lastScheduledInterval != cadence.interval else { return }
        lastScheduledInterval = cadence.interval
        samplingLog.debug("interval=\(Int(self.cadence.interval), privacy: .public)s")
    }

    private func sampleImmediately() {
        cadence.reset()
        recordInterval()
        timer?.invalidate()
        timer = nil
        tick()
    }

    @objc private func willSleep() {
        sleeping = true
        pollGeneration &+= 1
        timer?.invalidate()
        timer = nil
        schedule.invalidate()
        disarmWatchdog()
        view.busy = false
        view.canTest = false
    }

    @objc private func didWake() {
        // Also handle a wake callback delivered without a matching willSleep.
        willSleep()
        sleeping = false
        source = nil
        history = RateHistory()
        lastLatency = .distantPast
        nextLatency = .distantPast
        clearCapacity()
        probeStatus = ""
        view = WidgetSnapshot(canTest: false)
        summary = "重新识别 VPN"
        paint()
        let monitor = self.monitor
        polling.async { monitor.resetSamplingBaseline() }
        sampleImmediately()
    }

    @objc private func timerFired(_ fired: Timer) {
        guard timer === fired else { return }
        timer = nil
        tick()
    }

    private func schedulePoll(started: TimeInterval) {
        recordInterval()
        let wait = max(0.05, started + cadence.interval - ProcessInfo.processInfo.systemUptime)
        let next = Timer(timeInterval: wait, target: self, selector: #selector(timerFired(_:)),
                         userInfo: nil, repeats: false)
        next.tolerance = min(0.15, wait * 0.08)
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func tick() {
        guard !sleeping, !pollingNow else { return }
        pollingNow = true
        let generation = pollGeneration
        let started = ProcessInfo.processInfo.systemUptime
        let monitor = self.monitor
        polling.async {
            let result = monitor.sample()
            DispatchQueue.main.async {
                guard !self.sleeping, self.pollGeneration == generation else {
                    self.pollingNow = false
                    self.tick()
                    return
                }
                self.receive(result)
                self.pollingNow = false
                self.schedulePoll(started: started)
            }
        }
    }
    private func receive(_ sample: LiveSample) {
        if source != sample.source {
            source = sample.source
            cadence.reset()
            history = RateHistory()
            view = WidgetSnapshot()
            clearCapacity()
            schedule.invalidate()
            disarmWatchdog()
            probeStatus = ""
            nextLatency = .distantPast
            lastLatency = .distantPast
        }
        summary = sample.summary
        view.setupAction = sample.setupAction
        let r = sample.reading
        cadence.observe(down: r?.down, up: r?.up, elapsed: r?.elapsed, forceFast: view.busy)
        if Date().timeIntervalSince(lastLatency) >= cadence.automaticLatencyInterval + 60 { view.latency = "—" }
        view.download = r?.down.map { byteText($0, rate: true) } ?? "—"
        view.upload = r?.up.map { byteText($0, rate: true) } ?? "—"
        if !sample.transient { view.total = r.map { byteText($0.bytes) } ?? "—" }
        // A short gap in the passive counters does not invalidate an active
        // route. The measurement worker verifies its own connection before use.
        view.canTest = (r != nil || sample.transient) &&
            (sample.source.endpoint != nil || (sample.source.config?.proxyPort ?? 0) > 0)
        history.append(down: r?.down, up: r?.up, at: r?.sampledAt ?? ProcessInfo.processInfo.systemUptime)
        view.downSamples = history.down
        view.upSamples = history.up
        if view.canTest && !choosingConfig && measureOnLaunch {
            measureOnLaunch = false
            requestBandwidth()
        }
        if r == nil && !sample.transient {
            schedule.invalidate()
            disarmWatchdog()
            view.busy = false
            view.latency = "—"
            view.retry = false
            probeStatus = ""
            clearCapacity()
        } else if r != nil && !view.busy && schedule.worker == nil && Date() >= nextLatency.addingTimeInterval(cadence.automaticLatencyInterval - 60) {
            nextLatency = Date().addingTimeInterval(60)
            if view.canTest && !choosingConfig { startTest(bandwidth: false) }
        }
        paint()
    }
    private func paint() {
        view.status = summary
        view.choosingConfig = choosingConfig
        view.samplingSeconds = Int(cadence.interval)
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
        guard view.canTest, !view.busy, !choosingConfig else { return }
        sampleImmediately()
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
            view.downCapacity = String(format: "%.1f Mbps", value)
        case .upload:
            view.upCapacity = String(format: "%.1f Mbps", value)
        }
        if stage != .latency {
            capacityNode = node
            let time = DateFormatter()
            time.dateFormat = "HH:mm"
            capacityStamp = time.string(from: Date()) + " 测得"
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
                if self.source == source && run.stopReason(at: now) != .cancelled { self.nextLatency = Date().addingTimeInterval(60) }
                self.view.busy = false
                if present {
                    if result.latency == nil && Date().timeIntervalSince(self.lastLatency) >= self.cadence.automaticLatencyInterval + 60 { self.view.latency = "—" }
                    if result.issue == "节点已切换，请重测" {
                        self.clearCapacity()
                        self.view.latency = "—"
                        self.lastLatency = .distantPast
                        self.nextLatency = .distantPast
                    }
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
    if ClashMiAccess.hasSelection {
        print("saved_clashmi_link=" + (ClashMiAccess.selectedConfig() == nil ? "unavailable" : "readable"))
    }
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
