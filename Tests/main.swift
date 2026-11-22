import Foundation

func expect(_ ok: Bool, _ reason: String) {
    if !ok { print("FAIL: " + reason); exit(1) }
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let port = Int(CommandLine.arguments[2])!
let config = ControllerConfig(label: "Fixture", host: "127.0.0.1", port: port, secret: "", proxyPort: 0)
let tcp = Controller(config)
let selected = try tcp.proxyConnections()
expect(selected.map(\.id) == ["proxied"], "connection chain leaf classification")
expect(tcp.path(localPort: 31001) == "Node", "route proof matches the proxied port")
expect(tcp.path(localPort: 31002) == nil, "direct flow cannot authorize a probe")

var meter = FlowMeter()
var connection = selected[0]
let baseline = meter.update([connection], at: 10)
expect(baseline.up == nil && baseline.down == nil && baseline.bytes == 0, "initial counters form a baseline")
connection.upload += 100
connection.download += 40
var short = connection
short.id = "short-lived"
short.upload = 20
short.download = 50
let next = meter.update([connection, short], at: 12)
expect(next.up == 60 && next.down == 45 && next.bytes == 210, "existing deltas and newly opened flow")
let closed = meter.update([connection], at: 13)
expect(closed.up == 0 && closed.down == 0 && closed.bytes == 210, "removed connection preserves total")
connection.upload += 1000
let gap = meter.update([connection], at: 23)
expect(gap.up == nil && gap.bytes == 210, "sleep gap establishes a fresh baseline")

func save(_ value: [String: Any], _ path: String) throws {
    let data = try JSONSerialization.data(withJSONObject: value)
    try data.write(to: folder.appendingPathComponent(path))
}
try save(["control_port": port, "secret": "fixture-only"], "service.json")
try save(["external-controller": "127.0.0.1:\(port)", "mixed-port": 34567, "secret": "fixture-only"],
         "service_core_patch_final.json")
expect(activeClashMi(connected: false, folder: folder) == nil, "stale settings excluded while inactive")
let active = activeClashMi(connected: true, folder: folder)
expect(active?.port == port && active?.proxyPort == 34567 && active?.secret == "fixture-only",
       "active Clash Mi configuration")
try save(["external-controller": "192.0.2.1:\(port)"], "service_core_patch_final.json")
expect(activeClashMi(connected: true, folder: folder) == nil, "never forward a credential off-loopback")
try save(["external-controller": "127.0.0.1:\(port)", "secret": "changed"], "service_core_patch_final.json")
expect(activeClashMi(connected: true, folder: folder) == nil, "inconsistent runtime pair rejected")

var checks = 0
let probe = TestPath { clientPort in
    expect(clientPort > 0, "libcurl provided the live socket port")
    checks += 1
    return nil
}
let refused = probe.measure(mode: 2, proxy: "http://127.0.0.1:\(port)")
expect(refused.state == -2 && checks == 1 && probe.identity == nil, "unproven upload stopped at route gate")
expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("payload-received").path),
       "no test request reached the fixture")
let allowed = TestPath { _ in "FixtureNode" }.measure(mode: 2, proxy: "http://127.0.0.1:\(port)")
expect(allowed.state == 0 && allowed.value > 0, "positive control completed over loopback")
try checkUploadSamples(in: folder)
try checkStalledUpload(in: folder, port: port)
try checkAdaptiveRoute(in: folder, port: port)
checkProbeRecovery()
checkSamplerDeadline()
checkRelayCalibration()
print("PASS: relay calibration, traffic accounting, client discovery, route gate, stalled upload, cancellation, retry, sampler deadline")
