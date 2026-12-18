import Foundation

/// A streaming export. Hosts supply files and the save dialog. All values come
/// from the numeric snapshot, never from the live detail resolver.
package enum HistoryCSV {
    package enum Table: String, Sendable, CaseIterable {
        case tasks, states, requests, tools, compactions, quota, gaps
        var header: String {
            switch self {
            case .tasks: return "segment,session,parent,service,project,model,host,start,last_evidence,partial,continuation,context,capacity,credit_micros"
            case .states: return "segment,time,state"
            case .requests: return "segment,request,time,model,input,read,write,write_5m,write_1h,output,speed,start,end,ttft_ms,generation_ms,timing,first_output,context,capacity,cost_nano_cny,partial,accounting_only,origin,service"
            case .tools: return "segment,tool,name,start,end,mode,parent,cost_nano_cny"
            case .compactions: return "segment,time,trigger,before,after"
            case .quota: return "service,window,minutes,reset,time,used_percent,rollout,gap,redeemed"
            case .gaps: return "service,time"
            }
        }
    }
    package static func export(_ days: [HistoryDay], in interval: DateInterval, provider: AgentProvider? = nil,
                               project: String? = nil, host: String? = nil, hideProjectNames: Bool = false, combined: Bool = false,
                               includeHeader: Bool = true, write: (Table, Data) throws -> Void) throws {
        let range = interval.start.historyMS..<interval.end.historyMS
        let utc = ISO8601DateFormatter()
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func stamp(_ at: Int?) -> String {
            guard let at else { return "" }
            return utc.string(from: Date(timeIntervalSince1970: Double(at) / 1000))
        }
        func n(_ value: Int?) -> String { value.map(String.init) ?? "" }
        func quote(_ value: String) -> String {
            let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines).first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var buffers: [Table: String] = [:]
        // One file from the Mac save panel. Use the same quoting and allowlist
        // as the per-table export, with a discriminator and one fixed header.
        var columns = ["record"]
        var indices: [Table: [Int]] = [:]
        if combined {
            for table in Table.allCases {
                for field in table.header.components(separatedBy: ",") {
                    if !columns.contains(field) { columns.append(field) }
                    indices[table, default: []].append(columns.firstIndex(of: field)!)
                }
            }
            if includeHeader { try write(.tasks, Data((columns.joined(separator: ",") + "\r\n").utf8)) }
        }
        func row(_ table: Table, _ fields: [String]) {
            if combined {
                var cells = [String](repeating: "", count: columns.count)
                cells[0] = table.rawValue
                for (position, field) in zip(indices[table] ?? [], fields) { cells[position] = quote(field) }
                buffers[table, default: ""] += cells.joined(separator: ",") + "\r\n"
                return
            }
            buffers[table, default: ""] += fields.map(quote).joined(separator: ",") + "\r\n"
        }
        for t in Table.allCases where !combined { try write(t, Data((t.header + "\r\n").utf8)) }
        func flush() throws {
            for (t, text) in buffers { try write(t, Data(text.utf8)) }
            buffers.removeAll(keepingCapacity: true)
        }
        for s in HistoryDay.joinedSegments(days) where (provider == nil || provider == s.provider) &&
                (project == nil || (project == s.project && host == s.host)) && s.last >= range.lowerBound && s.start < range.upperBound {
            try Task.checkCancellation()
            if !s.accountingOnly {
                row(.tasks, [s.id, s.session, s.parent ?? "", s.provider.rawValue, hideProjectNames ? "" : s.project ?? "",
                             s.model ?? "", s.host ?? "local", stamp(max(range.lowerBound, s.start)), stamp(min(range.upperBound, s.last)),
                             String(s.partial), String(s.continuation), n(s.context), n(s.capacity), n(s.creditMicros)])
            }
            for m in s.marks where range.contains(m.at) { row(.states, [s.id, stamp(m.at), String(describing: m.state)]) }
            for r in s.requests.values where range.contains(r.at) {
                let t = r.tokens
                var fields = [s.id, r.id, stamp(r.at), r.model ?? "", n(t.input), n(t.read), n(t.write), n(t.write5m), n(t.write1h), n(t.output)]
                fields += [String(describing: r.speed), stamp(r.start), stamp(r.end), n(r.ttft), n(r.generation),
                           String(describing: r.timing), String(describing: r.firstOutput)]
                fields += [n(r.context), n(r.capacity), n(r.costNanoCNY), String(r.partial), String(r.accountingOnly), r.origin.rawValue, s.provider.rawValue]
                row(.requests, fields)
            }
            for t in s.tools.values where range.contains(t.start ?? t.end ?? 0) {
                row(.tools, [s.id, t.id, t.name ?? "", stamp(t.start), stamp(t.end), String(describing: t.mode), t.parent ?? "", n(t.costNanoCNY)])
            }
            for c in s.compactions where range.contains(c.at) {
                row(.compactions, [s.id, stamp(c.at), String(describing: c.trigger), n(c.before), n(c.after)])
            }
            try flush()
        }
        for day in days {
            try Task.checkCancellation()
            if project == nil {
                for q in day.quota where (provider == nil || provider == q.provider) && range.contains(q.at) {
                    row(.quota, [q.provider.rawValue, q.window, String(q.minutes), stamp(q.reset), stamp(q.at), String(q.used),
                                 String(q.rollout), String(q.gap), String(q.redeemed)])
                }
            }
            for (id, gaps) in day.gaps where project == nil && (provider == nil || provider == id) {
                for at in gaps where range.contains(at) { row(.gaps, [id.rawValue, stamp(at)]) }
            }
            try flush()
        }
    }
}

extension HistoryRecorder {
    package func csv(_ query: HistoryQuery, interval: DateInterval) async throws -> Data {
        let (days, epoch) = try await snapshot(in: interval, calendar: .current, pricingRevision: try HistoryPricing.bundled().revision)
        var data = Data()
        try HistoryCSV.export(days, in: interval, provider: query.provider, project: query.project, host: query.host,
                              hideProjectNames: query.hideProjectNames, combined: true) { _, bytes in data += bytes }
        try await checkEpoch(epoch)
        return data
    }
}

extension HistoryRecorder {
    /// Resolve filters on root tasks for each local day, then include their child
    /// requests and tools. A session may match on one day and not the next.
    package func taskCSV(_ query: HistoryTaskQuery, interval: DateInterval, calendar: Calendar = .current) async throws -> Data {
        guard query.project != nil || query.host != nil || query.source != nil || query.result != nil ||
                !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return try await csv(query.dayQuery(interval.start.historyMS), interval: interval)
        }
        let pricing = try HistoryPricing.bundled()
        let expected = await currentEpoch()
        var bytes = Data()
        var start = interval.start
        repeat {
            try Task.checkCancellation()
            let end = min(interval.end, calendar.dateInterval(of: .day, for: start)!.end)
            let slice = DateInterval(start: start, end: end)
            let parts = try await taskParts(in: slice, calendar: calendar, revision: pricing.revision, epoch: expected)
            let data = HistoryAnalytics(days: parts, query: query.dayQuery(start.historyMS),
                                        now: interval.end, calendar: calendar, pricing: pricing)
            let matches = Set(data.taskRows().filter(query.matches).map(\.id))
            var day = HistoryDay()
            for item in data.work where matches.contains(item.root) && item.intersects(data.current) {
                day.segments[item.segment.id] = item.segment
            }
            try HistoryCSV.export([day], in: slice, hideProjectNames: query.hideProjectNames, combined: true,
                                  includeHeader: bytes.isEmpty) { _, chunk in bytes += chunk }
            start = end
        } while start < interval.end
        try await checkEpoch(expected)
        return bytes
    }
}
