import AppKit

/// Indices always refer to the same ordered group of physical panels.
/// Empty means a verified all-virtual layout. No observations means unknown.
struct DisplayAnalysis: Codable, Equatable {
    let key: String
    let date: Date
    let count: Int
    let tested: Int
    let verified: [[Int]]
    // Optional so reports from earlier versions still load. Same order as group.
    var beforeTrials: [PanelCapabilities]?

    var best: [Int]? { verified.first }

    // Only settled layouts count. A panel missing from the best combination
    // may still work natively in a different one, even with the same settings.
    func nativeFindings(names: [String], eligible: [Int]) -> [String] {
        guard best != nil, names.count == count else { return [] }
        let plans = Self.plans(eligible: eligible)
        guard plans.count == tested else { return ["Reanalyze to check Native availability."] }
        let requested = Set(plans.joined())
        let native = Set(verified.joined())
        let unavailable = names.indices.filter { requested.contains($0) && !native.contains($0) }
        let skipped = names.indices.filter { !requested.contains($0) }
        var lines: [String] = []
        if !unavailable.isEmpty {
            let displays = unavailable.map { names[$0] }.joined(separator: ", ")
            lines.append("Native unavailable in tested layouts — " + displays)
        }
        if native.count > 1 && !verified.contains(where: { $0.count == native.count }) {
            lines.append("Native only in separate layouts — "
                         + names.indices.filter { native.contains($0) }.map { names[$0] }.joined(separator: ", "))
        }
        if !skipped.isEmpty {
            lines.append("Native not tested (requires 2× at 60 Hz) — " + skipped.map { names[$0] }.joined(separator: ", "))
        }
        return lines
    }

    static func ranked(_ observations: [[Int]], main: Int?) -> [[Int]] {
        Set(observations.map { $0.sorted() }).sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            if let main, a.contains(main) != b.contains(main) { return a.contains(main) }
            return a.lexicographicallyPrecedes(b)
        }
    }

    // Bound the number of disruptive switches, not the number of native
    // displays. Always include all-native, all-virtual and as many individual requests as fit.
    static func plans(eligible: [Int]) -> [[Int]] {
        guard eligible.count > 1 else { return eligible.isEmpty ? [[]] : [eligible, []] }
        var plans = [eligible, []] + eligible.prefix(46).map { [$0] }
        func append(_ prefix: [Int], start: Int, remaining: Int) {
            guard plans.count < 48 else { return }
            if remaining == 0 { plans.append(prefix); return }
            for i in start...(eligible.count - remaining) {
                append(prefix + [eligible[i]], start: i + 1, remaining: remaining - 1)
                if plans.count >= 48 { return }
            }
        }
        for size in 2..<eligible.count { append([], start: 0, remaining: size) }
        return plans
    }

    static func timeout(for count: Int) -> Duration {
        .seconds(max(180, count * 5 + 15))
    }

    private static var folder: URL {
        URL.cachesDirectory.appendingPathComponent("com.amar.forcehidpi-multi/analysis", isDirectory: true)
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.folder.appendingPathComponent(key + ".json"), options: .atomic)
    }

    static func load(key: String, count: Int) -> Self? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(key + ".json")),
              let result = try? JSONDecoder().decode(Self.self, from: data),
              result.key == key, result.count == count,
              result.verified.allSatisfy({ layout in
                  Set(layout).count == layout.count && layout.allSatisfy { (0..<count).contains($0) }
              }) else { return nil }
        return result
    }
}

/// Compare live physical geometry after each trial. Never start another
/// transaction on a changed layout or try to restore a stale display ID.
struct AnalysisBaseline: Equatable {
    struct Screen: Equatable {
        let uuid: String
        let mode: DesktopMode
        let bounds: CGRect
        let active: Bool
        let main: Bool
        let mirror: CGDirectDisplayID
    }
    let screens: [CGDirectDisplayID: Screen]

    // A timing change can move the virtual source and its passive mirror.
    // Leave Arrange, reconnections and simultaneous desktop changes alone.
    func originBeforeRefresh(of source: CGDirectDisplayID, target: CGDirectDisplayID,
                             previous: Self) -> CGPoint? {
        guard screens.keys == previous.screens.keys,
              let old = previous.screens[source], let now = screens[source],
              now.active, !now.main, now.mirror == 0, screens[target]?.mirror == source,
              old.mode.hz != now.mode.hz, old.bounds.origin != now.bounds.origin else { return nil }
        for (id, screen) in screens {
            guard let before = previous.screens[id], before.uuid == screen.uuid,
                  before.active == screen.active, before.main == screen.main, before.mirror == screen.mirror,
                  before.bounds.size == screen.bounds.size, before.mode.size == screen.mode.size,
                  before.mode.pixelsWide == screen.mode.pixelsWide,
                  before.mode.pixelsHigh == screen.mode.pixelsHigh else { return nil }
            if id != source && id != target {
                guard before == screen, !screen.active || !screen.bounds.intersects(old.bounds) else { return nil }
            }
        }
        return old.bounds.origin
    }

    // A trial may change selected screens and add its own virtual sources.
    // Everything else must remain usable and the selected desktops distinct.
    func verifies(_ baseline: Self, selected: Set<CGDirectDisplayID>,
                  sources: [CGDirectDisplayID: CGDirectDisplayID]) -> Bool {
        guard Set(screens.keys).subtracting(sources.keys) == Set(baseline.screens.keys),
              Set(sources.values).isSubset(of: selected), Set(sources.values).count == sources.count else { return false }
        for (id, before) in baseline.screens {
            guard let now = screens[id], now.uuid == before.uuid else { return false }
            if !selected.contains(id) && now != before { return false }
        }
        var frames = baseline.screens.compactMap { id, screen in
            !selected.contains(id) && screen.active ? screen.bounds : nil
        }
        for id in selected {
            let source = sources.first { $0.value == id }?.key ?? id
            guard let screen = screens[source], screen.active, !screen.bounds.isEmpty,
                  !frames.contains(where: { $0.intersects(screen.bounds) }) else { return false }
            frames.append(screen.bounds)
        }
        return !frames.isEmpty
    }

    static func current() -> Self? {
        guard let inventory = NativeHiDPI.Inventory.current() else { return nil }
        var screens: [CGDirectDisplayID: Screen] = [:]
        for id in inventory.online {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let mode = DesktopMode.current(id) else { return nil }
            screens[id] = Screen(uuid: CFUUIDCreateString(nil, uuid) as String, mode: mode,
                                 bounds: CGDisplayBounds(id), active: inventory.active.contains(id),
                                 main: CGMainDisplayID() == id, mirror: CGDisplayMirrorsDisplay(id))
        }
        return Self(screens: screens)
    }
}

@MainActor
final class AnalysisSession {
    let group: [DisplaySelector]
    let key: String
    let main: Int?
    let plans: [[Int]]
    let trial: DisplayManager
    let defaults: DisplayTuning
    let overrides: [DisplaySelector: DisplayTuning]
    var cancelled = false

    init(group: [DisplaySelector], key: String, main: DisplaySelector?,
         defaults: DisplayTuning, overrides: [DisplaySelector: DisplayTuning]) {
        self.group = group
        self.key = key
        self.main = main.flatMap { group.firstIndex(of: $0) }
        self.defaults = defaults
        self.overrides = overrides
        plans = DisplayAnalysis.plans(eligible: group.indices.filter { (overrides[group[$0]] ?? defaults).allowsNative })
        trial = DisplayManager(selectors: group)
    }

    enum Failure: Error { case changed, cancelled, timeout }

    static func settle() async {
        try? await Task.sleep(nanoseconds: 850_000_000)
    }

    func run(progress: (Int, Int) -> Void) async throws -> DisplayAnalysis {
        guard let baseline = AnalysisBaseline.current(), let targets = trial.findTargets(),
              targets.map(\.selector) == group,
              targets.allSatisfy({ CGDisplayIsInMirrorSet($0.displayID) == 0 }) else { throw Failure.changed }
        func unchanged() -> Bool {
            AnalysisBaseline.current() == baseline &&
                DisplayTarget.sameConfiguration(trial.findTargets() ?? [], targets)
        }
        // Sample once on the physical desktops before the first layout changes
        // their available modes. No individual timing or HDR switches are tried.
        let records = PanelAttributes.records(includeTimings: true)
        let readings = targets.map { PanelCapabilities.read($0.identity, size: $0.panelSize, records: records) }
        let selected = Set(targets.map(\.displayID))
        let deadline = ContinuousClock.now.advanced(by: DisplayAnalysis.timeout(for: plans.count))
        let observations = try await Self.sweep(plans, cancelled: { self.cancelled },
            expired: { ContinuousClock.now >= deadline }, unchanged: unchanged, progress: progress,
            probe: { [self] requested in
            trial.nativeChoices = NativeChoices(defaultValue: false)
            for i in requested { trial.nativeChoices[group[i]] = true }
            let success = await trial.activateCaptured(targets, defaults: defaults, overrides: overrides, intent: .analysis)
            // A listed mode or a successful configuration call isn't evidence.
            // Re-read both the direct and mirrored paths after settling.
            if success && !cancelled {
                await Self.settle()
                let routes = trial.routes
                if trial.verifiedAnalysisLayout, routes.map({ $0.target.selector }) == group,
                   let current = AnalysisBaseline.current(),
                   current.verifies(baseline, selected: selected, sources: trial.physicalIDsByVirtualID) {
                    return routes.indices.filter { routes[$0].native }
                }
            }
            return nil
        }, restore: { [self] in
            trial.deactivate()
            await Self.settle()
            // Quartz may retire the last virtual source asynchronously.
            if !unchanged() { await Self.settle() }
        })
        return DisplayAnalysis(key: key, date: Date(), count: group.count, tested: plans.count,
                               verified: DisplayAnalysis.ranked(observations, main: main), beforeTrials: readings)
    }

    // Always tear down a trial before honoring Stop or accepting a result.
    static func sweep(_ plans: [[Int]], cancelled: () -> Bool, expired: () -> Bool,
                      unchanged: () -> Bool, progress: (Int, Int) -> Void,
                      probe: ([Int]) async -> [Int]?, restore: () async -> Void) async throws -> [[Int]] {
        var observations: [[Int]] = []
        for (index, request) in plans.enumerated() {
            if cancelled() { throw Failure.cancelled }
            if expired() { throw Failure.timeout }
            guard unchanged() else { throw Failure.changed }
            progress(index + 1, plans.count)
            let result = await probe(request)
            await restore()
            guard unchanged() else { throw Failure.changed }
            if cancelled() { throw Failure.cancelled }
            if let result { observations.append(result) }
        }
        return observations
    }
}
