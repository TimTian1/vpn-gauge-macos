#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
fixture_dir=$(mktemp -d /tmp/vpngauge-test.XXXXXXXX)
fixture_pid=""
cleanup() {
    if [[ -n "$fixture_pid" ]]; then
        kill "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    rm -rf "$fixture_dir"
}
trap cleanup EXIT
python3 Tests/fixture.py "$fixture_dir" &
fixture_pid=$!
for ((i=0; i < 100; i++)); do
    [[ -f "$fixture_dir/port" ]] && break
    sleep 0.05
done
port=$(cat "$fixture_dir/port")
export MACOSX_DEPLOYMENT_TARGET=13.0
xcrun clang -Wall -Wextra -Werror -c Tests/local-probe.c -o "$fixture_dir/local.o"
xcrun swiftc -swift-version 5 -import-objc-header Native/Probe.h \
    Sources/Controller.swift Sources/TrafficOrigin.swift Sources/ClashMi.swift Sources/ClashMiAccess.swift Sources/AWCalibration.swift Sources/Traffic.swift \
    Sources/ProbeSchedule.swift Sources/BandwidthStages.swift Sources/SamplingCadence.swift Sources/TelemetryDiagnostics.swift \
    Tests/*.swift "$fixture_dir/local.o" \
    -lcurl -o "$fixture_dir/verify"
VPN_GAUGE_TEST_URL="http://127.0.0.1:$port/payload" "$fixture_dir/verify" "$fixture_dir" "$port"
