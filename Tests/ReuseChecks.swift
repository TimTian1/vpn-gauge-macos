import Foundation

private struct FixtureRequest: Decodable {
    let socket: Int
    let port: Int
    let method: String
    let posted: Int
}

private final class FixtureGates {
    var fresh: String? = "FixtureNode"
    var existing: String? = "FixtureNode"
    var fullPorts = [Int]()
    var reusePorts = [Int]()

    func makePath() -> TestPath {
        TestPath(check: { port in
            self.fullPorts.append(port)
            return self.fresh
        }, recheck: { port in
            self.reusePorts.append(port)
            return self.existing
        })
    }
}

func checkConnectionReuse(in folder: URL, port: Int) throws {
    let address = "http://127.0.0.1:\(port)"
    defer { setenv("VPN_GAUGE_TEST_URL", address + "/payload", 1) }
    func measure(_ path: TestPath, _ name: String, _ action: String, mode: Int32) -> ProbeResult {
        setenv("VPN_GAUGE_TEST_URL", address + "/reuse/" + name + "/" + action, 1)
        // This short budget limits the measurement to a single completed sample.
        return path.measure(mode: mode, proxy: address, timeout: 2)
    }
    func requests(_ name: String) throws -> [FixtureRequest] {
        let log = try Data(contentsOf: folder.appendingPathComponent("reuse-" + name))
        return try log.split(separator: 10).map { try JSONDecoder().decode(FixtureRequest.self, from: Data($0)) }
    }

    let stable = FixtureGates()
    let path = stable.makePath()
    expect(measure(path, "stable", "warm", mode: 0).state == 0, "proved initial connection")
    expect(measure(path, "stable", "download", mode: 1).state == 0, "revalidated download")
    expect(measure(path, "stable", "upload", mode: 2).state == 0, "revalidated upload")
    let receipts = try requests("stable")
    expect(receipts.map(\.method) == ["GET", "GET", "POST"] && receipts.last?.posted == 32 * 1024,
           "server observed both GETs and the completed upload")
    let stablePort = receipts[0].port
    expect(Set(receipts.map(\.socket)).count == 1 && Set(receipts.map(\.port)) == [stablePort],
           "HTTP/1.1 kept the same accepted TCP socket for all three requests")
    expect(stable.fullPorts == [stablePort] && stable.reusePorts == [stablePort, stablePort],
           "only the first request used the full gate; every reused request was revalidated")

    let reopened = FixtureGates()
    let reconnect = reopened.makePath()
    expect(measure(reconnect, "reopen", "close", mode: 0).state == 0, "server closed the verified connection")
    expect(measure(reconnect, "reopen", "upload", mode: 2).state == 0, "fresh proof authorized the new upload")
    let reconnected = try requests("reopen")
    expect(reconnected.map(\.method) == ["GET", "POST"] && reconnected.last?.posted == 32 * 1024 &&
           Set(reconnected.map(\.socket)).count == 2, "server observed two distinct accepted sockets")
    expect(reopened.fullPorts == reconnected.map(\.port) && reopened.reusePorts.isEmpty,
           "the new socket required a full gate")

    for closed in [false, true] {
        for changedNode in [false, true] {
            let gate = FixtureGates()
            let probe = gate.makePath()
            let name = "deny-\(closed)-\(changedNode)"
            expect(measure(probe, name, closed ? "close" : "warm", mode: 0).state == 0,
                   name + " begins with one approved request")
            let current = changedNode ? "OtherNode" : nil
            gate.fresh = current
            gate.existing = current
            let result = measure(probe, name, "upload", mode: 2)
            expect(result.state == (changedNode ? -3 : -2) && result.value == 0 && probe.identity == nil,
                   name + " refuses a mismatching or missing proof before sending")
            let logged = try requests(name)
            expect(logged.map(\.method) == ["GET"] && logged[0].posted == 0,
                   name + " rejected POST never reached the server")
            expect(gate.fullPorts.count == (closed ? 2 : 1) && gate.reusePorts.count == (closed ? 0 : 1),
                   name + " invoked the correct connection gate")
        }
    }
}

func checkAWConnectionReuse() {
    let port = 31001
    let endpoint = AWEndpoint(peer: "relay.test", port: 8443, session: "fixture", proxyPort: 3128)
    let empty = AWObservation(flows: [], localReceived: nil, localSent: nil, udpCounters: [:])
    func observation(key: String = "socket-1", peerPort: Int = 8443,
                     localUp: Double = 900, localDown: Double = 2400,
                     relayUp: Double = 850, relayDown: Double = 2360) -> AWObservation {
        let flow = AWFlow(key: key, peer: endpoint.peer, peerPort: peerPort, received: relayDown, sent: relayUp)
        return AWObservation(flows: [flow], localReceived: localUp, localSent: localDown, udpCounters: [:])
    }

    let handshake = observation(localUp: 800, localDown: 2000, relayUp: 760, relayDown: 1980)
    let next = observation()
    let cases: [(String, Int, AWObservation?)] = [
        ("different local port", port + 1, next),
        ("unreadable or replaced session", port, nil),
        ("relay connection disappeared", port,
         AWObservation(flows: [], localReceived: next.localReceived, localSent: next.localSent, udpCounters: [:])),
        ("external socket replaced on the same relay", port, observation(key: "replacement")),
        ("peer changed to direct 443", port, observation(peerPort: 443)),
        ("local receive counter fell", port, observation(localUp: 899)),
        ("local send counter fell", port, observation(localDown: 2399)),
        ("relay upload counter fell", port, observation(relayUp: 849)),
        ("relay download counter fell", port, observation(relayDown: 2359))
    ]
    for (reason, candidatePort, snapshot) in cases {
        var current: AWObservation? = handshake
        let proof = AWProof(endpoint, observe: { port in
            guard let current else { return nil }
            return port == nil ? empty : current
        })
        proof.prepare()
        expect(proof.recheck(port) == nil, "revalidation alone cannot establish the initial route")
        proof.prepare()
        expect(proof.check(port) == endpoint.session, "full handshake identified the relay")
        current = next
        proof.prepare()
        expect(proof.recheck(port) == endpoint.session, "matching relay socket and growing counters retain proof")
        current = snapshot
        proof.prepare()
        expect(proof.recheck(candidatePort) == nil, reason + " invalidates the proof")
        if current == nil { expect(!proof.finish(), "missing session also fails the final confirmation") }
        current = next
        proof.prepare()
        expect(proof.recheck(port) == nil, "fresh counters alone cannot resurrect discarded proof after " + reason)
    }
    let direct = AWProof(endpoint, observe: { $0 == nil ? empty : observation(peerPort: 443) })
    direct.prepare()
    expect(direct.check(port) == nil && direct.recheck(port) == nil, "direct handshake can never prime a reusable proof")
}
