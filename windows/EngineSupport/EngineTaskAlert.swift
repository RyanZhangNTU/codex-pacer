import Foundation
import PacerCore

struct EngineAlertPalette: Codable, Equatable {
    struct Rule: Codable, Equatable {
        let rgb: Int
        let opacity: Double
    }
    struct Tone: Codable, Equatable {
        let tints: [String: Int]
        let primary, wing, secondary, tertiary, quaternary: Int
        let columnRule, summaryRule: Rule

        init(light: Bool) {
            let kinds: [IslandAlertPresentation.Kind] = [.completed, .interrupted, .waiting]
            tints = Dictionary(uniqueKeysWithValues: kinds.map { ($0.rawValue, IslandAlertPalette.tint($0, light: light)) })
            primary = IslandAlertPalette.ink(.primary, light: light)
            wing = IslandAlertPalette.ink(.wing, light: light)
            secondary = IslandAlertPalette.ink(.secondary, light: light)
            tertiary = IslandAlertPalette.ink(.tertiary, light: light)
            quaternary = IslandAlertPalette.ink(.quaternary, light: light)
            func rule(_ summary: Bool) -> Rule {
                let value = IslandAlertPalette.rule(summary: summary, light: light)
                return Rule(rgb: value.rgb, opacity: value.opacity)
            }
            columnRule = rule(false)
            summaryRule = rule(true)
        }
    }
    let light, dark: Tone
    static let shared = Self(light: Tone(light: true), dark: Tone(light: false))
}

struct EngineAlertGroup: Codable, Equatable {
    let kind: String
    let count: Int
    let text: String

    init(_ group: IslandAlertPresentation.SummaryGroup) {
        kind = group.kind.rawValue
        count = group.count
        text = group.text
    }
}

struct EngineTaskAlert: Codable, Equatable {
    struct Column: Codable, Equatable {
        let kind: String
        var text: String?
        var effort: String?

        init(_ value: IslandAlertPresentation.Item.Column) {
            switch value {
            case .status: kind = "status"
            case let .model(name, effort): kind = "model"; text = name; self.effort = effort
            case let .speed(value): kind = "speed"; text = value
            case let .time(value): kind = "time"; text = value
            }
        }
    }
    let kind, taskId, layout, name, module, app, status, announcement: String
    let notchWidth: Double
    let date: Double
    let columns: [Column]
    let projectsHidden: Bool
    // Only the leading notice has these. Its first frame can be drawn and spoken
    // immediately, even if another notice is already crossing the pipe.
    var initialSummary: [EngineAlertGroup]?
    var alertAnnouncement: String?

    init(_ alert: IslandAlertPresentation, hideProjects: Bool, notchWidth: Double = 0) {
        let item = alert.latest
        kind = item.kind.rawValue
        taskId = item.activity.id
        self.notchWidth = notchWidth
        layout = IslandAlertPresentation.Layout(notchWidth: notchWidth).rawValue
        name = item.name
        module = alert.module
        app = alert.app.rawValue
        status = item.status
        announcement = alert.announcement
        date = item.date.timeIntervalSince1970
        columns = item.columns.map(Column.init)
        projectsHidden = hideProjects
    }
}

struct EngineAlertBatch {
    struct Lead {
        let noticeId: String
        let presentation: IslandAlertPresentation
        var taskId: String { presentation.latest.activity.id }

        func updated(rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest]) -> IslandAlertPresentation {
            var value = presentation
            value.summary = IslandAlertPresentation.summary(rows: rows, requests: requests, excluding: taskId)
            return value
        }
    }
    let lead: Lead?
    let alerts: [EngineTaskAlert?]
    let items: [IslandAlertPresentation.Item]
    let rows: [ActivityTaskRowPresentation]

    init(notices: [IslandNotice], tasks: ActivityTaskPresentation, observed: [SessionActivity], hideProjects: Bool, at date: Date) {
        let rows = Self.alertRows(tasks, observed: observed, hideProjects: hideProjects, at: date)
        self.rows = rows
        let noticeItems = notices.map { IslandAlertPresentation.Item(notice: $0, rows: rows, requests: tasks.requests) }
        items = noticeItems.compactMap { $0 }
        var values = noticeItems.map { item in
            item.flatMap { IslandAlertPresentation(arrivals: [$0]) }.map { EngineTaskAlert($0, hideProjects: hideProjects) }
        }
        if let newest = IslandAlertPresentation(arrivals: items),
           let index = noticeItems.firstIndex(where: { item in
               item?.activity.id == newest.latest.activity.id && item?.date == newest.latest.date &&
                   item?.kind == newest.latest.kind && item?.status == newest.latest.status
           }) {
            let selected = Lead(noticeId: notices[index].id, presentation: newest)
            let full = selected.updated(rows: rows, requests: tasks.requests)
            values[index]?.initialSummary = full.summary.map(EngineAlertGroup.init)
            values[index]?.alertAnnouncement = full.announcement
            lead = selected
        } else { lead = nil }
        alerts = values
    }

    // A request-only row has no family metadata. If a source has already observed
    // that thread, give Core its real activity so a review cannot look like a root.
    private static func alertRows(_ tasks: ActivityTaskPresentation, observed: [SessionActivity], hideProjects: Bool,
                                  at date: Date) -> [ActivityTaskRowPresentation] {
        guard !tasks.requests.isEmpty, !observed.isEmpty else { return tasks.rows }
        let roots = Set(tasks.groups.map(\.primary.id))
        let missing = Set(tasks.requests.map(\.activity.id)).subtracting(roots)
        guard !missing.isEmpty else { return tasks.rows }
        let known = Dictionary(observed.filter { missing.contains($0.id) }.map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        guard !known.isEmpty else { return tasks.rows }
        return tasks.rows.map { row in
            guard let activity = known[row.activity.id] else { return row }
            return ActivityTaskRowPresentation(activity: activity, attention: row.attention, unread: row.unread,
                options: .init(hideProjects: hideProjects), at: date)
        }
    }
}
