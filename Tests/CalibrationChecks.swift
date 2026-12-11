import Foundation

func checkRelayCalibration() {
    func flow(_ id: String, port: Int, up: Double, down: Double) -> AWFlow {
        AWFlow(key: id, peer: port == 443 ? "direct.test" : "relay.test",
               peerPort: port, received: down, sent: up)
    }
    func observe(_ flows: [AWFlow], up: Double? = nil, down: Double? = nil,
                 udp: [String: [Double]] = [:]) -> AWObservation {
        AWObservation(flows: flows, localReceived: up, localSent: down, udpCounters: udp)
    }
    func match(_ before: AWObservation, _ during: AWObservation) -> AWEndpoint? {
        observedPeer(before: before, during: during, session: "fixture", proxyPort: 3128)
    }

    let empty = observe([])
    let relay = flow("r1", port: 8443, up: 760, down: 1980)
    let direct = flow("d1", port: 443, up: 760, down: 1980)
    let handshake = observe([relay], up: 800, down: 2000)
    let expected = AWEndpoint(peer: "relay.test", port: 8443, session: "fixture", proxyPort: 3128)
    let unreadable = AWCapture.missingCounters(session: expected.session)
    expect(unreadable.sessionID == expected.session && unreadable.snapshot == nil,
           "an unreadable counter table identifies the session but supplies no proof or bytes")
    let monitor = AWMonitor()
    let missing = monitor.sample(unreadable)
    expect(missing.diagnostic == .sampleMissing && missing.endpoint == nil && missing.reading == nil,
           "a missing counter table carries its reason through sampling without reporting zero traffic")
    for reason: DiagnosticReason in [.noVPN, .awSettingsUnavailable, .awCoreUnavailable, .awListenerMismatch, .unknown] {
        let inactive = AWCapture.inactive(reason)
        let sample = monitor.sample(inactive)
        expect(inactive.sessionID == nil && inactive.snapshot == nil && sample.diagnostic == reason &&
               sample.endpoint == nil && sample.reading == nil,
               "an unverified proxy retains its diagnostic reason but supplies no identity, proof or speed")
    }
    var gap = AWSamplingGap()
    expect(!gap.retains(nil, in: expected.session, at: 90), "no hold without prior verification")
    expect(gap.retains(expected, in: expected.session, at: 100), "retain display identity on first miss")
    expect(!gap.retains(expected, in: "replacement", at: 101), "never carry the old source through a switch")
    expect(gap.retains(expected, in: expected.session, at: 104.9), "brief gap can preserve the verified source")
    expect(!gap.retains(expected, in: expected.session, at: 105), "more missing samples do not renew grace")
    expect(gap.expired(at: 109), "a delayed first recovery cannot bypass the need to reverify")
    gap = AWSamplingGap()
    expect(!gap.expired(at: 110) && gap.retains(expected, in: expected.session, at: 120),
           "a fresh baseline starts an independent gap")
    gap = AWSamplingGap()
    _ = gap.markValid(at: 100)
    _ = gap.retains(expected, in: expected.session, at: 102)
    expect(gap.markValid(at: 104), "two close readings around a brief miss can supply an interval rate")
    _ = gap.retains(expected, in: expected.session, at: 108)
    expect(!gap.markValid(at: 110), "too much time between the actual counter reads requires a fresh baseline")
    checkPassiveRelayReadings(expected)
    checkPeriodicRelayRevalidation(expected)
    expect(match(empty, handshake) == expected, "single non-443 peer carried the handshake")
    expect(match(empty, observe([relay, direct], up: 800, down: 2000)) == nil,
           "competing port-443 flow makes the route ambiguous")
    expect(match(empty, observe([direct], up: 800, down: 2000)) == nil,
           "a pure direct HTTPS flow cannot qualify as a relay")
    expect(match(observe([], udp: ["udp": [2, 5]]),
                 observe([relay], up: 800, down: 2000, udp: ["udp": [3, 5]])) == nil,
           "changing UDP counters invalidate TCP inference")
    expect(match(observe([direct]), handshake) == nil, "an unrelated flow disappeared mid-observation")
    expect(match(empty, observe([relay], up: 80, down: 400)) == nil,
           "insufficient loopback transfer cannot establish a TLS handshake")
    let weak = flow("weak", port: 8443, up: 600, down: 1980)
    expect(match(empty, observe([weak], up: 800, down: 2000)) == nil,
           "candidate traffic below the relay threshold is insufficient")
    let earlier = flow("r1", port: 8443, up: 700, down: 1900)
    expect(match(observe([earlier]), handshake) == nil,
           "preexisting totals cannot substitute for handshake-period traffic")
    let first = flow("a", port: 8443, up: 345, down: 1600)
    let second = flow("b", port: 8443, up: 420, down: 380)
    expect(match(empty, observe([first, second], up: 800, down: 2000)) == expected,
           "multiple connections to the same relay are attributed to one peer")
}

private func checkPassiveRelayReadings(_ relay: AWEndpoint) {
    func row(_ key: String, port: Int, count: Double?) -> SocketRow {
        SocketRow(key: "tcp4 " + key, local: nil, remote: (relay.peer, port), interface: "en0",
                  state: count == nil ? "Closed" : "Established", received: count, sent: count)
    }
    func table(_ rows: [SocketRow]) -> AWSnapshot {
        AWSnapshot(id: relay.session, proxyPort: relay.proxyPort, rows: rows)
    }
    let direct = row("closed-direct", port: 443, count: nil)
    let active = row("relay", port: relay.port, count: 10)
    let partial = table([active, direct])
    expect(partial.observation() == nil && partial.observation(localPort: 30213) == nil,
           "an unrelated missing counter still invalidates a full active verification table")
    expect(partial.passiveCounters(for: relay)?.flows.map(\.received) == [10],
           "a closed direct socket cannot hide the counters of a previously proved relay")
    var unknown = direct
    unknown.remote = nil
    expect(table([active, unknown]).passiveCounters(for: relay) == nil &&
           table([active, row("closed-relay", port: relay.port, count: nil)]).passiveCounters(for: relay) == nil &&
           table([active, active]).passiveCounters(for: relay) == nil,
           "ambiguous, incomplete, or duplicate rows for the measured peer leave its speed blank")
    var changed = relay
    changed.session = "replacement"
    expect(partial.passiveCounters(for: changed) == nil, "a peer from another proxy session cannot supply bytes")

    func baseline(_ tables: [AWSnapshot], budget: TimeInterval = 2) -> (accepted: Bool, reads: Int) {
        let dictionary = Thread.current.threadDictionary
        let saved = dictionary[ProbeBudget.threadKey]
        dictionary[ProbeBudget.threadKey] = ProbeBudget(timeout: budget, isCancelled: { false })
        defer { dictionary[ProbeBudget.threadKey] = saved }
        var reads = 0
        let value = awHandshakeBaseline(for: relay) {
            defer { reads += 1 }
            return reads < tables.count ? tables[reads] : nil
        }
        return (value != nil, reads)
    }
    let complete = table([active])
    let switched = AWSnapshot(id: "switched", proxyPort: relay.proxyPort, rows: [active])
    expect(baseline([partial, complete]) == (true, 2) && baseline([complete]) == (true, 1),
           "only a fresh complete table can establish the pre-handshake baseline")
    expect(baseline([partial, partial, complete]) == (false, 2) && baseline([partial, switched]) == (false, 2) &&
           baseline([partial, complete], budget: 0.1) == (false, 1) && baseline([switched, complete]) == (false, 1) &&
           baseline([table([active, active, direct]), complete]) == (false, 1),
           "baseline retry cannot exceed the budget, hide ambiguity, or follow an altered session")

    let monitor = AWMonitor { _, _, _, _ in .confirmed(relay) }
    let clean = AWCapture.verified(table([active]))
    var baseline = monitor.sample(clean)
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while baseline.reading == nil && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.002)
        baseline = monitor.sample(clean)
    }
    expect(baseline.diagnostic == .baseline, "a newly proved relay establishes its own counter baseline")
    let blank = monitor.sample(.missingCounters(session: relay.session))
    expect(blank.diagnostic == .sampleMissing && blank.transient && blank.reading == nil,
           "the missing interval publishes no stale or synthetic rate")
    let fresh = row("relay", port: relay.port, count: 25)
    let recovered = monitor.sample(.verified(table([fresh, direct])))
    expect(recovered.diagnostic == .ready && (recovered.reading?.down ?? 0) > 0 && recovered.reading?.bytes == 30,
           "after a brief gap the next real counters recover immediately and count exactly the observed delta")
}


private func checkPeriodicRelayRevalidation(_ endpoint: AWEndpoint) {
    func snapshot(_ count: Double, id: String? = nil) -> AWCapture {
        let row = SocketRow(key: "tcp4 relay", local: nil, remote: (endpoint.peer, endpoint.port),
                            interface: "en0", state: "Established", received: count, sent: count)
        return .verified(AWSnapshot(id: id ?? endpoint.session, proxyPort: endpoint.proxyPort, rows: [row]))
    }
    func finish(_ monitor: AWMonitor, at tick: TimeInterval) -> AWSample {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var sample = monitor.sample(snapshot(tick), at: tick, allowVerification: false)
        while sample.verifying && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.002)
            sample = monitor.sample(snapshot(tick), at: tick, allowVerification: false)
        }
        expect(!sample.verifying, "fixture settles before its deadline")
        return sample
    }
    let monitor = AWMonitor { _, _, current, _ in
        current == nil ? .confirmed(endpoint) : .inconclusive
    }
    expect(monitor.sample(snapshot(100), at: 100).verifying, "startup begins by verifying the route")
    expect(finish(monitor, at: 100).endpoint == endpoint, "initial route is confirmed")
    expect(monitor.sample(snapshot(101), at: 101).reading?.down == 1, "live rate uses real counter differences")

    _ = monitor.sample(snapshot(280), at: 280)
    let retry = finish(monitor, at: 281)
    expect(retry.endpoint == endpoint, "an inconclusive periodic check preserves the previously verified route")
    expect(monitor.sample(snapshot(282), at: 282, allowVerification: false).reading?.down == 1,
           "current counter reads continue after an inconclusive recheck")
    _ = monitor.sample(.missingCounters(session: endpoint.session), at: 283)
    _ = monitor.sample(.missingCounters(session: endpoint.session), at: 289)
    let newBaseline = monitor.sample(snapshot(290), at: 290, allowVerification: false)
    expect(newBaseline.endpoint == endpoint && newBaseline.reading?.down == nil,
           "an extended counter gap requires a new baseline but does not discard route proof")
    expect(monitor.sample(snapshot(291), at: 291, allowVerification: false).reading?.down == 1,
           "fresh counters recover without waiting for another handshake")
    let expired = monitor.sample(snapshot(461), at: 461, allowVerification: false)
    expect(expired.endpoint == nil && expired.reading == nil, "inconclusive checks never renew the proof")

    let changed = AWMonitor { _, _, current, _ in
        current == nil ? .confirmed(endpoint) : .routeChanged
    }
    _ = changed.sample(snapshot(100), at: 100)
    _ = finish(changed, at: 100)
    expect(!changed.sample(snapshot(280), at: 280, deepIdle: true).verifying,
           "deep idle defers routine revalidation while the proof still has ample time")
    expect(changed.sample(snapshot(400), at: 400, deepIdle: true).verifying,
           "revalidation resumes before the last confirmed route expires")
    let changedSample = finish(changed, at: 401)
    expect(changedSample.endpoint == nil && changedSample.reading == nil, "evidence of a different route stops passive attribution")
    expect(changed.sample(snapshot(103, id: "new-session"), at: 402, allowVerification: false).reading == nil,
           "new proxy session cannot reuse the former endpoint")
}
