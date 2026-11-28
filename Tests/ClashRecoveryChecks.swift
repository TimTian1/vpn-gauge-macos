import Foundation

func checkClashRecovery() {
    func flow(_ id: String, _ up: Int64, _ down: Int64, node: String = "fixture") -> Connection {
        Connection(id: id, upload: up, download: down, chains: [node], metadata: nil)
    }
    for interval: TimeInterval in [1, 5.25] {
        var meter = FlowMeter()
        _ = meter.update([flow("a", 1000, 2000)], at: 100)
        expect(meter.missing(at: 100 + interval), "a missed active or idle poll keeps the actual counter baseline")
        let dt = interval * 2
        let next = meter.update([flow("a", 1600, 2900), flow("new", 55000, 42000)], at: 100 + dt)
        expect(next.elapsed == dt && next.up == 600 / dt && next.down == 900 / dt && next.bytes == 1500,
               "recovery divides only comparable counters by the full interval")
        let following = meter.update([flow("a", 1600, 2900), flow("new", 55003, 42005)], at: 101 + dt)
        expect(following.up == 3 && following.down == 5 && following.bytes == 1508,
               "fresh flows start contributing from their first observed counter")
    }

    let first = flow("one", 3800, 2400)
    var fixed = FlowMeter()
    _ = fixed.update([first], at: 100)
    expect(fixed.missing(at: 105) && fixed.missing(at: 110), "multiple misses retain only the original deadline")
    let quiet = fixed.update([first], at: 115)
    expect(quiet.up == 0 && quiet.down == 0 && quiet.elapsed == 15, "identical counters at the boundary are real zero")
    _ = fixed.missing(at: 120)
    expect(!fixed.missing(at: 130.1), "repeated misses cannot extend a gap")
    let expired = fixed.update([flow("one", 4100, 2800)], at: 131)
    expect(expired.up == nil && expired.down == nil, "first successful counter after expiry is a baseline")
    _ = fixed.missing(at: 135)
    let late = fixed.update([flow("one", 5100, 4900)], at: 151)
    expect(late.up == nil && late.down == nil, "a delayed successful callback also checks age before bridging")
    let stalled = fixed.update([flow("one", 7100, 6300)], at: 180, maximumInterval: FlowMeter.maximumGap)
    expect(stalled.up == nil && stalled.down == nil, "a blocked poll without an intermediate failure still expires")

    for after in [flow("new", 8000, 8200), flow("one", 3799, 2410),
                  flow("one", 3810, 2399), flow("one", 3801, 2401, node: "other")] {
        var meter = FlowMeter()
        _ = meter.update([first], at: 0)
        _ = meter.missing(at: 3)
        let result = meter.update([after], at: 6)
        expect(result.up == nil && result.down == nil && result.bytes == 0,
               "unrelated, rolled-back or rerouted counters cannot reconstruct a gap")
    }
    var wake = FlowMeter()
    _ = wake.update([first], at: 0)
    _ = wake.update([flow("one", 3850, 2450)], at: 1)
    _ = wake.missing(at: 2)
    wake.resetBaseline()
    let resumed = wake.update([flow("one", 5000, 4500)], at: 4)
    expect(resumed.up == nil && resumed.down == nil && resumed.bytes == 100,
           "wake retains observed totals but discards pre-sleep recovery evidence")

    var original = ControllerConfig(label: "fixture", host: "127.0.0.1", port: 3128, secret: "fixture-only", proxyPort: 1234)
    var changed = original
    changed.proxyPort = 4321
    expect(changed.sameController(as: original), "traffic listener discovery alone keeps the controller identity")
    original.port += 1
    expect(!changed.sameController(as: original), "a new controller cannot inherit rate evidence")
    original.port -= 1
    original.secret = "fixture-replacement"
    expect(!changed.sameController(as: original), "a credential change starts a new source baseline")

    var port = ClashProxyPort()
    func unavailable() throws -> Int { throw URLError(.cannotConnectToHost) }
    expect(port.resolve(at: 0) { 1234 } == 1234, "accepted the current authenticated runtime port")
    expect(port.resolve(at: 29) { fatalError("unexpected redundant port refresh") } == 1234,
           "healthy polling does not repeat discovery before its deadline")
    for t: TimeInterval in [30, 35, 40] {
        expect(port.resolve(at: t, read: unavailable) == 1234, "brief discovery failure retains the last confirmed listener")
    }
    expect(port.resolve(at: 45, read: unavailable) == nil, "repeated errors cannot extend the old listener forever")
    expect(port.resolve(at: 50) { 4321 } == 4321, "genuine runtime recovery uses the new listener")
    port.refresh()
    expect(port.resolve(at: 51) { 0 } == 0 && port.known(at: 52) == 0, "an explicit disabled listener takes effect immediately")
}
