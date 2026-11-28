import Foundation

// The controller that supplied counters can stay the same while its optional test port changes.
enum TrafficOrigin: Equatable {
    case aw(AWEndpoint)
    case clashMi(ControllerConfig)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.aw(first), .aw(second)): return first == second
        case let (.clashMi(first), .clashMi(second)): return first.sameController(as: second)
        default: return false
        }
    }

    var client: DiagnosticClient {
        switch self {
        case .aw: return .aw
        case .clashMi: return .clashMi
        }
    }
}

struct ActiveSource: Equatable {
    var config: ControllerConfig?
    var endpoint: AWEndpoint?
    var client: DiagnosticClient

    var trafficOrigin: TrafficOrigin? {
        switch client {
        case .aw:
            return endpoint.map(TrafficOrigin.aw)
        case .clashMi:
            return config.map(TrafficOrigin.clashMi)
        case .unrecognized:
            return nil
        }
    }

    func startsNewHistory(after previous: TrafficOrigin?) -> Bool {
        guard let previous else { return false }
        if let current = trafficOrigin { return current != previous }
        return client != .unrecognized && client != previous.client
    }
}
