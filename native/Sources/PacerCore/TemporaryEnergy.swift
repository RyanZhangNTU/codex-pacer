// TEMPORARY energy attribution. Remove this file and the Energy.live hooks together.
// Only the Mac app installs a sink, once at launch before any collectors start.
package enum Energy {
    nonisolated(unsafe) package static var live: (any EnergySink)?
    @TaskLocal package static var publication: Cause = .other

    // Numeric wire order shared with the offline driver. Each fits in one bit mask.
    package enum Cause: Int, Sendable {
        case other, clock, expiry, codexRoutes, codexHeartbeat, codexFallback, codexStream, codexDisconnect
        case codexLocal, durable, claudeRoutes, claudeHeartbeat, claudeRemote, claudeLocal, claudeTelemetry
        case claudeMaintenance, cloud, claudeOther, deepSeek, antigravity, workBuddy, codexQuota
        case claudeQuota, localQuota, deepSeekBalance, workBuddyCredits, motion, ui, mixed, hostScan
        case localOrdinary, localUrgent, remoteOrdinary, remoteUrgent, heartbeatOrdinary, heartbeatUrgent
        case telemetryOrdinary, telemetryUrgent

        func delivery(urgent: Bool) -> Self {
            switch self {
            case .claudeLocal: return urgent ? .localUrgent : .localOrdinary
            case .claudeHeartbeat: return urgent ? .heartbeatUrgent : .heartbeatOrdinary
            case .claudeTelemetry: return urgent ? .telemetryUrgent : .telemetryOrdinary
            default: return urgent ? .remoteUrgent : .remoteOrdinary
            }
        }
    }
    package enum Stage: Int, Sendable {
        case callback, reconcile, known, visibility, inbox, nodes, groups, codexSnapshot, hostReferences
        case combine, apply, delegation, prune, deadline, taskOptions, taskPresentation, taskCacheHit
        case compact, modelInvalidation, shellInvalidation, body, geometry, layout, frame, hosting
        case read, discovery, frameInput, publish, unchanged, ordinary, urgent, coalesced, quotaStart
        case quotaCheck, probe, fileRead, input, maintenance, setup, routeLookup, overview, layoutMeasure
        case activityUnchanged, nestedLayout, knownInput, sourceInput, compactCacheHit, watches, verify
    }
    package struct Input {
        package var rows = 0, requests = 0, performance = 0, retained = 0, bytes = 0
        package init(rows: Int = 0, requests: Int = 0, performance: Int = 0, retained: Int = 0, bytes: Int = 0) {
            self.rows = rows
            self.requests = requests
            self.performance = performance
            self.retained = retained
            self.bytes = bytes
        }
    }
}

package protocol EnergySink: AnyObject, Sendable {
    var currentCause: Energy.Cause? { get }
    func record(_ stage: Energy.Stage, _ cause: Energy.Cause?, _ input: Energy.Input, timed: Bool) -> (() -> Void)?
}

extension EnergySink {
    // Finish on the same thread, before any await. An omitted cause inherits the enclosing scope.
    package func span(_ stage: Energy.Stage, _ cause: Energy.Cause? = nil, _ input: Energy.Input = .init()) -> (() -> Void)? {
        record(stage, cause, input, timed: true)
    }
    package func hit(_ stage: Energy.Stage, _ cause: Energy.Cause? = nil, _ input: Energy.Input = .init()) {
        _ = record(stage, cause, input, timed: false)
    }
}
