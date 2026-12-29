import AppKit
import PacerCore

/// The alert's content comes from Core, so every platform says the same.
typealias IslandAlert = IslandAlertPresentation

extension IslandModel {
    func presentTaskAlerts(_ notices: [IslandNotice]) {
        guard !notices.isEmpty, !sleeping, !stopped else { return }
        let tasks = taskPresentation
        let items = activityState.alertItems(for: notices, tasks: tasks)
        if taskAlertSoundPolicy.consume(items, enabled: taskAlertSound && allowsTaskAlertSound,
                                        uptime: ProcessInfo.processInfo.systemUptime) != nil {
            playTaskAlertSound(taskAlertSoundName)
        }
        guard islandAlertPopups, !expanded, !pinned, !interactionSuspended, !isMenuBar || permitsMenuBarAlert(),
              var next = IslandAlert(arrivals: items) else { return }
        next.summary = IslandAlert.summary(rows: tasks.rows, requests: tasks.requests, excluding: next.latest.activity.id)
        let replacing = alert != nil
        if !replacing { onWillPresentAlert?() }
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

    func refreshAlertSummary() {
        guard var alert else { return }
        let tasks = taskPresentation
        let summary = IslandAlert.summary(rows: tasks.rows, requests: tasks.requests, excluding: alert.latest.activity.id)
        guard summary != alert.summary else { return }
        alert.summary = summary
        self.alert = alert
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
                if self.isMenuBar, self.expanded { self.onFocusRequested?() }
                self.alertHandoff = self.expanded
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
