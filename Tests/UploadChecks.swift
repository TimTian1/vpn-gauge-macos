import Foundation

func checkUploadSamples(in folder: URL) throws {
    let log = folder.appendingPathComponent("payload-received")
    let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
    let sizes = entries.compactMap { Int($0) }
    expect(entries.count == sizes.count && (1...2).contains(sizes.count),
           "adaptive upload sends at most two samples")
    expect(sizes.first == 128 * 1024 && sizes.allSatisfy { $0 > 0 },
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
        expect(result.state == expectedState, name + " exits with its own terminal state")
        expect(elapsed < maxWait, name + " does not wait for the server to close the connection")
        let count = try String(contentsOf: received, encoding: .utf8)
        expect(Int(count) == 128 * 1024, name + " exercised a fully sent, unacknowledged upload")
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
        expect(counts.count == 1 && Int(counts[0]) == 128 * 1024,
               name + ": only the first approved upload reached the server")
    }
}
