import Foundation

// ContinuousClock includes system sleep, so reopening a laptop cannot resume
// an old upload with a fresh time budget.
private let probeClockOrigin = ContinuousClock.now
func probeNow() -> TimeInterval {
    let elapsed = probeClockOrigin.duration(to: .now).components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
}

enum ProbeStage: Int, CaseIterable {
    case latency, download, upload

    var label: String {
        switch self {
        case .latency: return "测延迟"
        case .download: return "测下载"
        case .upload: return "测上传"
        }
    }
    var timeoutText: String {
        switch self {
        case .latency: return "延迟超时，可重试"
        case .download: return "下载超时，可重试"
        case .upload: return "上传超时，可重试"
        }
    }
    var limit: TimeInterval { self == .latency ? 15 : 30 }
}

enum ProbeStop: Equatable {
    case cancelled
    case timedOut(ProbeStage)
}

// Shared only by the serial probe worker and the UI watchdog. Monotonic
// deadlines cover preparation, route proof, retries, transfer and cleanup.
final class ProbeRun: @unchecked Sendable {
    let bandwidth: Bool
    private let lock = NSLock()
    private let globalDeadline: TimeInterval
    private var stage = ProbeStage.latency
    private var deadline: TimeInterval
    private var stopped: ProbeStop?

    init(bandwidth: Bool, at now: TimeInterval) {
        self.bandwidth = bandwidth
        globalDeadline = now + (bandwidth ? 65 : 12)
        deadline = min(globalDeadline, now + ProbeStage.latency.limit)
    }

    private func expire(at now: TimeInterval) {
        // Intermediate transfers may use their whole stage budget. Give the
        // worker a short window to report the timeout and start the next stage.
        // A wedged worker is still stopped, even if a native callback never returns.
        let handoff = bandwidth && stage != .upload ? 1.5 : 0
        if stopped == nil && now >= min(globalDeadline, deadline + handoff) {
            stopped = .timedOut(stage)
        }
    }

    @discardableResult
    func beginStage(_ next: ProbeStage, at now: TimeInterval = probeNow()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        expire(at: now)
        guard stopped == nil else { return false }
        if stage != next {
            stage = next
            deadline = min(globalDeadline, now + next.limit)
        }
        return true
    }

    func remaining(at now: TimeInterval = probeNow()) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        expire(at: now)
        return stopped == nil ? max(0, deadline - now) : 0
    }

    func stopReason(at now: TimeInterval = probeNow()) -> ProbeStop? {
        lock.lock(); defer { lock.unlock() }
        expire(at: now)
        return stopped
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = .cancelled
    }

    func progress(at now: TimeInterval = probeNow()) -> String {
        lock.lock(); defer { lock.unlock() }
        return "\(stage.label) · 剩 \(max(0, Int(ceil(deadline - now)))) 秒"
    }
}

// A cancelled worker retains its slot until native teardown returns. A manual
// request can replace a background latency check and occupy one pending slot.
struct ProbeSchedule {
    private(set) var worker: ProbeRun?
    private(set) var pendingUntil: TimeInterval?

    mutating func begin(bandwidth: Bool, at now: TimeInterval = probeNow()) -> ProbeRun? {
        guard worker == nil else { return nil }
        let run = ProbeRun(bandwidth: bandwidth, at: now)
        worker = run
        return run
    }

    mutating func queueManual(at now: TimeInterval = probeNow()) -> Bool {
        guard let worker, pendingUntil == nil,
              !worker.bandwidth || worker.stopReason(at: now) != nil else { return false }
        worker.cancel()
        pendingUntil = now + 5
        return true
    }

    mutating func expirePending(at now: TimeInterval = probeNow()) -> Bool {
        guard let until = pendingUntil, now >= until else { return false }
        pendingUntil = nil
        return true
    }

    func accepts(_ run: ProbeRun, at now: TimeInterval = probeNow()) -> Bool {
        worker === run && run.stopReason(at: now) == nil
    }

    mutating func release(_ run: ProbeRun, at now: TimeInterval = probeNow()) -> Bool {
        guard worker === run else { return false }
        let shouldRun = pendingUntil.map { now < $0 } ?? false
        worker = nil
        pendingUntil = nil
        return shouldRun
    }

    mutating func invalidate() {
        worker?.cancel()
        pendingUntil = nil
    }
}
