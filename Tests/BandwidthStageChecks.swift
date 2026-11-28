import Foundation

// Synchronous fake transport and clock. No sockets or sleeps are used here.
func checkBandwidthStages() {
    let ok = StageResponse(state: 0, value: 10, node: "fixture-a")
    let unverified = StageResponse(state: -2, value: 0, node: nil)
    let errored = StageResponse(state: -1, value: 0, node: nil)
    let timeout = StageResponse(state: -4, value: 0, node: nil)
    var calls: [ProbeStage] = [], updates: [ProbeStage] = [], waits: [Double] = []
    var time: TimeInterval = 0
    func simulate(bandwidth: Bool = true, retries: Bool = false,
                  reply: (ProbeStage, TimeInterval, ProbeRun) -> StageResponse) -> StageReport {
        time = 0
        calls = []; updates = []; waits = []
        let run = ProbeRun(bandwidth: bandwidth, at: time)
        return runProbeStages(run, retryPath: retries, now: { time }, pause: { delay in
            waits.append(delay)
            time += delay
        }, request: { stage, budget, _ in
            calls.append(stage)
            return reply(stage, budget, run)
        }, update: { stage, _, _ in updates.append(stage) })
    }

    let recovered = simulate(retries: true) { stage, _, _ in stage == .latency ? unverified : ok }
    expect(calls == [.latency, .latency, .latency, .download, .upload] && updates == [.download, .upload],
           "unproven latency does not suppress separately verified throughput")
    expect(waits.count == 2 && (0.2...0.4).contains(waits[0]) && (0.6...1).contains(waits[1]),
           "busy-route retries use distinct bounded waits")
    expect(recovered.issue == nil && recovered.values[.latency] == nil && recovered.values[.download] == 10 &&
           recovered.values[.upload] == 10, "full bandwidth success after latency failure")

    let partial = simulate(retries: true) { stage, _, _ in stage == .download ? errored : ok }
    expect(calls == [.latency, .download, .upload] && waits.isEmpty &&
           partial.values[.upload] == 10 && partial.values[.download] == nil &&
           partial.issue == "下载失败，可重试", "failed download is not retried and upload still runs")

    let missingProof = simulate(retries: true) { stage, _, _ in
        stage == .upload ? StageResponse(state: 0, value: 99, node: nil) : ok
    }
    expect(updates == [.latency, .download] && missingProof.values[.download] == 10 &&
           missingProof.values[.upload] == nil && missingProof.issue == "上传路径未确认，可重试" &&
           waits.isEmpty, "a missing node cannot publish throughput or repeat a completed payload")

    let softDeadline = simulate { stage, budget, run in
        if stage == .download {
            expect(budget == 29, "manual request leaves time to publish and release the stage")
            time += budget + 1
            expect(run.remaining(at: time) == 0 && run.stopReason(at: time) == nil,
                   "stage deadline closes requests but permits timely handoff")
            return timeout
        }
        return ok
    }
    expect(calls == [.latency, .download, .upload] && softDeadline.issue == "下载超时，可重试" &&
           softDeadline.values[.upload] == 10, "timeout at the download deadline still permits upload")

    let nothing = simulate { stage, _, _ in stage == .upload ? timeout : unverified }
    expect(nothing.values.isEmpty && nothing.issue == "下载路径未确认，上传超时",
           "two different failed directions have distinct explanations")
    let mixed = simulate { stage, _, _ in
        stage == .download ? StageResponse(state: 0, value: 11, node: "fixture-b") : ok
    }
    expect(calls == [.latency, .download] && mixed.values.isEmpty && mixed.issue == "节点已切换，请重测",
           "changed target invalidates partial results before upload")
    let cancelled = simulate { stage, _, run in
        if stage == .download { run.cancel() }
        return ok
    }
    expect(calls == [.latency, .download] && cancelled.values[.download] == nil &&
           cancelled.issue == "测速已取消", "cancelled stage cannot publish or start a new direction")
    let expired = simulate { stage, _, _ in
        if stage == .download { time = 65 }
        return ok
    }
    expect(calls == [.latency, .download] && expired.values[.download] == nil && expired.issue != nil,
           "overall expiry prevents any further requests")
    let stale = simulate { stage, _, _ in
        if stage == .download { time = 32 }
        return ok
    }
    expect(calls == [.latency, .download] && stale.values[.download] == nil && stale.issue != nil,
           "worker that outlives its teardown allowance cannot continue or publish stale data")
    let passive = simulate(bandwidth: false, retries: true) { _, budget, _ in
        expect(budget == 12, "automatic latency retains its existing budget")
        return unverified
    }
    expect(calls == [.latency] && passive.issue != nil && waits.isEmpty,
           "auto latency neither starts transfer stages nor retries attribution")
}
