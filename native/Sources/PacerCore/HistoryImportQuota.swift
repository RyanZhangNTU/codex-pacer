import Foundation

/// Adjacent readings in one rollout connect their cycles, including an
/// early reset or a plan change. Store the component, not every point.
struct HistoryImportQuota {
    struct Cycle: Hashable {
        let window: String
        let minutes, deadline: Int
        var length: Int { minutes * 60_000 }
        init(_ q: HistoryQuota) {
            window = q.window; minutes = q.minutes; deadline = q.reset ?? 0
        }
        func matches(_ other: Self) -> Bool {
            window == other.window && minutes == other.minutes && abs(deadline - other.deadline) <= 60_000
        }
    }
    var anchors = [Cycle: Set<String>]()
    var files = [String: Set<Cycle>]()
    var cycles = Set<Cycle>()
    var linked = Set<Cycle>(), conflicts = Set<Cycle>()
    var linkedFiles = Set<String>()

    mutating func observe(_ q: HistoryQuota, file: String? = nil) {
        guard q.provider == .codex, q.reset != nil, [300, 10080].contains(q.minutes) else { return }
        let cycle = Cycle(q)
        if let file {
            files[file, default: []].insert(cycle)
            cycles.insert(cycle)
        } else if !q.rollout { anchors[cycle, default: []].insert(q.scope) }
    }

    // A cycle linked through a rollout can appear in another file with
    // a few seconds of reset jitter. Require the entire group to agree
    // within one minute so a series of small offsets cannot bridge a shift.
    private func matchingDeadlines() -> [Set<Cycle>] {
        let ordered = cycles.sorted { ($0.window, $0.minutes, $0.deadline) < ($1.window, $1.minutes, $1.deadline) }
        var groups = [Set<Cycle>]()
        var start = 0
        while start < ordered.count {
            var end = start + 1
            while end < ordered.count, ordered[end - 1].matches(ordered[end]) { end += 1 }
            if end > start + 1, ordered[start].matches(ordered[end - 1]) {
                groups.append(Set(ordered[start..<end]))
            }
            start = end
        }
        return groups
    }

    mutating func resolve(scope: String, stop: () -> Bool) {
        var owners = [Cycle: Set<String>]()
        for cycle in cycles {
            for (anchor, scopes) in anchors where anchor.matches(cycle) { owners[cycle, default: []].formUnion(scopes) }
        }
        // Propagate every scope. Never pick the first visiting account when
        // two verified accounts have conflicting claims to a component.
        let all = cycles.union(anchors.keys)
        let components = Array(files.values) + matchingDeadlines()
        var changed = true
        while changed && !stop() {
            changed = false
            for members in components {
                var scopes = Set<String>()
                for c in members { scopes.formUnion(owners[c] ?? []) }
                for c in members where !scopes.isEmpty && owners[c] != scopes {
                    owners[c] = scopes; changed = true
                }
            }
            let known = Set(owners.keys).union(anchors.keys)
            for c in cycles where owners[c] == nil {
                if stop() { return }
                let possible = known.filter {
                    c.window == $0.window && c.minutes == $0.minutes &&
                    abs(c.deadline - ($0.deadline - $0.length)) <= 120_000
                }
                guard !possible.isEmpty else { continue }
                let overlap = all.contains { other in
                    c.window == other.window && c.minutes == other.minutes &&
                    !c.matches(other) && abs(other.deadline - c.deadline) < c.length - 120_000
                }
                if overlap { conflicts.insert(c); continue }
                for prior in possible { owners[c, default: []].formUnion(owners[prior] ?? anchors[prior] ?? []) }
                changed = true
            }
        }
        for (cycle, scopes) in owners {
            if scopes == [scope] { linked.insert(cycle) }
            else { conflicts.insert(cycle) }
        }
        for (file, members) in files where members.isSubset(of: linked) { linkedFiles.insert(file) }
    }
}
