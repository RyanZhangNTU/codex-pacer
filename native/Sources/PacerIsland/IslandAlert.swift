import AppKit
import PacerCore

/// A notice is eligible only if its task has a top-level row. Request-only rows
/// can navigate before a provider has supplied the full activity.
struct IslandAlert: Identifiable {
    enum Kind: String { case completed, interrupted, waiting }
    struct Item {
        enum Column: Equatable {
            case status, model(String, effort: String?), speed(String), time(String)
        }

        let date: Date
        let kind: Kind
        let activity: SessionActivity
        let name: String
        let model: String
        let detail: String
        let columns: [Column]

        var status: String {
            switch kind {
            case .completed: L10n.text("island_alert.completed")
            case .interrupted, .waiting: detail
            }
        }

        init?(notice: IslandNotice, rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest]) {
            guard notice.kind != .lowQuota else { return nil }
            let request = notice.taskRequestID.flatMap { id in requests.first { $0.id == id } }
            guard let row = rows.first(where: { $0.activity.id == (request?.activity.id ?? notice.taskActivityID) }),
                  IslandAlert.isTopLevel(row.activity) else { return nil }
            activity = row.activity
            date = request?.detectedAt ?? activity.phaseChangedAt ?? .distantPast
            name = row.title
            model = row.model
            switch notice.kind {
            case .completed where !activity.turnFailed:
                kind = .completed
                let time = ActivityTaskRowPresentation.turnTimeText(activity, phase: .completed, now: date, includingSeconds: true)
                detail = time.map { L10n.text("island_alert.duration", $0) } ?? ""
            case .completed, .interrupted:
                kind = .interrupted
                detail = activity.turnFailed ? L10n.text("activity.failed") : L10n.text("island_alert.interrupted")
            case .waitingForInput:
                kind = .waiting
                detail = (request?.kind ?? row.attention ?? (activity.waitingForApproval ? .approval : .input)).label
            case .lowQuota: return nil
            }
            var columns: [Column] = [.status]
            if activity.modelName != nil { columns.append(.model(row.model, effort: row.effort)) }
            // A waiting task reports its turn so far: the speed of its settled
            // responses and the time until it asked.
            let responses = activity.settledResponses
            let speed = responses.isEmpty ? row.rate?.value
                : responses.reduce(0.0) { $0 + Double($1.outputTokens) } / responses.reduce(0.0) { $0 + $1.duration }
            if let speed { columns.append(.speed(ActivityTaskRowPresentation.rateText(speed))) }
            let end = kind == .waiting ? date : activity.phaseChangedAt
            if let start = activity.turnStartedAt, let end, let time = Self.duration(end.timeIntervalSince(start)) {
                columns.append(.time(time))
            }
            self.columns = columns
        }

        private static func duration(_ seconds: TimeInterval) -> String? {
            guard seconds >= 0, seconds < Double(Int.max) else { return nil }
            let whole = Int(seconds), minutes = whole / 60
            if whole < 60 { return L10n.text("island_alert.time.seconds", whole) }
            if minutes >= 1440 { return L10n.text("island_alert.time.days_hours", minutes / 1440, minutes / 60 % 24) }
            if minutes >= 60 { return L10n.text("island_alert.time.hours_minutes", minutes / 60, minutes % 60) }
            if whole % 60 == 0 { return L10n.text("island_alert.time.minutes", minutes) }
            return L10n.text("island_alert.time.minutes_seconds", minutes, whole % 60)
        }
    }

    struct SummaryGroup: Equatable {
        let kind: Kind
        let count: Int
        var allFailed = false

        var text: String {
            let key = allFailed ? "failed" : kind.rawValue
            return L10n.text("island_alert.summary." + key, count)
        }
    }

    let id = UUID()
    let latest: Item
    let items: [Item]
    var summary: [SummaryGroup] = []

    private static func isTopLevel(_ activity: SessionActivity) -> Bool {
        activity.parentThreadID == nil && !activity.isCodexDelegation && !activity.isInternalReview
    }

    static func summary(rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest], excluding ownID: String) -> [SummaryGroup] {
        let pending = Set(requests.map { $0.activity.id })
        var waiting = 0, failed = 0, interrupted = 0, completed = 0
        for row in rows where row.activity.id != ownID && isTopLevel(row.activity) {
            if pending.contains(row.activity.id) || row.activity.phase == .waitingForInput {
                waiting += 1
            } else if row.unread {
                if row.activity.turnFailed { failed += 1 }
                else if row.phase == .interrupted { interrupted += 1 }
                else if row.phase == .completed { completed += 1 }
            }
        }
        return [
            SummaryGroup(kind: .waiting, count: waiting),
            SummaryGroup(kind: .interrupted, count: failed + interrupted, allFailed: interrupted == 0),
            SummaryGroup(kind: .completed, count: completed)
        ].filter { $0.count > 0 }
    }

    init?(replacing previous: Self?, with arrivals: [Item]) {
        guard let newest = arrivals.last else { return nil }
        latest = newest
        var seen = Set<String>()
        let newestFirst = ((previous?.items ?? []) + arrivals).reversed().filter { seen.insert($0.activity.id).inserted }
        items = newestFirst.reversed()
    }

    var title: String {
        guard items.count > 1 else { return latest.name }
        let kind = items.allSatisfy { $0.kind == latest.kind } ? latest.kind.rawValue : "mixed"
        return L10n.text("island_alert.count." + kind, items.count)
    }
    /// One task's status sits on the trailing side, as it does beside the
    /// camera, so its line keeps only what the status doesn't say.
    var subtitle: String {
        guard items.count == 1 else { return items.reversed().map(\.name).joined(separator: " · ") }
        return latest.kind == .completed ? latest.detail : ""
    }
    var trailing: String { items.count == 1 ? latest.status : L10n.text("island_alert." + latest.kind.rawValue) }
    var announcement: String {
        var parts = [title, items.count == 1 ? latest.model : "", subtitle].filter { !$0.isEmpty }
        if parts.last != trailing { parts.append(trailing) }
        return parts.joined(separator: ", ")
    }

    func announcement(camera: Bool) -> String {
        guard camera else { return announcement }
        var parts = [latest.name, latest.activity.provider.displayName]
        for column in latest.columns {
            switch column {
            case .status: parts.append(latest.status)
            case .model(let name, let effort): parts.append([name, effort].compactMap { $0 }.joined(separator: " "))
            case .speed(let value): parts.append(value + " t/s")
            case .time(let value): parts.append(L10n.text("island_alert.duration", value))
            }
        }
        if !summary.isEmpty {
            parts.append(L10n.text("island_alert.summary.also") + " " + summary.map(\.text).joined(separator: ", "))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension IslandModel {
    func presentTaskAlerts(_ notices: [IslandNotice]) {
        guard islandAlertPopups, !notices.isEmpty, !expanded, !pinned, !interactionSuspended,
              !sleeping, !stopped else { return }
        let tasks = taskPresentation
        let items = notices.compactMap { IslandAlert.Item(notice: $0, rows: tasks.rows, requests: tasks.requests) }
                           .sorted { $0.date < $1.date }
        guard var next = IslandAlert(replacing: alert, with: items) else { return }
        next.summary = IslandAlert.summary(rows: tasks.rows, requests: tasks.requests, excluding: next.latest.activity.id)
        let replacing = alert != nil
        alert = next
        if !islandMoving { onAlertAnnouncement?(next.announcement(camera: screenNotchSize.height > 0)) }
        if !replacing {
            cancelHover()
            if islandPointerInside && !islandMoving { trackAlertPointer(true) }
        } else if alertHasLanded && !islandPointerInside {
            scheduleAlertDeadline(after: 5)
        }
        onLayoutChange?()
    }

    func refreshAlertSummary() {
        guard var alert else { return }
        let tasks = taskPresentation
        let summary = IslandAlert.summary(rows: tasks.rows, requests: tasks.requests, excluding: alert.latest.activity.id)
        guard summary != alert.summary else { return }
        alert.summary = summary
        self.alert = alert
        if screenNotchSize.height > 0 { onLayoutChange?() }
    }

    func alertLanded() {
        guard alert != nil, !alertHasLanded else { return }
        alertHasLanded = true
        if !islandPointerInside, alertDeadline == nil { scheduleAlertDeadline(after: 5) }
    }

    func trackAlertPointer(_ entered: Bool) {
        alertDeadline?.cancel()
        alertDeadline = nil
        if entered {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.islandPointerInside, let item = self.alert?.latest else { return }
                self.alertTaskID = item.activity.id
                self.setExpanded(true)
            }
            alertDeadline = work
            scheduleAlertWork(0.4, work)
        } else { scheduleAlertDeadline(after: 1.5) }
    }

    private func scheduleAlertDeadline(after seconds: TimeInterval) {
        alertDeadline?.cancel()
        guard !holdsDemoAlert else { alertDeadline = nil; return }
        let work = DispatchWorkItem { [weak self] in self?.dismissAlert() }
        alertDeadline = work
        scheduleAlertWork(seconds, work)
    }

    func dismissAlert(layout: Bool = true) {
        guard alert != nil else { return }
        alertDeadline?.cancel()
        alertDeadline = nil
        alertHasLanded = false
        alert = nil
        if layout { onLayoutChange?() }
    }

    func clickAlert() {
        guard let activity = alert?.latest.activity else { return }
        dismissAlert()
        open(activity)
    }

    /// Page and scroll position are scoped to this opening of the panel.
    var alertTaskPage: Int? {
        guard let alertTaskID, let index = visibleActivities.firstIndex(where: { $0.id == alertTaskID }) else { return nil }
        return index / taskPresentation.pagination.pageSize
    }
}

enum DemoAlert: String {
    case completed, interrupted, approval, many
    init?(arguments: [String]?) {
        guard let arguments, let flag = arguments.firstIndex(of: "--demo-alert"),
              arguments.indices.contains(flag + 1) else { return nil }
        self.init(rawValue: arguments[flag + 1])
    }
}
