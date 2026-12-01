import AppKit
import PacerCore

/// A notice is eligible only if its task has a top-level row. Request-only rows
/// can navigate before a provider has supplied the full activity.
struct IslandAlert: Identifiable {
    enum Kind: String { case completed, interrupted, waiting }
    struct Item {
        let date: Date
        let kind: Kind
        let activity: SessionActivity
        let name: String
        let model: String
        let detail: String

        init?(notice: IslandNotice, rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest]) {
            guard notice.kind != .lowQuota else { return nil }
            let request = notice.taskRequestID.flatMap { id in requests.first { $0.id == id } }
            guard let row = rows.first(where: { $0.activity.id == (request?.activity.id ?? notice.taskActivityID) }),
                  row.activity.parentThreadID == nil, !row.activity.isCodexDelegation, !row.activity.isInternalReview else { return nil }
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
        }
    }

    let id = UUID()
    let latest: Item
    let items: [Item]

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
    var subtitle: String { items.count > 1 ? items.reversed().map(\.name).joined(separator: " · ") : latest.detail }
    var trailing: String { L10n.text("island_alert." + latest.kind.rawValue) }
    var announcement: String {
        var parts = [title, items.count == 1 ? latest.model : "", subtitle].filter { !$0.isEmpty }
        if parts.last != trailing { parts.append(trailing) }
        return parts.joined(separator: ", ")
    }
}

extension IslandModel {
    func presentTaskAlerts(_ notices: [IslandNotice]) {
        guard islandAlertPopups, !notices.isEmpty, !expanded, !pinned, !interactionSuspended,
              !sleeping, !stopped else { return }
        let rows = taskPresentation.rows
        let items = notices.compactMap { IslandAlert.Item(notice: $0, rows: rows, requests: attentionRequests) }
                           .sorted { $0.date < $1.date }
        guard let next = IslandAlert(replacing: alert, with: items) else { return }
        let replacing = alert != nil
        alert = next
        if !islandMoving { onAlertAnnouncement?(next.announcement) }
        if !replacing {
            cancelHover()
            if islandPointerInside && !islandMoving { trackAlertPointer(true) }
        } else if alertHasLanded && !islandPointerInside {
            scheduleAlertDeadline(after: 5)
        }
        onLayoutChange?()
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
