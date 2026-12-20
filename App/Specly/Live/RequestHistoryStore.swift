import Foundation
import Observation

/// One recorded HTTP exchange shown in the History sidebar module.
/// Metadata only (never persists secrets, headers, or bodies to disk).
struct RequestHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let operationID: String
    let methodRaw: String
    let path: String
    let url: String
    let title: String?
    let environmentName: String
    let statusCode: Int?
    let durationMs: Int?
    let sizeBytes: Int?
    let specStatusRaw: String
    let errorMessage: String?

    var method: HTTPMethod {
        HTTPMethod(rawValue: methodRaw.uppercased()) ?? .OTHER
    }

    var specStatus: SpecStatus {
        switch specStatusRaw {
        case "ok": .ok
        case "warn": .warn
        case "bad": .bad
        default: .none
        }
    }

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        operationID: String,
        method: HTTPMethod,
        path: String,
        url: String,
        title: String? = nil,
        environmentName: String,
        statusCode: Int? = nil,
        durationMs: Int? = nil,
        sizeBytes: Int? = nil,
        specStatus: SpecStatus = .none,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.operationID = operationID
        self.methodRaw = method.rawValue
        self.path = path
        self.url = url
        self.title = title
        self.environmentName = environmentName
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.sizeBytes = sizeBytes
        self.specStatusRaw = Self.raw(specStatus)
        self.errorMessage = errorMessage
    }

    private static func raw(_ status: SpecStatus) -> String {
        switch status {
        case .ok: "ok"
        case .warn: "warn"
        case .bad: "bad"
        case .none: "none"
        }
    }
}

/// Persists request history metadata (up to 100 entries) and keeps recent full response snapshots
/// in memory so clicking a History row opens the recorded response immediately.
@MainActor
@Observable
final class RequestHistoryStore {
    private static let storageKey = "history.entries.v1"
    private static let maxEntries = 100
    private static let maxCachedResponses = 40

    private let defaults: UserDefaults?
    private(set) var entries: [RequestHistoryEntry] = []
    /// In-memory response snapshots keyed by history entry ID (never written to disk).
    @ObservationIgnored private var cachedResponses: [UUID: (ResponseDisplay, JSONDocument)] = [:]
    @ObservationIgnored private var cachedOrder: [UUID] = []

    init(defaults: UserDefaults? = AppSettings.makeDefaults(), seedMock: Bool = false) {
        self.defaults = defaults
        if seedMock {
            entries = Self.mockEntries()
        } else {
            load()
        }
    }

    @discardableResult
    func record(
        operationID: String,
        method: HTTPMethod,
        path: String,
        url: String,
        title: String?,
        environmentName: String,
        statusCode: Int?,
        durationMs: Int?,
        sizeBytes: Int?,
        specStatus: SpecStatus,
        errorMessage: String? = nil,
        snapshot: (ResponseDisplay, JSONDocument)? = nil
    ) -> RequestHistoryEntry {
        let entry = RequestHistoryEntry(
            operationID: operationID,
            method: method,
            path: path,
            url: url,
            title: title,
            environmentName: environmentName,
            statusCode: statusCode,
            durationMs: durationMs,
            sizeBytes: sizeBytes,
            specStatus: specStatus,
            errorMessage: errorMessage
        )
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            let dropped = entries.suffix(from: Self.maxEntries)
            for item in dropped {
                cachedResponses.removeValue(forKey: item.id)
                cachedOrder.removeAll { $0 == item.id }
            }
            entries = Array(entries.prefix(Self.maxEntries))
        }
        if let snapshot {
            cachedResponses[entry.id] = snapshot
            cachedOrder.append(entry.id)
            while cachedOrder.count > Self.maxCachedResponses {
                let oldest = cachedOrder.removeFirst()
                cachedResponses.removeValue(forKey: oldest)
            }
        }
        save()
        return entry
    }

    func snapshot(for id: UUID) -> (ResponseDisplay, JSONDocument)? {
        cachedResponses[id]
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        cachedResponses.removeValue(forKey: id)
        cachedOrder.removeAll { $0 == id }
        save()
    }

    func clear() {
        entries = []
        cachedResponses = [:]
        cachedOrder = []
        save()
    }

    private func load() {
        guard let defaults, let data = defaults.data(forKey: Self.storageKey) else { return }
        if let decoded = try? JSONDecoder().decode([RequestHistoryEntry].self, from: data) {
            entries = Array(decoded.prefix(Self.maxEntries))
        }
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func mockEntries() -> [RequestHistoryEntry] {
        let now = Date()
        return [
            RequestHistoryEntry(
                timestamp: now.addingTimeInterval(-95),
                operationID: "getUser",
                method: .GET,
                path: "/users/{id}",
                url: "http://localhost:3000/users/usr_8412",
                title: "Get user",
                environmentName: "local",
                statusCode: 200,
                durationMs: 42,
                sizeBytes: 312,
                specStatus: .bad
            ),
            RequestHistoryEntry(
                timestamp: now.addingTimeInterval(-420),
                operationID: "listOrders",
                method: .GET,
                path: "/orders",
                url: "http://localhost:3000/orders?limit=20",
                title: "List orders",
                environmentName: "local",
                statusCode: 200,
                durationMs: 68,
                sizeBytes: 1480,
                specStatus: .ok
            ),
            RequestHistoryEntry(
                timestamp: now.addingTimeInterval(-86_400 - 1200),
                operationID: "createOrder",
                method: .POST,
                path: "/orders",
                url: "https://staging.acme.internal/orders",
                title: "Create order",
                environmentName: "staging",
                statusCode: 201,
                durationMs: 184,
                sizeBytes: 428,
                specStatus: .ok
            ),
        ]
    }
}
