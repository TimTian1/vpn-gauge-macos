import Foundation

struct SamplingCadence {
    private(set) var interval: TimeInterval = 1
    private var idleSeconds: TimeInterval = 0
    var automaticLatencyInterval: TimeInterval { interval == 1 ? 60 : 180 }

    mutating func observe(down: Double?, up: Double?, elapsed: TimeInterval?, forceFast: Bool = false) {
        guard !forceFast, down == 0, up == 0, let elapsed, elapsed.isFinite, elapsed > 0 else {
            reset()
            return
        }
        idleSeconds += elapsed
        interval = idleSeconds >= 30 ? 5 : (idleSeconds >= 10 ? 3 : 1)
    }

    mutating func reset() {
        idleSeconds = 0
        interval = 1
    }
}

struct TrendPoint: Equatable {
    let age: TimeInterval
    let value: Double?
}

struct RateHistory {
    private struct Sample {
        let time: TimeInterval
        let down: Double?
        let up: Double?
    }
    private var observations: [Sample] = []

    mutating func append(down: Double?, up: Double?, at time: TimeInterval) {
        guard time.isFinite else { return }
        if let last = observations.last {
            if time < last.time { observations.removeAll(keepingCapacity: true) }
            else if time == last.time { observations.removeLast() }
        }
        observations.removeAll { time - $0.time > 60 }
        observations.append(Sample(time: time, down: down, up: up))
    }

    private func points(_ key: KeyPath<Sample, Double?>) -> [TrendPoint] {
        guard let end = observations.last?.time else { return [] }
        return observations.map { TrendPoint(age: end - $0.time, value: $0[keyPath: key]) }
    }

    var down: [TrendPoint] { points(\.down) }
    var up: [TrendPoint] { points(\.up) }
}
