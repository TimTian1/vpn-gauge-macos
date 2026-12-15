import AppKit
import OSLog

private func byteText(_ n: Double, rate: Bool = false) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var scaled = max(0, n), index = 0
    while scaled >= 1000 && index < units.count - 1 { scaled /= 1000; index += 1 }
    let digits = index == 0 || scaled >= 100 ? 0 : 1
    return String(format: "%.*f %@%@", digits, scaled, units[index], rate ? "/s" : "")
}

private func displayRate(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value >= 0 else { return nil }
    return value
}

private struct LiveSample {
    var source: ActiveSource
    var summary: String
    var diagnostic: DiagnosticReason
    var reading: TrafficReading?
    var setupAction: ClashMiSetupAction?
    var transient = false
    var verifying = false
    var corePID: pid_t?
}

// Each instance is confined to the statistics queue (or the synchronous diagnostic).
private final class Monitor: @unchecked Sendable {
    private var previous: ActiveSource?
    private var controller: Controller?
    private var meter = FlowMeter()
    private var tunnel = AWMonitor()
    private var runtimePort = ClashProxyPort()
    private var missingConfigSince: TimeInterval?

    func refresh() {
        runtimePort.refresh()
        tunnel.refresh()
    }

    func resetSamplingBaseline() {
        meter.resetBaseline()
        runtimePort = ClashProxyPort()
        tunnel.resetSamplingBaseline()
    }

    private func sampleClashMi(_ config: ControllerConfig, discoverPort: Bool) -> LiveSample {
        if controller?.config.sameController(as: config) != true {
            controller = Controller(config)
            meter = FlowMeter()
            runtimePort = ClashProxyPort()
        }
        var effective = config
        let requiresPort = discoverPort || !(1...65535).contains(config.proxyPort)
        guard let controller, let flows = try? controller.proxyConnections() else {
            let now = ProcessInfo.processInfo.systemUptime
            if meter.missing(at: now) {
                if requiresPort { effective.proxyPort = runtimePort.known(at: now) ?? 0 }
                let source = ActiveSource(config: effective, endpoint: nil, client: .clashMi)
                return LiveSample(source: source, summary: "Clash Mi · 暂缺采样",
                                  diagnostic: .controllerUnavailable, transient: true)
            }
            effective.proxyPort = 0
            let source = ActiveSource(config: effective, endpoint: nil, client: .clashMi)
            return LiveSample(source: source, summary: "Clash Mi · 无法访问统计接口",
                              diagnostic: .controllerUnavailable, setupAction: .reselect)
        }

        // Read traffic before querying optional speed-test settings. Either API
        // can be unavailable independently; only the transfer needs a proxy port.
        let reading = meter.update(flows, maximumInterval: 25)
        let now = reading.sampledAt
        if requiresPort {
            effective.proxyPort = runtimePort.resolve(at: now, read: controller.runtimeProxyPort) ?? 0
        }

        let source = ActiveSource(config: effective, endpoint: nil, client: .clashMi)
        let diagnostic: DiagnosticReason = reading.elapsed == nil ? .baseline : .ready
        if effective.proxyPort == 0 {
            if runtimePort.known(at: now) == 0 {
                return LiveSample(source: source, summary: "Clash Mi · 请开启 HTTP 或混合端口",
                                  diagnostic: diagnostic, reading: reading)
            }
            return LiveSample(source: source, summary: "Clash Mi · 无法读取测速端口",
                              diagnostic: diagnostic, reading: reading, setupAction: .reselect)
        }
        return LiveSample(source: source, summary: config.label, diagnostic: diagnostic, reading: reading)
    }

    func sample(allowAWVerification: Bool = true, deepIdle: Bool = false) -> LiveSample {
        let mi = clashMiIsActive()
        if mi && previous?.client == .aw {
            tunnel.resetSamplingBaseline()
            tunnel = AWMonitor()
        }
        if mi {
            let sample: LiveSample
            let connection = clashMiConnection(connected: true)
            if connection != nil { missingConfigSince = nil }
            switch connection {
            case let .configured(config):
                sample = sampleClashMi(config, discoverPort: false)
            case let .service(config):
                sample = sampleClashMi(config, discoverPort: true)
            case nil:
                controller = nil
                let source = ActiveSource(config: nil, endpoint: nil, client: .clashMi)
                if ClashMiAccess.hasSelection {
                    let now = ProcessInfo.processInfo.systemUptime
                    let since = missingConfigSince ?? now
                    missingConfigSince = since
                    let retrying = now - since < 5
                    sample = LiveSample(source: source,
                                        summary: retrying ? "Clash Mi · 正在重读配置" : "Clash Mi · 无法读取所选配置",
                                        diagnostic: .configurationUnreadable, setupAction: retrying ? nil : .reselect)
                } else {
                    sample = LiveSample(source: source, summary: "Clash Mi · 需要连接配置",
                                        diagnostic: .needsConfiguration, setupAction: .connect)
                }
            }
            previous = sample.source
            return sample
        }
        controller = nil
        missingConfigSince = nil
        let sample = tunnel.sample(allowVerification: allowAWVerification, deepIdle: deepIdle)
        let client: DiagnosticClient
        switch sample.diagnostic {
        case .sampleMissing, .identifyingRelay, .unverifiedRelay, .baseline, .ready: client = .aw
        default: client = .unrecognized
        }
        let source = ActiveSource(config: nil, endpoint: sample.endpoint, client: client)
        previous = source
        return LiveSample(source: source, summary: sample.label, diagnostic: sample.diagnostic,
                          reading: sample.reading, transient: sample.transient, verifying: sample.verifying, corePID: sample.corePID)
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

    var diagnosticFailure: DiagnosticProbeFailure? {
        guard let issue else { return nil }
        if issue == "节点已切换，请重测" { return .nodeChanged }
        if issue == "测速已取消" { return .cancelled }
        if issue.contains("超时") { return .timedOut }
        if issue.contains("路径未确认") || issue == "等待可验证的 VPN 路径" { return .pathUnverified }
        return .transferFailed
    }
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
    private let diagnostics = TelemetryDiagnostics()
    private let polling = DispatchQueue(label: "VPNGauge.statistics", qos: .utility)
    private var timer: Timer?
    private var nextFullPoll: TimeInterval = 0
    private var coreActivity: (pid: pid_t, work: UInt64)?
    private var pollingNow = false
    private var sleeping = false
    private var pollGeneration: UInt = 0
    private let samplingLog = Logger(subsystem: "local.vpngauge.desktop", category: "Sampling")
    private var lastScheduledInterval: TimeInterval = 1
    private var cadence = SamplingCadence()
    private var history = RateHistory()
    private var historyOrigin: TrafficOrigin?
    private var source: ActiveSource?
    private var view = WidgetSnapshot(canTest: false)
    private var summary = ""
    private var schedule = ProbeSchedule()
    private let probeWorker = DispatchQueue(label: "VPNGauge.measurement", qos: .utility)
    private var watchdogReported: ProbeRun?
    private var manualDiagnostic: (run: ProbeRun, client: DiagnosticClient)?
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
        diagnostics.start()
        ui = WidgetUI()
        ui.onSpeedTest = { [weak self] in self?.requestBandwidth() }
        ui.onClashMiSetup = { [weak self] in self?.chooseClashMi() }
        ui.onShowDiagnostics = { [weak self] in self?.showDiagnostics() }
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
        NotificationCenter.default.addObserver(self, selector: #selector(serviceReplaced(_:)),
                                               name: ClashMiAccess.serviceReplaced, object: nil)
        tick()
        if CommandLine.arguments.contains("--connect-clash-mi") {
            DispatchQueue.main.async { self.chooseClashMi() }
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ui?.reveal()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        invalidateProbes()
        diagnostics.stop()
    }

    private func showDiagnostics() {
        guard let url = try? diagnostics.openLog() else { showLogError(); return }
        let workspace = NSWorkspace.shared
        if let editor = workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            workspace.open([url], withApplicationAt: editor, configuration: .init()) { [weak self] _, error in
                if error != nil { Task { @MainActor in self?.showLogError() } }
            }
        } else if !workspace.open(url) {
            showLogError()
        }
    }

    private func showLogError() {
        let alert = NSAlert()
        alert.messageText = "无法打开诊断日志"
        alert.informativeText = "请确认本机日志文件夹可以访问，然后重试。"
        alert.runModal()
    }

    private func finishManualDiagnostic(_ run: ProbeRun, failure: DiagnosticProbeFailure?) {
        guard let active = manualDiagnostic, active.run === run else { return }
        if let failure { diagnostics.bandwidthFailed(client: active.client, reason: failure) }
        manualDiagnostic = nil
    }

    private func invalidateProbes() {
        if let worker = schedule.worker { finishManualDiagnostic(worker, failure: .cancelled) }
        schedule.invalidate()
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
                self.invalidateProbes()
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

    @objc private func serviceReplaced(_ notification: Notification) {
        guard !sleeping, let retired = notification.object as? ClashMiFileIdentity,
              source?.config?.serviceIdentity == retired else { return }
        // Discard samples and transfers from the retired subscription.
        pollGeneration &+= 1
        invalidateProbes()
        disarmWatchdog()
        clearCapacity()
        view.busy = false
        view.canTest = false
        view.retry = false
        probeStatus = ""
        summary = "Clash Mi · 正在重读配置"
        paint()
        sampleImmediately()
    }

    @objc private func willSleep() {
        guard !sleeping else { return }
        sleeping = true
        interruptSampling()
        diagnostics.sleep()
    }

    private func interruptSampling() {
        pollGeneration &+= 1
        timer?.invalidate()
        timer = nil
        invalidateProbes()
        disarmWatchdog()
        view.busy = false
        view.canTest = false
    }

    @objc private func didWake() {
        // Also handle a wake callback delivered without a matching willSleep.
        interruptSampling()
        sleeping = false
        diagnostics.wake()
        source = nil
        historyOrigin = nil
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
        let now = ProcessInfo.processInfo.systemUptime
        if now < nextFullPoll, let coreActivity,
           let work = awCoreWork(coreActivity.pid), work >= coreActivity.work,
           work - coreActivity.work < 500_000 {
            armPollTimer()
            return
        }
        tick()
    }

    private func schedulePoll(started: TimeInterval, corePID: pid_t?) {
        recordInterval()
        coreActivity = nil
        if cadence.canCheckCoreActivity, let corePID, let work = awCoreWork(corePID) {
            coreActivity = (corePID, work)
        }
        nextFullPoll = started + cadence.interval
        armPollTimer()
    }

    private func armPollTimer() {
        let remaining = nextFullPoll - ProcessInfo.processInfo.systemUptime
        let wait = max(0.05, min(remaining, coreActivity == nil ? .infinity : 2))
        let next = Timer(timeInterval: wait, target: self, selector: #selector(timerFired(_:)),
                         userInfo: nil, repeats: false)
        next.tolerance = min(0.5, wait * 0.08)
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func tick() {
        guard !sleeping, !pollingNow else { return }
        pollingNow = true
        diagnostics.pollStarted()
        let generation = pollGeneration
        let started = ProcessInfo.processInfo.systemUptime
        let monitor = self.monitor
        let allowAWVerification = schedule.worker == nil
        let deepIdle = cadence.interval == 20
        polling.async {
            let result = monitor.sample(allowAWVerification: allowAWVerification, deepIdle: deepIdle)
            DispatchQueue.main.async {
                guard !self.sleeping, self.pollGeneration == generation else {
                    self.pollingNow = false
                    self.tick()
                    return
                }
                self.receive(result)
                self.pollingNow = false
                self.schedulePoll(started: started, corePID: result.corePID)
            }
        }
    }
    private func receive(_ sample: LiveSample) {
        if source != sample.source {
            let newHistory = sample.source.startsNewHistory(after: historyOrigin)
            if newHistory {
                history = RateHistory()
                historyOrigin = nil
            }
            if let origin = sample.source.trafficOrigin { historyOrigin = origin }
            let updateLatencyNow = source == nil || newHistory ||
                (sample.source.trafficOrigin != nil && source?.trafficOrigin == nil)
            source = sample.source
            cadence.reset()
            view = WidgetSnapshot()
            clearCapacity()
            invalidateProbes()
            disarmWatchdog()
            probeStatus = ""
            if updateLatencyNow { nextLatency = .distantPast }
            lastLatency = .distantPast
        }
        summary = sample.summary
        view.setupAction = sample.setupAction
        let r = sample.reading
        let down = displayRate(r?.down)
        let up = displayRate(r?.up)
        diagnostics.observe(client: sample.source.client, reason: sample.diagnostic, download: down, upload: up)
        cadence.observe(down: down, up: up, elapsed: r?.elapsed, forceFast: view.busy)
        if Date().timeIntervalSince(lastLatency) >= cadence.automaticLatencyInterval + 60 { view.latency = "—" }
        view.download = down.map { byteText($0, rate: true) } ?? "—"
        view.upload = up.map { byteText($0, rate: true) } ?? "—"
        if !sample.transient { view.total = r.map { byteText($0.bytes) } ?? "—" }
        // A short gap in the passive counters does not invalidate an active
        // route. The measurement worker verifies its own connection before use.
        view.canTest = (r != nil || sample.transient) &&
            (sample.source.endpoint != nil || (sample.source.config?.proxyPort ?? 0) > 0)
        history.append(down: down, up: up, at: r?.sampledAt ?? ProcessInfo.processInfo.systemUptime, elapsed: r?.elapsed)
        view.downSamples = history.down
        view.upSamples = history.up
        if view.canTest && !choosingConfig && measureOnLaunch {
            measureOnLaunch = false
            requestBandwidth()
        }
        if r == nil && !sample.transient {
            invalidateProbes()
            disarmWatchdog()
            view.busy = false
            view.latency = "—"
            view.retry = false
            probeStatus = ""
            clearCapacity()
        } else if r != nil && view.canTest && !view.busy && !choosingConfig && !sample.verifying &&
                    schedule.worker == nil && (nextLatency == .distantPast ||
                        Date() >= nextLatency.addingTimeInterval(cadence.automaticLatencyInterval - 60)) {
            nextLatency = Date().addingTimeInterval(60)
            startTest(bandwidth: false)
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
            finishManualDiagnostic(worker, failure: .timedOut)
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
            manualDiagnostic = (run, source.client)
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
                switch run.stopReason(at: now) {
                case .timedOut: self.finishManualDiagnostic(run, failure: .timedOut)
                case .cancelled: self.finishManualDiagnostic(run, failure: .cancelled)
                case nil: self.finishManualDiagnostic(run, failure: result.diagnosticFailure)
                }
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
    print("client=\(live.source.client.label) telemetry=\(live.reading == nil ? "unavailable" : "connected")")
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
