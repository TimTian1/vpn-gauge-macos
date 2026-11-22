import Foundation

func checkProbeRecovery() {
    var schedule = ProbeSchedule()
    guard let run = schedule.begin(bandwidth: true, at: 100) else {
        fatalError("initial manual test did not start")
    }
    expect(run.beginStage(.download, at: 102) && run.beginStage(.upload, at: 105),
           "successful stages advance to upload")
    expect(!schedule.queueManual(at: 108), "duplicate taps do not queue a simultaneous test")
    expect(run.beginStage(.upload, at: 129) && run.remaining(at: 130) == 5,
           "retrying path verification cannot extend the upload deadline")
    expect(run.stopReason(at: 135) == .timedOut(.upload) && !schedule.accepts(run, at: 135),
           "stuck upload becomes terminal and late results are rejected")
    expect(schedule.queueManual(at: 136), "manual retry can wait for transfer cleanup")
    expect(schedule.begin(bandwidth: true, at: 136) == nil, "two native workers cannot overlap")
    expect(schedule.release(run, at: 137), "cleanup unblocks the queued retry")
    guard let retry = schedule.begin(bandwidth: true, at: 137) else {
        fatalError("retry after timeout did not start")
    }
    expect(!schedule.release(run, at: 138) && schedule.accepts(retry, at: 138),
           "a stale callback cannot finish a newer run")
    expect(retry.beginStage(.download, at: 151) && retry.beginStage(.upload, at: 180),
           "long successful stages can advance")
    expect(retry.stopReason(at: 202) == .timedOut(.upload),
           "global deadline bounds the whole test even if upload starts late")
    _ = schedule.release(retry, at: 203)

    let automatic = schedule.begin(bandwidth: false, at: 205)!
    expect(schedule.queueManual(at: 206) && automatic.stopReason(at: 206) == .cancelled,
           "manual request preempts the automatic latency worker")
    expect(!schedule.expirePending(at: 210) && schedule.expirePending(at: 211),
           "unresponsive cleanup cannot keep the manual request pending indefinitely")
    expect(!schedule.release(automatic, at: 212), "expired request does not launch unexpectedly")
    let newest = schedule.begin(bandwidth: true, at: 213)!
    schedule.invalidate()
    expect(!schedule.accepts(newest, at: 213) && newest.stopReason(at: 213) == .cancelled,
           "changing the client cancels previous measurements")
    _ = schedule.release(newest, at: 214)
    expect(schedule.worker == nil && schedule.pendingUntil == nil, "schedule returns to idle")
}

func checkSamplerDeadline() {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["10"]
    let start = ProcessInfo.processInfo.systemUptime
    let result = boundedOutput(child, timeout: 0.2)
    expect(result == nil && ProcessInfo.processInfo.systemUptime - start < 2,
           "a nonresponsive telemetry command observes its own deadline")
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    expect(!child.isRunning, "timed-out sampler is stopped before the next test")
}
