import Foundation

// Isolate the verified peer of the current local proxy core without changing its settings.
private func observation(in session: String, localPort: Int? = nil) -> AWObservation? {
    guard let snapshot = awSnapshot(), snapshot.id == session else { return nil }
    return snapshot.observation(localPort: localPort)
}

struct AWEndpoint: Equatable {
    var peer: String
    var port: Int
    var session: String
    var proxyPort: Int

    func matches(_ flow: AWFlow) -> Bool { flow.peer == peer && flow.peerPort == port }
    var proxy: String { "http://127.0.0.1:\(proxyPort)" }
}

// A qualifying TLS exchange must have exactly one possible observed TCP peer.
// Account for CONNECT headers on the loopback side. If another peer can explain
// the exchange, UDP changes, or an unrelated previously visible socket vanishes,
// the observation is ambiguous. Group by upstream peer to support multiplexing.
func observedPeer(before: AWObservation, during: AWObservation,
                          session: String, proxyPort: Int) -> AWEndpoint? {
    guard let insideUp = during.localReceived, let insideDown = during.localSent,
          insideUp >= 240, insideDown >= 600,
          before.udpCounters == during.udpCounters else { return nil }
    let old = Dictionary(before.flows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    let present = Set(during.flows.map(\.key))
    var deltas: [String: (flow: AWFlow, sent: Double, received: Double)] = [:]
    for flow in during.flows {
        let last = old[flow.key]
        let u = flow.sent - (last?.sent ?? 0)
        let d = flow.received - (last?.received ?? 0)
        guard u >= 0, d >= 0 else { return nil }
        let tag = flow.peer + "/" + String(flow.peerPort)
        let v = deltas[tag]
        deltas[tag] = (flow, (v?.sent ?? 0) + u, (v?.received ?? 0) + d)
    }
    // A relay must have carried at least the TLS handshake. Include lower
    // thresholds when ruling out competing peers to tolerate counter variance.
    let possible = deltas.values.filter { $0.sent >= insideUp - 220 && $0.received >= insideDown - 256 }
    guard possible.count == 1, let v = possible.first, v.flow.peerPort != 443,
          v.sent >= insideUp - 160, v.received >= insideDown - 160 else { return nil }
    let e = AWEndpoint(peer: v.flow.peer, port: v.flow.peerPort, session: session, proxyPort: proxyPort)
    guard !before.flows.contains(where: { !present.contains($0.key) && !e.matches($0) }) else { return nil }
    return e
}

private func inspectHandshake(before: AWObservation, port: Int, session: String, proxyPort: Int) -> AWEndpoint? {
    guard let live = observation(in: session, localPort: port) else { return nil }
    return observedPeer(before: before, during: live, session: session, proxyPort: proxyPort)
}

func calibrateAW(session: String, port: Int, isCancelled: @escaping () -> Bool) -> AWEndpoint? {
    var previous: AWEndpoint?
    var matches = 0
    for _ in 0..<7 {
        guard !isCancelled() else { return nil }
        let capture = awCapture()
        guard capture.sessionID == session else { return nil }
        // A single failed kernel read is not evidence of a changed relay.
        // Retry within the existing attempt budget without opening a socket.
        guard let before = capture.snapshot?.observation() else { continue }
        var found: AWEndpoint?
        let handshake = TestPath { sourcePort in
            found = inspectHandshake(before: before, port: sourcePort, session: session, proxyPort: port)
            // Calibration ends before an HTTP request or speed-test body is sent.
            return nil
        }
        _ = handshake.measure(mode: 0, proxy: "http://127.0.0.1:\(port)", isCancelled: isCancelled)
        guard !isCancelled() else { return nil }
        guard let endpoint = found, awSnapshot()?.id == session else { continue }
        matches = previous == endpoint ? matches + 1 : 1
        previous = endpoint
        if matches >= 3 { return endpoint }
    }
    return nil
}

// Start the comparison from a complete table taken before the handshake. A
// known short-lived counter gap may consume one extra read of the same session.
func awHandshakeBaseline(for endpoint: AWEndpoint, read: () -> AWSnapshot? = awSnapshot) -> AWObservation? {
    guard let first = read(), first.id == endpoint.session, first.proxyPort == endpoint.proxyPort else { return nil }
    if let complete = first.observation() { return complete }
    guard let budget = ProbeBudget.current, budget.stopState == nil, budget.remaining >= awCounterTimeout,
          first.hasOnlyClosedHTTPSCounterGaps, let second = read(), second.id == endpoint.session,
          second.proxyPort == endpoint.proxyPort, budget.stopState == nil else { return nil }
    return second.observation()
}

final class AWProof {
    private struct VerifiedTunnel {
        let localPort: Int
        let localReceived: Double
        let localSent: Double
        // Carry forward exactly the relay sockets whose counters moved during
        // the proved handshake, not just any current socket to the same peer.
        let relayFlows: [AWFlow]
    }

    let endpoint: AWEndpoint
    private let observe: (Int?) -> AWObservation?
    private let readBaseline: () -> AWObservation?
    private var before: AWObservation?
    private var verified: VerifiedTunnel?

    init(_ endpoint: AWEndpoint, observe: ((Int?) -> AWObservation?)? = nil) {
        self.endpoint = endpoint
        if let observe { readBaseline = { observe(nil) } }
        else { readBaseline = { awHandshakeBaseline(for: endpoint) } }
        self.observe = observe ?? { port in
            guard let live = awSnapshot(), live.id == endpoint.session,
                  live.proxyPort == endpoint.proxyPort else { return nil }
            // With a port this also proves there is exactly one established
            // accepted loopback connection for that port in this same read.
            return live.observation(localPort: port)
        }
    }

    func prepare() { before = readBaseline() }

    func check(_ port: Int) -> String? {
        verified = nil
        guard let baseline = before else { return nil }
        before = nil
        guard let live = observe(port), let received = live.localReceived, let sent = live.localSent,
              observedPeer(before: baseline, during: live, session: endpoint.session,
                           proxyPort: endpoint.proxyPort) == endpoint else { return nil }
        let old = Dictionary(baseline.flows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let relays = live.flows.filter { flow in
            guard endpoint.matches(flow) else { return false }
            return flow.sent > (old[flow.key]?.sent ?? 0) || flow.received > (old[flow.key]?.received ?? 0)
        }
        guard !relays.isEmpty else { return nil }
        verified = VerifiedTunnel(localPort: port, localReceived: received, localSent: sent, relayFlows: relays)
        return endpoint.session
    }

    // The native gate calls this only when the original CONNECT and TLS
    // connection is still in use. An unrelated connection cannot inherit it.
    func recheck(_ port: Int) -> String? {
        before = nil
        let prior = verified
        verified = nil
        guard let prior, prior.localPort == port, let live = observe(port),
              let received = live.localReceived, let sent = live.localSent,
              received >= prior.localReceived, sent >= prior.localSent else { return nil }
        let currents = Dictionary(live.flows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var relays: [AWFlow] = []
        for old in prior.relayFlows {
            guard let flow = currents[old.key], endpoint.matches(flow),
                  flow.sent >= old.sent, flow.received >= old.received else { return nil }
            relays.append(flow)
        }
        verified = VerifiedTunnel(localPort: port, localReceived: received, localSent: sent, relayFlows: relays)
        return endpoint.session
    }

    func finish() -> Bool { observe(nil) != nil }
}

// A missing sample may briefly retain a previously proved display identity.
// It never supplies bytes or authorizes an active probe.
struct AWSamplingGap {
    private var deadline: TimeInterval?
    private var lastValid: TimeInterval?
    private let grace: TimeInterval = 5

    mutating func withinGrace(at now: TimeInterval) -> Bool {
        if deadline == nil { deadline = now + grace }
        return !expired(at: now)
    }

    mutating func retains(_ endpoint: AWEndpoint?, in session: String, at now: TimeInterval) -> Bool {
        guard let endpoint, endpoint.session == session else { return false }
        return withinGrace(at: now)
    }

    func expired(at now: TimeInterval) -> Bool {
        deadline.map { now >= $0 } ?? false
    }

    // Bridge a missing sample only if the two actual counter reads are close.
    mutating func markValid(at now: TimeInterval) -> Bool {
        defer { lastValid = now; deadline = nil }
        guard deadline != nil else { return true }
        guard let lastValid else { return false }
        return now > lastValid && now - lastValid <= grace
    }
}

typealias AWSample = (label: String, endpoint: AWEndpoint?, reading: TrafficReading?, transient: Bool,
                      diagnostic: DiagnosticReason)

final class AWMonitor {
    private var sessionID: String?
    private var endpoint: AWEndpoint?
    private var meteredEndpoint: AWEndpoint?
    private var connected = false
    private var gap = AWSamplingGap()
    private var retryDelay: TimeInterval = 30
    private var nextAttempt = Date.distantPast
    private var nextVerification = Date.distantPast
    private var meter = FlowMeter()
    private let calibrate: (String, Int, @escaping () -> Bool) -> AWEndpoint?
    private let verification = DispatchQueue(label: "VPNGauge.relayVerification", qos: .utility)
    private let resultLock = NSLock()
    private var verificationID: UUID?
    private var result: (String, AWEndpoint?)?

    init(calibrate: @escaping (String, Int, @escaping () -> Bool) -> AWEndpoint? = calibrateAW) {
        self.calibrate = calibrate
    }

    func refresh() {
        nextAttempt = .distantPast
        nextVerification = .distantPast
        retryDelay = 30
    }

    // Called on the sampling queue. Old verification work notices that its
    // identifier has expired and cannot publish a pre-sleep route.
    func resetSamplingBaseline() {
        resultLock.lock()
        verificationID = nil
        result = nil
        resultLock.unlock()
        endpoint = nil
        gap = AWSamplingGap()
        meter.resetBaseline()
        refresh()
    }

    private func missingCounters(in session: String, at now: TimeInterval) -> AWSample {
        meter.missing(at: now)
        if gap.retains(endpoint, in: session, at: now) {
            return ("阿伟云 · 暂缺采样", endpoint, nil, true, .sampleMissing)
        }
        // Let an in-flight verification use its own fresh observations through
        // a brief read failure. An expired gap still discards its result.
        if !gap.withinGrace(at: now) { resetSamplingBaseline() }
        return ("阿伟云 · 暂缺采样", nil, nil, false, .sampleMissing)
    }

    func sample(_ capture: AWCapture = awCapture()) -> AWSample {
        let id: String
        switch capture {
        case let .inactive(reason):
            if connected { resetSamplingBaseline() }
            connected = false
            return ("等待 VPN 连接", nil, nil, false, reason)
        case let .missingCounters(session): id = session
        case let .verified(snapshot): id = snapshot.id
        }
        connected = true
        if id != sessionID {
            resetSamplingBaseline()
            sessionID = id
            meteredEndpoint = nil
            meter = FlowMeter()
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let snapshot = capture.snapshot else { return missingCounters(in: id, at: now) }
        // If the next tick returned late, expiry still requires a new proof.
        if gap.expired(at: now) { resetSamplingBaseline() }
        let proxyPort = snapshot.proxyPort
        resultLock.lock()
        let received = result
        result = nil
        let busy = verificationID != nil
        resultLock.unlock()
        if let received, received.0 == id {
            if let found = received.1, meteredEndpoint != found {
                meteredEndpoint = found
                meter = FlowMeter()
            } else if received.1 != endpoint {
                meter.resetBaseline()
            }
            endpoint = received.1
            nextAttempt = Date().addingTimeInterval(retryDelay)
            retryDelay = endpoint == nil ? min(300, retryDelay * 2) : 30
            nextVerification = Date().addingTimeInterval(180)
        }
        let counters: AWObservation?
        if let endpoint { counters = snapshot.passiveCounters(for: endpoint) }
        else { counters = snapshot.observation() }
        guard let counters else { return missingCounters(in: id, at: now) }
        if !gap.markValid(at: now) { meter.resetBaseline() }
        if !busy && ((endpoint == nil && Date() >= nextAttempt) || (endpoint != nil && Date() >= nextVerification)) {
            let token = UUID()
            resultLock.lock()
            verificationID = token
            resultLock.unlock()
            verification.async { [self] in
                let found = calibrate(id, proxyPort) {
                    self.resultLock.lock()
                    defer { self.resultLock.unlock() }
                    return self.verificationID != token
                }
                resultLock.lock()
                if verificationID == token {
                    result = (id, found)
                    verificationID = nil
                }
                resultLock.unlock()
            }
        }
        guard let endpoint else {
            meter.resetBaseline()
            let identifying = busy || Date() >= nextAttempt
            let text = identifying ? "正在识别 TCP 节点" : "等待可验证的 TCP 节点"
            return ("阿伟云 · " + text, nil, nil, false, identifying ? .identifyingRelay : .unverifiedRelay)
        }
        let connections = counters.flows.compactMap { flow -> Connection? in
            guard endpoint.matches(flow) else { return nil }
            return Connection(id: flow.key, upload: Int64(flow.sent), download: Int64(flow.received), chains: nil, metadata: nil)
        }
        let reading = meter.update(connections)
        return ("阿伟云 · TCP 节点", endpoint, reading, false, reading.elapsed == nil ? .baseline : .ready)
    }
}
