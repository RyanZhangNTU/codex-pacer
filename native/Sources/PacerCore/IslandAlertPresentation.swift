import Foundation

/// What a task alert says, the same on every platform. Hosts own timing,
/// motion and drawing. A notice is eligible only if its task has a top-level
/// row; request-only rows can navigate before a provider supplies the activity.
public struct IslandAlertPresentation: Identifiable, Sendable {
    public enum Kind: String, Sendable { case completed, interrupted, waiting }

    /// Beside a camera notch the task and its app take the two wings; any other
    /// screen centres one line: app, module and task. Only the notch decides.
    public enum Layout: String, Sendable {
        case wings, centered
        public init(notchWidth: Double) { self = notchWidth > 0 ? .wings : .centered }
    }

    public struct Item: Sendable {
        public enum Column: Equatable, Sendable {
            case status, model(String, effort: String?), speed(String), time(String)
        }

        public let date: Date
        public let eventID: TaskAlertSoundPolicy.EventID
        let requestPhaseID: TaskAlertSoundPolicy.EventID?
        let isBackfill: Bool
        public let kind: Kind
        public let activity: SessionActivity
        public let name: String
        public let model: String
        public let detail: String
        public let columns: [Column]

        public var status: String {
            switch kind {
            case .completed: L10n.text("island_alert.completed")
            case .interrupted, .waiting: detail
            }
        }

        public init?(notice: IslandNotice, rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest]) {
            guard notice.kind != .lowQuota else { return nil }
            let request = notice.taskRequestID.flatMap { id in requests.first { $0.id == id } }
            guard let row = rows.first(where: { $0.activity.id == (request?.activity.id ?? notice.taskActivityID) }),
                  IslandAlertPresentation.isTopLevel(row.activity) else { return nil }
            activity = row.activity
            date = request?.detectedAt ?? activity.phaseChangedAt ?? .distantPast
            if let request, activity.phase == .waitingForInput, let since = activity.phaseChangedAt,
               activity.waitingForApproval == (request.kind == .approval) {
                requestPhaseID = .waiting(activity: activity.id, turn: activity.turnID, since: since)
            } else { requestPhaseID = nil }
            if let request {
                eventID = .request(activity: activity.id, key: request.noticeKey, occurrence: request.noticeOccurrence)
                isBackfill = request.suppressesNotice || request.isBackfill
            } else if notice.kind == .waitingForInput {
                eventID = .waiting(activity: activity.id, turn: activity.turnID, since: date)
                isBackfill = activity.backfilledPhaseAt == date
            } else {
                eventID = .ending(activity: activity.id, turn: activity.turnID ?? String(date.timeIntervalSince1970))
                isBackfill = activity.isHistoricalCompletion || activity.backfilledPhaseAt == date
            }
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
            if !responses.isEmpty {
                let speed = responses.reduce(0.0) { $0 + Double($1.outputTokens) } / responses.reduce(0.0) { $0 + $1.duration }
                columns.append(.speed(ActivityTaskRowPresentation.rateText(speed)))
            } else if let start = activity.turnStartedAt, let rate = row.rate, rate.reportedAt >= start {
                columns.append(.speed(ActivityTaskRowPresentation.rateText(rate.value)))
            }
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

    public struct SummaryGroup: Equatable, Sendable {
        public let kind: Kind
        public let count: Int
        public var allFailed = false

        public init(kind: Kind, count: Int, allFailed: Bool = false) {
            self.kind = kind
            self.count = count
            self.allFailed = allFailed
        }

        public var text: String {
            let key = allFailed ? "failed" : kind.rawValue
            return L10n.text("island_alert.summary." + key, count)
        }
    }

    public let id = UUID()
    /// The newest arrival holds the alert; every other task is counted below it.
    public let latest: Item
    public var summary: [SummaryGroup] = []

    public init?(arrivals: [Item]) {
        guard let newest = arrivals.max(by: { $0.date < $1.date }) else { return nil }
        latest = newest
    }

    static func isTopLevel(_ activity: SessionActivity) -> Bool {
        activity.parentThreadID == nil && !activity.isCodexDelegation && !activity.isInternalReview
    }

    /// Other visible top-level tasks: waiting first, then unread failures or
    /// interruptions, then unread completions.
    public static func summary(rows: [ActivityTaskRowPresentation], requests: [PendingAttentionRequest],
                               excluding ownID: String) -> [SummaryGroup] {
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

    /// The top line's parts, in reading order for the centred layout.
    public var app: AgentProvider { latest.activity.provider }
    public var module: String { latest.activity.provider.displayName }

    /// Read once per presentation: task, app, each column, then the summary.
    public var announcement: String {
        var parts = [latest.name, module]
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

/// The alert's colours as sRGB values, shared by every platform. Dark values
/// match the black notch alert; light ones serve light materials.
public enum IslandAlertPalette {
    public enum Ink: Sendable { case primary, wing, secondary, tertiary, quaternary }

    public static func tint(_ kind: IslandAlertPresentation.Kind, light: Bool) -> Int {
        switch kind {
        case .completed: light ? 0x13906F : 0x5FD0B0
        case .interrupted: light ? 0xC2453A : 0xFF8A7A
        case .waiting: light ? 0xB5690F : 0xF0B260
        }
    }

    /// Task names and figures; the module beside a notch; the module, summary
    /// and units; the centred line's separator dot.
    public static func ink(_ ink: Ink, light: Bool) -> Int {
        switch ink {
        case .primary: light ? 0x1D1D1F : 0xF5F5F7
        case .wing: light ? 0x3A3A3C : 0xE9E9EE
        case .secondary: light ? 0x6E6E73 : 0xA1A1A6
        case .tertiary: light ? 0x86868B : 0x8E8E93
        case .quaternary: light ? 0xAEAEB2 : 0x636366
        }
    }

    /// Column dividers and the summary's top rule: black on light, white on dark.
    public static func rule(summary: Bool = false, light: Bool) -> (rgb: Int, opacity: Double) {
        light ? (0x000000, summary ? 0.08 : 0.10) : (0xFFFFFF, summary ? 0.09 : 0.12)
    }
}

/// Where an alert appears. The island at the top centre pops it up there,
/// beside the camera notch when the screen has one. Anywhere else it grows
/// from the collapsed island's own place: down from a top edge, up from a
/// bottom edge, inward from a side strip, and around a free bar. Every
/// platform calls this, so the rule is the same everywhere.
public enum IslandAlertPlacement {
    public struct Sides: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let top = Self(rawValue: 1)
        public static let bottom = Self(rawValue: 2)
        public static let left = Self(rawValue: 4)
        public static let right = Self(rawValue: 8)
    }

    public enum Origin: Equatable, Sendable {
        /// The island at the top centre; `notch` is the camera housing, if any.
        case topCenter(notch: CGRect?)
        /// The collapsed bar or strip, the screen edge it rests against
        /// (`.free` for none) and the corner its panel keeps while opening.
        case island(CGRect, edge: IslandPlacement.Edge, anchor: IslandGeometry.Anchor)
    }

    public struct Result: Equatable, Sendable {
        public var frame: CGRect
        /// The point that stays put while the alert grows and folds back.
        public var anchor: IslandGeometry.Anchor
        /// Sides against a screen edge: the corners on them stay square.
        public var flat: Sides
        /// Beside the camera: the two-wing top line and the black material.
        public var atNotch: Bool

        public init(frame: CGRect, anchor: IslandGeometry.Anchor, flat: Sides, atNotch: Bool) {
            self.frame = frame; self.anchor = anchor; self.flat = flat; self.atNotch = atNotch
        }

        /// The top line beside the camera, or the centred one anywhere else.
        public func layout(notchWidth: Double) -> IslandAlertPresentation.Layout {
            .init(notchWidth: atNotch ? notchWidth : 0)
        }
    }

    public static func menuBar(anchor: CGRect?, size: CGSize, visible: CGRect, fullScreen: Bool, showsInFullscreen: Bool) -> Result? {
        guard !fullScreen || showsInFullscreen else { return nil }
        let frame = IslandGeometry.menuBarDropdownFrame(anchor: anchor, visible: visible, width: size.width, contentHeight: size.height)
        return Result(frame: frame, anchor: .topCenter, flat: [], atNotch: false)
    }

    public static func place(_ origin: Origin, size: CGSize, screen: CGRect, visible: CGRect) -> Result {
        switch origin {
        case .topCenter(let notch):
            let housing = notch.flatMap { $0.isEmpty ? nil : $0 }
            let frame = IslandGeometry.Anchor.topCenter.frame(at: CGPoint(x: housing?.midX ?? screen.midX, y: screen.maxY), size: size)
            return Result(frame: frame, anchor: .topCenter, flat: .top, atNotch: housing != nil)
        case .island(let bar, let edge, let anchor):
            let grows: IslandGeometry.Anchor, flat: Sides, point: CGPoint
            switch edge {
            case .top:
                grows = .topCenter; flat = .top; point = CGPoint(x: bar.midX, y: bar.maxY)
            case .bottom:
                grows = .init(horizontal: .center, vertical: .bottom); flat = .bottom; point = CGPoint(x: bar.midX, y: bar.minY)
            case .left, .right:
                // A strip keeps its corner: it grows inward from the side, down
                // from a top corner and up from a bottom one.
                let left = edge == .left
                grows = .init(horizontal: left ? .left : .right, vertical: anchor.vertical)
                flat = left ? .left : .right
                point = CGPoint(x: left ? bar.minX : bar.maxX, y: anchor.vertical == .top ? bar.maxY : bar.minY)
            case .free:
                grows = .topCenter; flat = []; point = CGPoint(x: bar.midX, y: bar.midY + size.height / 2)
            }
            return Result(frame: clamp(grows.frame(at: point, size: size), into: visible), anchor: grows, flat: flat, atNotch: false)
        }
    }

    /// Kept inside the work area, so it never covers the Dock or taskbar.
    private static func clamp(_ frame: CGRect, into visible: CGRect) -> CGRect {
        guard !visible.isEmpty else { return frame }
        var frame = frame
        frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        return frame
    }
}
