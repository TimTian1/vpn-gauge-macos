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
connection.upload += 500
connection.download += 100
let idle = meter.update([connection], at: 18)
expect(idle.up == 100 && idle.down == 20 && idle.bytes == 810,
       "a five-second idle poll retains existing connection bytes")
short.id = "new-burst"
short.upload = 25
short.download = 75
let burst = meter.update([connection, short], at: 24.25)
expect(burst.up == 4 && burst.down == 12 && burst.bytes == 910,
       "a new flow at a delayed poll uses the actual 6.25-second interval")
meter.resetBaseline()
connection.upload += 1000
let wake = meter.update([connection], at: 25)
expect(wake.up == nil && wake.down == nil && wake.bytes == burst.bytes,
       "explicit wake establishes a new baseline even after a short clock interval")
connection.download += 24
let awake = meter.update([connection], at: 27)
expect(awake.down == 12 && awake.up == 0 && awake.bytes == 934,
       "rates resume after wake without losing the previous observed total")
var replacement = FlowMeter()
let switched = replacement.update([connection], at: 28)
expect(switched.bytes == 0 && switched.up == nil && switched.down == nil,
       "a fresh source cannot inherit rates or total from the previous source")

func save(_ value: [String: Any], _ path: String) throws {
    let data = try JSONSerialization.data(withJSONObject: value)
    try data.write(to: folder.appendingPathComponent(path))
}
try save(["control_port": port, "secret": "fixture-only"], "service.json")
let serviceFile = folder.appendingPathComponent("service.json")
guard let authorized = clashMiServiceConfig(at: serviceFile) else {
    fatalError("valid selected service file did not produce a controller")
}
expect(authorized.host == "127.0.0.1" && authorized.port == port &&
       authorized.secret == "fixture-only" && authorized.proxyPort == 0,
       "selected file identifies the local controller without assuming a traffic port")
let runtime = Controller(authorized)
try save(["mixed-port": 31011, "port": 31012], "runtime-ports.json")
let mixed = try runtime.runtimeProxyPort()
expect(mixed == 31011, "prefer the runtime mixed listener when both support HTTP")
try save(["mixed-port": 0, "port": 31022], "runtime-ports.json")
let changed = try runtime.runtimeProxyPort()
expect(changed == 31022, "read current HTTP port when the mixed listener is disabled")
try save(["mixed-port": 65536, "port": -1, "socks-port": 31011], "runtime-ports.json")
let invalid = try runtime.runtimeProxyPort()
expect(invalid == 0, "invalid ports and a SOCKS-only listener cannot authorize an HTTP probe")
var wrongCredential = authorized
wrongCredential.secret = "fixture-incorrect"
expect((try? Controller(wrongCredential).runtimeProxyPort()) == nil,
       "a controller authentication failure is distinct from disabled listeners")
try save(["control_port": port, "secret": ""], "service.json")
expect(clashMiServiceConfig(at: serviceFile) == nil, "refuse a selected service file without a credential")
for invalidPort in [0, -1, 65536] {
    try save(["control_port": invalidPort, "secret": "fixture-only"], "service.json")
    expect(clashMiServiceConfig(at: serviceFile) == nil, "refuse an invalid controller port")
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
try checkSlowLink(in: folder, port: port)
try checkConnectionReuse(in: folder, port: port)
checkAWConnectionReuse()
checkProbeRecovery()
checkBandwidthStages()
try checkSelectedService(in: folder)
try checkTelemetryDiagnostics(in: folder)
checkTrafficOrigins()
checkSamplerDeadline()
checkAdaptiveSampling()
checkClashRecovery()
checkMinuteHistory()
checkRelayCalibration()
print("PASS: relay calibration, traffic accounting, adaptive sampling, minute history, client discovery, route gate, verified socket reuse, stalled upload, cancellation, retry, sampler deadline, local diagnostic logging")
