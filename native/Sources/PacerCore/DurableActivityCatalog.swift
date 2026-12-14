import Foundation

/// The catalog grants access to a thread on this executor. Lifecycle and
/// progress require evidence from IPC or that thread's own Durable history.
public struct DurableActivityCatalog: Equatable, Sendable {
    public static let hostID = "durable"
    public let scope: String
    public let threadIDs: Set<String>
    package let activeThreadIDs: Set<String>
    package let pollStartedAt: Date?

    public init(scope: String, threadIDs: [String]) {
        self.init(scope: scope, threadIDs: threadIDs, activeThreadIDs: [])
    }

    package init(scope: String, threadIDs: [String], activeThreadIDs: Set<String>, pollStartedAt: Date? = nil) {
        self.scope = scope
        self.pollStartedAt = pollStartedAt
        self.threadIDs = Set(threadIDs.compactMap { UUID(uuidString: $0)?.uuidString.lowercased() })
        self.activeThreadIDs = activeThreadIDs.intersection(self.threadIDs)
    }

    /// An idle or finished thread takes part only while it is this recent.
    package static let recentWindow: TimeInterval = 180

    public struct Page: Sendable {
        package let entries: [Entry]
        package let listedIDs: Set<String>
        public var threadIDs: [String] { entries.map(\.id) }
        public let nextCursor: String?
        /// The oldest update among all rows on the page, of any source.
        package let oldestUpdate: Date?
    }

    package struct Entry: Sendable {
        package let id: String
        package let name: String?
        package let updatedAt: Date?
        package let active: Bool
    }

    package static func page(_ result: JSONFieldView, environmentID: String, retaining: Set<String> = [],
                             now: Date = Date()) throws -> Page {
        let fields = try result.fields(["data", "nextCursor"])
        guard let data = fields["data"], data.isArray else { throw CodexClientError.invalidResponse }
        var threads: [Entry] = [], oldest: Double?
        var listedIDs = Set<String>()
        for item in try data.elements(maximumCount: 100) {
            let row = try item.fields(["id", "name", "threadSource", "updatedAt", "status", "environments", "ephemeral", "archived"])
            if let updated = row["updatedAt"]?.number() { oldest = min(oldest ?? updated, updated) }
            guard let id = threadID(row), listedIDs.insert(id).inserted else { continue }
            if let thread = try entry(row, id: id, environmentID: environmentID),
               thread.active || retaining.contains(thread.id) || (thread.updatedAt ?? .distantPast) >= now.addingTimeInterval(-recentWindow) {
                threads.append(thread)
            }
        }
        return Page(entries: threads, listedIDs: listedIDs, nextCursor: fields["nextCursor"]?.string(limit: 1024),
                    oldestUpdate: oldest.map(Date.init(timeIntervalSince1970:)))
    }

    package static func thread(_ result: JSONFieldView, id: String, environmentID: String) throws -> Entry? {
        guard let thread = try result.fields(["thread"])["thread"], thread.isObject else { throw CodexClientError.invalidResponse }
        let row = try thread.fields(["id", "name", "threadSource", "updatedAt", "status", "environments", "ephemeral", "archived"])
        guard threadID(row) == id else { return nil }
        return try entry(row, id: id, environmentID: environmentID)
    }

    private static func threadID(_ row: [String: JSONFieldView]) -> String? {
        row["id"]?.string(limit: 36).flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    private static func entry(_ row: [String: JSONFieldView], id: String, environmentID: String) throws -> Entry? {
        guard row["ephemeral"]?.boolean() != true, row["archived"]?.boolean() != true,
              ["aeon", "aeon_child"].contains(row["threadSource"]?.string() ?? ""),
              let environments = row["environments"], environments.isArray else { return nil }
        let local = try environments.elements(maximumCount: 32).contains { environment in
            try environment.fields(["environmentId"])["environmentId"]?.string(limit: 128) == environmentID
        }
        guard local else { return nil }
        let status = try row["status"].flatMap { $0.isObject ? try $0.fields(["type"])["type"]?.string() : nil }
        return Entry(id: id, name: row["name"]?.string(limit: 512),
                     updatedAt: row["updatedAt"]?.number().map(Date.init(timeIntervalSince1970:)), active: status == "active")
    }
}
