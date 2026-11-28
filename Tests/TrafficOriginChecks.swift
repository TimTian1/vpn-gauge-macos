import Foundation

func checkTrafficOrigins() {
    let endpoint = AWEndpoint(peer: "relay.test", port: 8443, session: "one", proxyPort: 3128)
    let original = ActiveSource(config: nil, endpoint: endpoint, client: .aw)
    let missing = ActiveSource(config: nil, endpoint: nil, client: .unrecognized)
    expect(!missing.startsNewHistory(after: original.trafficOrigin), "temporary lookup failure retains measured history")
    var changed = endpoint
    changed.session = "two"
    expect(ActiveSource(config: nil, endpoint: changed, client: .aw).startsNewHistory(after: original.trafficOrigin),
           "verified new relay session starts a new graph")
    let unconfigured = ActiveSource(config: nil, endpoint: nil, client: .clashMi)
    expect(unconfigured.startsNewHistory(after: original.trafficOrigin), "a confirmed client switch clears the former graph")
    var config = ControllerConfig(label: "Fixture", host: "127.0.0.1", port: 2345, secret: "fixture", proxyPort: 3456)
    let clash = ActiveSource(config: config, endpoint: nil, client: .clashMi)
    config.proxyPort = 0
    let disabled = ActiveSource(config: config, endpoint: nil, client: .clashMi)
    expect(!disabled.startsNewHistory(after: clash.trafficOrigin) && disabled != clash,
           "losing just the test port preserves the graph but invalidates the old test path")
    config.secret = "new-fixture"
    expect(ActiveSource(config: config, endpoint: nil, client: .clashMi).startsNewHistory(after: clash.trafficOrigin),
           "replacing the authenticated statistics source also starts a new graph")
    config.secret = "fixture"
    config.port += 1
    expect(ActiveSource(config: config, endpoint: nil, client: .clashMi).startsNewHistory(after: clash.trafficOrigin),
           "a different statistics controller starts a new graph")
}
