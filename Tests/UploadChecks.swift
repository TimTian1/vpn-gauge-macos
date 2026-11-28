import Foundation

private let initialSampleBytes = 32 * 1024

func checkUploadSamples(in folder: URL) throws {
    let log = folder.appendingPathComponent("payload-received")
    let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
    let sizes = entries.compactMap { Int($0) }
    expect(entries.count == sizes.count && (1...2).contains(sizes.count),
           "adaptive upload sends at most two samples")
    expect(sizes.first == initialSampleBytes && sizes.allSatisfy { $0 > 0 },
           "initial upload uses a small complete sample")
    expect(sizes.reduce(0, +) <= 4 * 1024 * 1024, "all upload samples fit the transfer budget")
}

func checkStalledUpload(in folder: URL, port: Int) throws {
    let address = "http://127.0.0.1:\(port)"
    let probe = TestPath { _ in "FixtureNode" }
    defer { setenv("VPN_GAUGE_TEST_URL", address + "/payload", 1) }
    let cases: [(name: String, budget: TimeInterval, expectedState: Int32, maxWait: TimeInterval)] = [
        ("timeout-after-upload", 1.5, -4, 5),
        ("idle-after-upload", 14, -4, 10),
        ("cancel-after-upload", 8, -5, 5)
    ]
    for (name, budget, expectedState, maxWait) in cases {
        let received = folder.appendingPathComponent(name + ".received")
        let closed = folder.appendingPathComponent(name + ".closed")
        setenv("VPN_GAUGE_TEST_URL", address + "/" + name, 1)
        let start = ProcessInfo.processInfo.systemUptime
        let result = probe.measure(mode: 2, proxy: address, timeout: budget) {
            expectedState == -5 && FileManager.default.fileExists(atPath: received.path)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        expect(result.state == expectedState && result.value == 0,
               name + " exits without reporting an unacknowledged upload")
        expect(elapsed < maxWait, name + " does not wait for the server to close the connection")
        let count = try String(contentsOf: received, encoding: .utf8)
        expect(Int(count) == initialSampleBytes, name + " exercised a fully sent, unacknowledged upload")
        let closeDeadline = ProcessInfo.processInfo.systemUptime + 2
        while !FileManager.default.fileExists(atPath: closed.path) &&
                ProcessInfo.processInfo.systemUptime < closeDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        expect(FileManager.default.fileExists(atPath: closed.path), name + " closes the original socket")
    }
    try FileManager.default.removeItem(at: folder.appendingPathComponent("payload-received"))
    setenv("VPN_GAUGE_TEST_URL", address + "/payload", 1)
    let retry = probe.measure(mode: 2, proxy: address)
    expect(retry.state == 0 && retry.value > 0, "new upload succeeds after timeout and cancellation")
    try checkUploadSamples(in: folder)
}

func checkAdaptiveRoute(in folder: URL, port: Int) throws {
    let log = folder.appendingPathComponent("payload-received")
    // The first POST always succeeds. The optional second request is denied
    // before transmission. Vary only the evidence available after that denial.
    let cases: [(name: String, sessionActive: Bool?, cancelAtFinish: Bool, state: Int32)] = [
        ("missing independent proof", nil, false, -2),
        ("unchanged active session", true, false, 0),
        ("session changed", false, false, -3),
        ("cancelled during final verification", true, true, -5)
    ]
    for (name, sessionActive, cancelAtFinish, state) in cases {
        try FileManager.default.removeItem(at: log)
        var gates = 0
        var cancelled = false
        let route = TestPath { _ in
            gates += 1
            return gates == 1 ? "FixtureNode" : nil
        }
        if let sessionActive {
            route.finish = {
                if gates == 1 { return true }
                cancelled = cancelAtFinish
                return sessionActive
            }
        }
        let result = route.measure(mode: 2, proxy: "http://127.0.0.1:\(port)", isCancelled: { cancelled })
        expect(gates == 2 && result.state == state, name + ": second route refused, correct terminal state")
        if state == 0 {
            expect(result.value > 0 && route.identity == "FixtureNode",
                   name + ": preserved bandwidth and the verified first node")
        } else {
            expect(result.value == 0 && route.identity == nil, name + ": withheld unconfirmed result")
        }
        let counts = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        expect(counts.count == 1 && Int(counts[0]) == initialSampleBytes,
               name + ": only the first approved upload reached the server")
    }
}

func checkSlowLink(in folder: URL, port: Int) throws {
    let address = "http://127.0.0.1:\(port)"
    let budget = 2.5
    defer { setenv("VPN_GAUGE_TEST_URL", address + "/payload", 1) }
    for (mode, method, oldSize): (Int32, String, Int) in [(1, "GET", 256 * 1024), (2, "POST", 128 * 1024)] {
        func endpoint(bytes: Int) -> String { mode == 1 ? address + "/paced/\(bytes)" : address + "/paced" }
        func record(_ bytes: Int, _ suffix: String) -> URL {
            folder.appendingPathComponent("paced-\(method)-\(bytes).\(suffix)")
        }
        setenv("VPN_GAUGE_TEST_URL", endpoint(bytes: oldSize), 1)
        let old = measurePathSample(mode, address, { _, port in port > 0 ? 1 : 0 }, nil,
                                    Int(budget * 1000), nil, oldSize)
        expect(old.state == -4 && old.value == 0, "\(method) old sample times out without a speed")
        expect(FileManager.default.fileExists(atPath: record(oldSize, "started").path) &&
               !FileManager.default.fileExists(atPath: record(oldSize, "complete").path),
               "\(method) old sample reached the paced server and exceeded the budget")

        setenv("VPN_GAUGE_TEST_URL", endpoint(bytes: initialSampleBytes), 1)
        let refused = TestPath { _ in nil }.measure(mode: mode, proxy: address, timeout: budget)
        expect(refused.state == -2 && !FileManager.default.fileExists(atPath: record(initialSampleBytes, "started").path),
               "\(method) unconfirmed path cannot send even the smaller sample")

        var started: TimeInterval = 0
        let probe = TestPath { _ in
            started = ProcessInfo.processInfo.systemUptime
            return "FixtureNode"
        }
        let measured = probe.measure(mode: mode, proxy: address, timeout: budget)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        expect(measured.state == 0 && probe.identity == "FixtureNode", "\(method) a smaller verified sample completes")
        let completed = record(initialSampleBytes, "complete")
        // On download the final write may reach curl just before the fixture
        // publishes its independent byte count.
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while !FileManager.default.fileExists(atPath: completed.path) && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard let bytes = Int(try String(contentsOf: completed, encoding: .utf8)) else {
            fatalError("\(method) fixture returned an invalid byte count")
        }
        expect(bytes == initialSampleBytes && elapsed >= 1.1, "\(method) fixture paced the full body")
        let expectedRate = Double(bytes) * 8 / elapsed / 1_000_000
        expect(abs(measured.value - expectedRate) < expectedRate * 0.1,
               "\(method) Mbps agrees with independently counted bytes and elapsed time")
        print(String(format: "Paced %@: %d bytes in %.2f s, %.3f Mbps", method, bytes, elapsed, measured.value))
    }
}
