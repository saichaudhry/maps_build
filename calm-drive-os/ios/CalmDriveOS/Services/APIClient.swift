import Foundation

// MARK: - Wire types (mirror backend/src/types.ts)

struct LatLng: Codable, Sendable, Hashable {
    var lat: Double
    var lon: Double
}

enum RouteMode: String, Codable, Sendable, CaseIterable {
    case fastest, calm
}

struct EtaBand: Codable, Sendable, Hashable {
    var baseSec: Double
    var eta50Sec: Double
    var eta90Sec: Double
    var multiplier: Double
    var cv: Double
    var source: String
}

struct RouteResult: Codable, Sendable, Hashable {
    var mode: RouteMode
    var durationSec: Double
    var distanceM: Double
    var shape: String
    var maneuverCount: Int
    var leftTurns: Int
    var signalCount: Int?
}

struct PlannedRoute: Codable, Sendable, Hashable {
    var mode: RouteMode
    var durationSec: Double
    var distanceM: Double
    var shape: String
    var maneuverCount: Int
    var leftTurns: Int
    var signalCount: Int?
    var band: EtaBand
}

struct PlanResponse: Codable, Sendable {
    var fastest: PlannedRoute
    var calm: PlannedRoute
    var recommended: RouteMode
    var reason: String

    func route(_ mode: RouteMode) -> PlannedRoute { mode == .calm ? calm : fastest }
}

struct LeaveTimeSample: Codable, Sendable, Hashable {
    var departAt: Date
    var eta50Sec: Double
    var eta90Sec: Double
    var feasible: Bool
}

struct LeaveTimeResponse: Codable, Sendable {
    var mode: RouteMode
    var route: RouteResult
    var feasible: Bool
    var leaveAt: Date
    var arriveBy50: Date
    var arriveBy90: Date
    var slackSec: Double
    var expectedLateSec: Double?
    var timeline: [LeaveTimeSample]
}

struct Errand: Codable, Sendable, Hashable {
    var category: String
    var query: String
    var brand: String?
    var dwellMin: Double
}

struct Place: Codable, Sendable, Hashable {
    var id: String
    var name: String
    var category: String
    var location: LatLng
    var source: String
    var corridorDistanceM: Double?
}

struct ErrandStop: Codable, Sendable, Hashable {
    var errand: Errand
    var place: Place
    var arriveOffsetSec: Double
}

struct ErrandsResponse: Codable, Sendable {
    var parsedBy: String
    var errands: [Errand]
    var unmatched: [Errand]
    var stops: [ErrandStop]
    var totalSec: Double
    var directSec: Double
    var detourSec: Double
    var route: RouteResult?
}

struct RerouteGateState: Codable, Sendable, Hashable {
    var pendingCandidateId: String?
    var pendingSince: Double?
    var consecutive: Int = 0
    var lastSwitchAt: Double?
}

struct RerouteCheckResponse: Codable, Sendable {
    enum Action: String, Codable, Sendable { case stay, pending, `switch` }
    var action: Action
    var reason: String
    var savingsSec: Double
    var state: RerouteGateState
}

// MARK: - Client

enum APIError: LocalizedError {
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case let .http(code, body): return "Server error \(code): \(body)"
        }
    }
}

struct APIClient: Sendable {
    var baseURL: URL
    var session: URLSession = .shared

    static let shared = APIClient(
        baseURL: URL(string: Bundle.main.object(forInfoDictionaryKey: "CalmDriveAPIBaseURL") as? String
            ?? "http://localhost:3000")!
    )

    // Backend returns ISO-8601 with milliseconds; accept both forms.
    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(raw) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(raw)"))
        }
        return d
    }

    /// Local wall-clock with offset ("2026-11-30T08:30:00-05:00"); Valhalla reads the local part.
    static func isoLocal(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: .current))
    }

    private func post<Body: Encodable, Out: Decodable>(_ path: String, _ body: Body) async throws -> Out {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw APIError.http(code, String(decoding: data.prefix(300), as: UTF8.self))
        }
        return try Self.makeDecoder().decode(Out.self, from: data)
    }

    private struct PlanBody: Encodable {
        var origin: LatLng
        var destination: LatLng
        var departAt: String?
        var dna: DriverDNAPayload?
    }

    func plan(from origin: LatLng, to destination: LatLng, departAt: Date? = nil,
              dna: DriverDNAPayload? = nil) async throws -> PlanResponse {
        try await post("plan", PlanBody(origin: origin, destination: destination,
                                        departAt: departAt.map(Self.isoLocal), dna: dna))
    }

    private struct LeaveBody: Encodable {
        var origin: LatLng
        var destination: LatLng
        var deadline: String
        var earliest: String?
        var mode: RouteMode
        var dna: DriverDNAPayload?
    }

    func leaveTime(from origin: LatLng, to destination: LatLng, deadline: Date, earliest: Date? = nil,
                   mode: RouteMode = .calm, dna: DriverDNAPayload? = nil) async throws -> LeaveTimeResponse {
        try await post("leave-time", LeaveBody(origin: origin, destination: destination,
                                               deadline: Self.isoLocal(deadline),
                                               earliest: earliest.map(Self.isoLocal), mode: mode, dna: dna))
    }

    private struct ErrandsBody: Encodable {
        var origin: LatLng
        var destination: LatLng
        var text: String
        var corridorMeters: Double?
        var mode: RouteMode
    }

    func errands(_ text: String, from origin: LatLng, to destination: LatLng,
                 corridorMeters: Double? = nil, mode: RouteMode = .calm) async throws -> ErrandsResponse {
        try await post("errands", ErrandsBody(origin: origin, destination: destination, text: text,
                                              corridorMeters: corridorMeters, mode: mode))
    }

    private struct RerouteBody: Encodable {
        var currentRemainingSec: Double
        var candidateRemainingSec: Double
        var candidateId: String
        var state: RerouteGateState?
    }

    func rerouteCheck(currentRemainingSec: Double, candidateRemainingSec: Double, candidateId: String,
                      state: RerouteGateState?) async throws -> RerouteCheckResponse {
        try await post("reroute/check", RerouteBody(currentRemainingSec: currentRemainingSec,
                                                    candidateRemainingSec: candidateRemainingSec,
                                                    candidateId: candidateId, state: state))
    }
}
