import Foundation

struct SamplingCadence {
    private(set) var interval: TimeInterval = 1
    private var idleSeconds: TimeInterval = 0
    var automaticLatencyInterval: TimeInterval {
        switch interval {
        case 1: return 60
        case 20: return 600
        default: return 180
        }
    }
    var canCheckCoreActivity: Bool { interval >= 8 }

    mutating func observe(down: Double?, up: Double?, elapsed: TimeInterval?, forceFast: Bool = false) {
        guard !forceFast, down == 0, up == 0, let elapsed, elapsed.isFinite, elapsed > 0 else {
            reset()
            return
        }
        idleSeconds += elapsed
        switch idleSeconds {
        case 60...: interval = 20
        case 30...: interval = 8
        case 10...: interval = 3
        default: interval = 1
        }
    }

    mutating func reset() {
        idleSeconds = 0
        interval = 1
    }
}

struct TrendPoint: Equatable {
    let age: TimeInterval
    let value: Double?
    let duration: TimeInterval
}

struct TrendVertex: Equatable {
    let age: TimeInterval
    let value: Double
}

// Rates are averages of counter intervals. Plot them at the interval centres,
// extending each continuous run only as far as its measured edges.
func trendLines(for samples: [TrendPoint]) -> [[TrendVertex]] {
    var lines: [[TrendVertex]] = []
    var line: [TrendVertex] = []
    var end: TrendVertex?
    func add(_ point: TrendVertex) {
        if line.last != point { line.append(point) }
    }
    func finish() {
        guard let last = end else { return }
        add(last)
        lines.append(line)
        line.removeAll(keepingCapacity: true)
        end = nil
    }
    for sample in samples {
        guard let value = sample.value, value.isFinite, value >= 0 else { finish(); continue }
        let startAge = sample.age + sample.duration
        if let last = end, last.age - startAge > 0.000001 { finish() }
        if line.isEmpty { add(TrendVertex(age: startAge, value: value)) }
        add(TrendVertex(age: (startAge + sample.age) / 2, value: value))
        end = TrendVertex(age: sample.age, value: value)
    }
    finish()
    return lines
}

struct RateHistory {
    private struct Sample {
        let time: TimeInterval
        let down: Double?
        let up: Double?
        let duration: TimeInterval
    }
    private var observations: [Sample] = []

    mutating func append(down: Double?, up: Double?, at time: TimeInterval, elapsed: TimeInterval? = nil) {
        guard time.isFinite else { return }
        if let last = observations.last {
            if time < last.time { observations.removeAll(keepingCapacity: true) }
            else if time == last.time { observations.removeLast() }
        }
        var duration = elapsed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        if let previous = observations.last { duration = min(duration, time - previous.time) }
        observations.removeAll { time - $0.time > 60 }
        observations.append(Sample(time: time, down: down, up: up, duration: duration))
    }

    private func points(_ key: KeyPath<Sample, Double?>) -> [TrendPoint] {
        guard let end = observations.last?.time else { return [] }
        return observations.map { sample in
            let age = end - sample.time
            return TrendPoint(age: age, value: sample[keyPath: key], duration: min(sample.duration, 60 - age))
        }
    }

    var down: [TrendPoint] { points(\.down) }
    var up: [TrendPoint] { points(\.up) }
}
