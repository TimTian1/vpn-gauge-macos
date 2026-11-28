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
