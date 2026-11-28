import Foundation

private final class DiagnosticClock {
    private let lock = NSLock()
    private var tick: TimeInterval = 0
    var uptime: TimeInterval {
        get { lock.withLock { tick } }
        set { lock.withLock { tick = newValue } }
    }
    func date(at uptime: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + uptime) }
}

private final class DiagnosticFixture {
    let clock: DiagnosticClock
    let log: TelemetryDiagnostics

    init(in folder: URL, name: String, maxBytes: Int = 262144) {
        let time = DiagnosticClock()
        clock = time
        log = TelemetryDiagnostics(directory: folder.appendingPathComponent(name, isDirectory: true),
                                   threshold: 10, maxBytes: maxBytes,
                                   uptime: { time.uptime }, wallTime: { time.date(at: time.uptime) })
        log.start()
    }

    func at(_ seconds: TimeInterval) throws {
        // Flush earlier inputs before changing the synthetic clock.
        _ = try log.openLog()
        clock.uptime = seconds
    }

    func sample(_ client: DiagnosticClient, _ reason: DiagnosticReason, _ down: Double?, _ up: Double?) {
        log.pollStarted()
        log.observe(client: client, reason: reason, download: down, upload: up)
    }

    func events(_ name: String) throws -> [[String: String]] {
        let contents = try String(contentsOf: log.openLog(), encoding: .utf8)
        return contents.split(separator: "\n").compactMap { line in
            var fields = [String: String]()
            for token in line.split(whereSeparator: \.isWhitespace) {
                let parts = token.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            return fields["event"] == name ? fields : nil
        }
    }
}

func checkTelemetryDiagnostics(in folder: URL) throws {
    let f = DiagnosticFixture(in: folder, name: "diagnostic-rates")
    f.sample(.aw, .ready, 0, 0)
    try f.at(20)
    f.log.checkNow()
    expect(try f.events("blank_start").isEmpty, "a measured zero never opens a missing-rate episode")
    try f.at(22)
    f.sample(.aw, .sampleMissing, nil, nil)
    try f.at(31.99)
    f.log.checkNow()
    expect(try f.events("blank_start").isEmpty, "a short transient leaves no blank event")
    try f.at(32)
    f.log.checkNow()
    let first = try f.events("blank_start")
    expect(first.count == 1 && first[0]["client"] == "aw" && first[0]["direction"] == "both" &&
           first[0]["reason"] == "sampleMissing", "ten seconds without another callback opens one accurate event")
    let iso = ISO8601DateFormatter()
    let since = first[0]["since"] ?? ""
    let wholeSeconds = iso.date(from: since)
    iso.formatOptions.insert(.withFractionalSeconds)
    expect((wholeSeconds ?? iso.date(from: since)) == f.clock.date(at: 22), "since records the first missing sample")
    for instant in [33.0, 41, 51] {
        try f.at(instant)
        f.sample(.aw, .sampleMissing, nil, nil)
        f.log.checkNow()
    }
    for instant in [52.0, 53] {
        try f.at(instant)
        f.sample(.aw, .unverifiedRelay, nil, nil)
    }
    let status = try f.events("blank_status")
    expect(status.count == 1 && status[0]["reason"] == "unverifiedRelay",
           "a new cause during the same gap is recorded once")
    try f.at(55)
    f.sample(.aw, .ready, 0, 0)
    let recovered = try f.events("blank_recovered")
    expect(try f.events("blank_start").count == 1 && recovered.count == 1 &&
           recovered[0]["direction"] == "both" && Double(recovered[0]["seconds"] ?? "") == 33,
           "one recovery on valid zeros reports the full 33-second gap")
    try f.at(60)
    f.sample(.aw, .baseline, nil, 2)
    try f.at(62)
    f.sample(.aw, .ready, 1, 2)
    expect(try f.events("blank_start").count == 1 && f.events("blank_recovered").count == 1,
           "recovery before the threshold emits no event")
    for (offset, direction, down, up): (Double, String, Double?, Double?) in
        [(70, "down", nil, 0), (90, "up", 0, nil)] {
        try f.at(offset)
        f.sample(.clashMi, .sampleMissing, down, up)
        try f.at(offset + 10)
        f.log.checkNow()
        expect(try f.events("blank_start").last?["direction"] == direction, "identifies absent " + direction)
        try f.at(offset + 14)
        f.sample(.clashMi, .ready, 0, 0)
        let end = try f.events("blank_recovered").last
        expect(end?["direction"] == direction && Double(end?["seconds"] ?? "") == 14,
               "independent single-direction recovery")
    }
    f.log.stop()
    try checkChangingDiagnosticClient(in: folder)
    try checkStaggeredMissingRates(in: folder)
    try checkIntermittentSamples(in: folder)
    try checkDiagnosticLifecycle(in: folder)
    try checkDiagnosticRotation(in: folder)
    checkAutomaticDiagnosticDeadline(in: folder)
}

private func checkChangingDiagnosticClient(in folder: URL) throws {
    let f = DiagnosticFixture(in: folder, name: "diagnostic-attribution")
    defer { f.log.stop() }
    f.sample(.aw, .ready, 0, 0)
    try f.at(3)
    f.sample(.aw, .sampleMissing, nil, nil)
    try f.at(6)
    f.sample(.unrecognized, .noVPN, nil, nil)
    try f.at(8)
    f.sample(.aw, .identifyingRelay, nil, nil)
    try f.at(11)
    f.sample(.unrecognized, .noVPN, nil, nil)
    try f.at(13)
    f.log.checkNow()
    let starts = try f.events("blank_start")
    expect(starts.count == 1 && starts[0]["direction"] == "both" && starts[0]["seconds"] == "10" &&
           starts[0]["client"] == "unrecognized" && starts[0]["reason"] == "noVPN" &&
           starts[0]["first_client"] == "aw" && starts[0]["first_reason"] == "sampleMissing",
           "intermittent client identification cannot postpone a continuously blank display")
    try f.at(14)
    f.sample(.aw, .identifyingRelay, nil, nil)
    try f.at(18)
    f.sample(.aw, .ready, 0, 0)
    let recovery = try f.events("blank_recovered")
    expect(try f.events("blank_end").isEmpty && recovery.count == 1 && recovery[0]["seconds"] == "15",
           "retaining the original gap gives one full duration across client changes")
}

private func checkStaggeredMissingRates(in folder: URL) throws {
    let f = DiagnosticFixture(in: folder, name: "diagnostic-staggered")
    defer { f.log.stop() }
    f.sample(.clashMi, .ready, 0, 0)
    try f.at(2)
    f.sample(.clashMi, .sampleMissing, nil, 1)
    try f.at(8)
    f.sample(.clashMi, .sampleMissing, nil, nil)
    try f.at(12)
    f.log.checkNow()
    expect(try f.events("blank_start").map { $0["direction"] } == ["down"],
           "download reaches ten seconds before the later upload gap")
    try f.at(15)
    f.sample(.clashMi, .sampleMissing, 0, nil)
    let down = try f.events("blank_recovered")
    expect(down.count == 1 && down[0]["direction"] == "down" && down[0]["seconds"] == "13",
           "download recovers independently while upload remains missing")
    try f.at(17.99)
    f.log.checkNow()
    expect(try f.events("blank_start").count == 1, "upload does not inherit download's earlier onset")
    try f.at(18)
    f.log.checkNow()
    let starts = try f.events("blank_start")
    expect(starts.map { $0["direction"] } == ["down", "up"] && starts.last?["seconds"] == "10",
           "upload opens at the threshold measured from its own onset")
    try f.at(22)
    f.sample(.clashMi, .ready, 0, 0)
    let ends = try f.events("blank_recovered")
    expect(ends.map { $0["direction"] } == ["down", "up"] && ends.last?["seconds"] == "14",
           "each direction has one recovery with its own elapsed time")
}

private func checkAutomaticDiagnosticDeadline(in folder: URL) {
    let directory = folder.appendingPathComponent("diagnostic-automatic", isDirectory: true)
    let target = directory.appendingPathComponent("Diagnostics.log")
    let stalledDir = folder.appendingPathComponent("diagnostic-first-stall", isDirectory: true)
    let stalledTarget = stalledDir.appendingPathComponent("Diagnostics.log")
    let log = TelemetryDiagnostics(directory: directory, threshold: 0.25)
    let stalled = TelemetryDiagnostics(directory: stalledDir, threshold: 0.25)
    log.start()
    stalled.start()
    defer {
        log.stop()
        stalled.stop()
    }
    stalled.pollStarted()
    log.pollStarted()
    log.observe(client: .aw, reason: .sampleMissing, download: nil, upload: nil)
    // Read the file independently. Invoking the logger again could disguise a
    // missing deadline timer when the application's sampling callback is stuck.
    let until = ProcessInfo.processInfo.systemUptime + 4
    repeat {
        let gap = try? String(contentsOf: target, encoding: .utf8)
        let poll = try? String(contentsOf: stalledTarget, encoding: .utf8)
        if gap?.contains("event=blank_start") == true && poll?.contains("event=sample_stalled") == true { return }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    } while ProcessInfo.processInfo.systemUptime < until
    expect(false, "real timers report both a missing reading and a first poll that never returned")
}

private func checkDiagnosticLifecycle(in folder: URL) throws {
    let f = DiagnosticFixture(in: folder, name: "diagnostic-lifecycle")
    f.sample(.aw, .sampleMissing, nil, nil)
    try f.at(10)
    f.log.checkNow()
    try f.at(15)
    f.log.sleep()
    try f.at(800)
    f.log.checkNow()
    f.log.wake()
    f.sample(.aw, .ready, 0, 0)
    let slept = try f.events("blank_end")
    let recoveredDuringSleep = try f.events("blank_recovered")
    expect(slept.count == 1 && Double(slept[0]["seconds"] ?? "") == 15 &&
           recoveredDuringSleep.isEmpty, "sleep closes a gap without counting the sleeping interval")
    try f.at(810)
    f.sample(.aw, .unverifiedRelay, nil, nil)
    try f.at(820)
    f.log.checkNow()
    try f.at(823)
    f.sample(.clashMi, .ready, 0, 0)
    let switched = try f.events("blank_end")
    expect(switched.count == 2 && switched.last?["client"] == "aw" && Double(switched.last?["seconds"] ?? "") == 13,
           "a client switch closes the former gap under its original client")
    try f.at(830)
    f.log.pollStarted()
    try f.at(840)
    f.log.checkNow()
    try f.at(845)
    f.log.checkNow()
    expect(try f.events("sample_stalled").count == 1, "one stalled event even when no sample callbacks arrive")
    f.log.observe(client: .clashMi, reason: .ready, download: 0, upload: 0)
    expect(try f.events("sample_resumed").count == 1, "a real zero reading resumes a stalled poll")
    f.log.bandwidthFailed(client: .clashMi, reason: .pathUnverified)
    let failures = try f.events("bandwidth_failed")
    expect(failures.count == 1 && failures[0]["client"] == "clashMi" && failures[0]["reason"] == "pathUnverified",
           "a manual bandwidth failure records its client and reason")
    try f.at(850)
    f.sample(.clashMi, .controllerUnavailable, nil, nil)
    try f.at(860)
    f.log.checkNow()
    try f.at(864)
    f.log.stop()
    let stopped = try f.events("blank_end").last
    expect(stopped?["client"] == "clashMi" && Double(stopped?["seconds"] ?? "") == 14, "quit ends the live gap")
    for name in ["start", "sleep", "wake", "stop"] {
        expect(try f.events(name).count == 1, "lifecycle event recorded once: " + name)
    }
}

private func checkDiagnosticRotation(in folder: URL) throws {
    let limit = 4096
    let f = DiagnosticFixture(in: folder, name: "diagnostic-rotation", maxBytes: limit)
    for index in 1...100 {
        try f.at(Double(index * 20))
        f.log.sleep()
        f.log.wake()
    }
    f.log.stop()
    let current = try f.log.openLog()
    let directory = current.deletingLastPathComponent()
    let previous = directory.appendingPathComponent("Diagnostics.previous.log")
    expect(current.lastPathComponent == "Diagnostics.log", "openLog returns the current plain-text log")
    let fm = FileManager.default
    let names = try fm.contentsOfDirectory(atPath: directory.path)
    expect(Set(names) == [current.lastPathComponent, previous.lastPathComponent], "rotation retains a single backup")
    for file in [current, previous] {
        let data = try Data(contentsOf: file)
        let attributes = try fm.attributesOfItem(atPath: file.path)
        expect(!data.isEmpty && data.count <= limit && String(data: data, encoding: .utf8) != nil,
               "each log stays within its limit and is readable as UTF-8")
        expect(attributes[.posixPermissions] as? Int == 0o600, "each log is private to its owner")
    }
    let attributes = try fm.attributesOfItem(atPath: directory.path)
    expect(attributes[.posixPermissions] as? Int == 0o700, "the diagnostics folder is private to its owner")
}

private func checkIntermittentSamples(in folder: URL) throws {
    let f = DiagnosticFixture(in: folder, name: "intermittent-samples")
    defer { f.log.stop() }
    func dropout(at tick: Double, reason: DiagnosticReason = .sampleMissing) throws {
        try f.at(tick)
        f.sample(.aw, reason, nil, nil)
        try f.at(tick + 1)
        f.sample(.aw, .ready, 0, 0)
    }
    for tick in [0.0, 4, 10] { try dropout(at: tick, reason: .baseline) }
    try dropout(at: 70)
    try dropout(at: 81)
    expect(try f.events("intermittent_samples").isEmpty, "startup baselines and isolated drops remain quiet")
    try dropout(at: 94)
    let events = try f.events("intermittent_samples")
    expect(events.count == 1 && events.first?["client"] == "aw" && events.first?["direction"] == "both"
           && events.first?["episodes"] == "3" && events.first?["reason"] == "sampleMissing",
           "three brief losses of actual counters are visible even when none lasts ten seconds")
    for tick in [100.0, 110, 120] { try dropout(at: tick) }
    expect(try f.events("intermittent_samples").count == 1, "intermittent events are rate limited")
    try dropout(at: 200)
    try f.at(202)
    f.log.sleep()
    try f.at(205)
    f.log.wake()
    try dropout(at: 207)
    try dropout(at: 210)
    expect(try f.events("intermittent_samples").count == 1, "short gaps do not accumulate across sleep")
}
