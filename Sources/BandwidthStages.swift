import Foundation

struct StageResponse {
    let state: Int32
    let value: Double
    let node: String?
}

struct StageReport {
    var values: [ProbeStage: Double] = [:]
    var node: String?
    var issue: String?
}

private enum StageFailure: String {
    case unverified = "路径未确认"
    case timeout = "超时"
    case failed = "失败"
}

private func stageIssue(_ failures: [ProbeStage: StageFailure], bandwidth: Bool) -> String? {
    if !bandwidth {
        return failures[.latency].map { "延迟" + $0.rawValue + "，可重试" }
    }
    switch (failures[.download], failures[.upload]) {
    case (nil, nil):
        // Both requested throughput readings succeeded, even if latency did not.
        return nil
    case let (down?, nil):
        return "下载" + down.rawValue + "，可重试"
    case let (nil, up?):
        return "上传" + up.rawValue + "，可重试"
    case let (down?, up?):
        if down == up { return "上下行" + down.rawValue + "，可重试" }
        return "下载" + down.rawValue + "，上传" + up.rawValue
    }
}

func runProbeStages(_ run: ProbeRun, retryPath: Bool,
                    now: @escaping () -> TimeInterval = probeNow,
                    pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                    request: (ProbeStage, TimeInterval, @escaping () -> Bool) -> StageResponse,
                    update: (ProbeStage, Double, String) -> Void) -> StageReport {
    var report = StageReport()
    var failures: [ProbeStage: StageFailure] = [:]
    var expectedNode: String?
    let attempts = run.bandwidth && retryPath ? 3 : 1
    // Native cleanup and publication should finish before the UI watchdog fires.
    let reserve: TimeInterval = run.bandwidth ? 1 : 0
    for stage in run.bandwidth ? ProbeStage.allCases : [.latency] {
        guard run.beginStage(stage, at: now()) else { break }
        for attempt in 0..<attempts {
            let seconds = run.remaining(at: now()) - reserve
            guard seconds > 0 else { failures[stage] = .timeout; break }
            let reply = request(stage, seconds) { run.remaining(at: now()) <= 0 }
            if run.stopReason(at: now()) != nil { break }
            if reply.state == -3 || (reply.node != nil && expectedNode != nil && expectedNode != reply.node) {
                return StageReport(issue: "节点已切换，请重测")
            }
            if let node = reply.node { expectedNode = node }
            if run.remaining(at: now()) <= 0 {
                failures[stage] = .timeout
                break
            }
            if reply.state == -5 {
                run.cancel()
                break
            }
            if reply.state == 0, let node = reply.node, reply.value.isFinite, reply.value > 0 {
                report.values[stage] = reply.value
                report.node = node
                update(stage, reply.value, node)
                break
            }
            let unresolved = reply.state == -2 || (reply.state == 0 && reply.node == nil)
            if reply.state == -2, attempt + 1 < attempts {
                // Offset the next independent handshake from competing periodic traffic.
                let wait = attempt == 0 ? Double.random(in: 0.2...0.4) : Double.random(in: 0.6...1.0)
                pause(min(wait, max(0, run.remaining(at: now()) - reserve)))
                continue
            }
            failures[stage] = unresolved ? .unverified : (reply.state == -4 ? .timeout : .failed)
            break
        }
        if run.stopReason(at: now()) != nil { break }
    }
    switch run.stopReason(at: now()) {
    case let .timedOut(stage): report.issue = stage.timeoutText
    case .cancelled: report.issue = "测速已取消"
    case nil: report.issue = stageIssue(failures, bandwidth: run.bandwidth)
    }
    return report
}
