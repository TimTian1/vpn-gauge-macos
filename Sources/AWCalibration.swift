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
        guard !isCancelled(), let before = observation(in: session) else { return nil }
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

final class AWProof {
    let endpoint: AWEndpoint
    private var before: AWObservation?
    init(_ endpoint: AWEndpoint) { self.endpoint = endpoint }
    func prepare() {
        before = observation(in: endpoint.session)
    }
    func check(_ port: Int) -> String? {
        guard let before, inspectHandshake(before: before, port: port, session: endpoint.session,
                                            proxyPort: endpoint.proxyPort) == endpoint else { return nil }
        return endpoint.session
    }
    func finish() -> Bool { awSnapshot()?.id == endpoint.session }
}

final class AWMonitor {
    private var sessionID: String?
    private var endpoint: AWEndpoint?
    private var meteredEndpoint: AWEndpoint?
    private var connected = false
    private var retryDelay: TimeInterval = 30
    private var nextAttempt = Date.distantPast
    private var nextVerification = Date.distantPast
    private var meter = FlowMeter()
    private let verification = DispatchQueue(label: "VPNGauge.relayVerification", qos: .utility)
    private let resultLock = NSLock()
    private var verificationID: UUID?
    private var result: (String, AWEndpoint?)?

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
        meter.resetBaseline()
        refresh()
    }

    func sample() -> (label: String, endpoint: AWEndpoint?, reading: TrafficReading?) {
        guard let snapshot = awSnapshot() else {
            if connected { resetSamplingBaseline() }
            connected = false
            return ("等待 VPN 连接", nil, nil)
        }
        let id = snapshot.id, proxyPort = snapshot.proxyPort
        connected = true
        if id != sessionID {
            resetSamplingBaseline()
            sessionID = id
            meteredEndpoint = nil
            meter = FlowMeter()
        }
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
        if !busy && ((endpoint == nil && Date() >= nextAttempt) || (endpoint != nil && Date() >= nextVerification)) {
            let token = UUID()
            resultLock.lock()
            verificationID = token
            resultLock.unlock()
            verification.async { [self] in
                let found = calibrateAW(session: id, port: proxyPort) {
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
        guard let endpoint, let flows = snapshot.observation()?.flows else {
            meter.resetBaseline()
            let text = busy || Date() >= nextAttempt ? "正在识别 TCP 节点" : "等待可验证的 TCP 节点"
            return ("阿伟云 · " + text, nil, nil)
        }
        let connections = flows.compactMap { flow -> Connection? in
            guard endpoint.matches(flow) else { return nil }
            return Connection(id: flow.key, upload: Int64(flow.sent), download: Int64(flow.received), chains: nil, metadata: nil)
        }
        return ("阿伟云 · TCP 节点", endpoint, meter.update(connections))
    }
}
