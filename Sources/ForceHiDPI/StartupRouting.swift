import AppKit
import CryptoKit
import Foundation
import IOKit

/// Preferences name the desired monitors. A saved group may be partly docked.
/// Never resolve an ambiguous selector or substitute an unrelated display.
enum StartupRouting {
    enum Intent { case automatic, manual, analysis }

    enum Attempt: Equatable {
        case native, existing, virtual

        // "Existing" still retains native desktops already granted by macOS.
        // A true virtual pass must bypass native preparation altogether.
        func nativeTargets(_ eligible: [DisplayTarget]) -> [DisplayTarget] {
            self == .virtual ? [] : eligible
        }

        static func plan(eligible: [DisplayTarget], direct: Set<CGDirectDisplayID>,
                         cached: Set<Int>?, intent: Intent) -> [Self] {
            guard !eligible.isEmpty else { return [.virtual] }
            guard intent != .analysis else { return [.native] }
            let existing = eligible.filter { direct.contains($0.displayID) }.count
            var attempts: [Self] = [.native]
            // Only useful if skipping new requests can produce a distinct mix.
            if existing > 0 && existing < eligible.count { attempts.append(.existing) }
            // A previous fallback saves screen switches at login and wake.
            // Explicit activation always gives eligible Native choices another try.
            if intent == .automatic && cached?.isEmpty == true { attempts.insert(.virtual, at: 0) }
            else { attempts.append(.virtual) }
            return attempts
        }
    }

    // The legacy automatic selection follows the active panel across
    // enumeration changes, then falls back to the first eligible display.
    static func automatic(among candidates: [DisplayTarget], current: DisplayTarget?) -> DisplayTarget? {
        guard let current else { return candidates.first }
        return candidates.first { $0.displayID == current.displayID }
            ?? candidates.first { $0.selector == current.selector }
            ?? candidates.first
    }

    // Some docks publish an online ID before the panel has woken. A running
    // hardware mirror has an inactive physical ID, so keep existing members
    // through sleep and let the loss grace period handle actual removal.
    static func awakeCandidates(_ live: [DisplayTarget], active: Set<CGDirectDisplayID>,
                                ready: (CGDirectDisplayID) -> Bool) -> [DisplayTarget] {
        live.filter { active.contains($0.displayID) || ready($0.displayID) }
    }

    static func resolve(_ selection: [DisplaySelector], among candidates: [DisplayTarget],
                        allowMissing: Bool) -> [DisplayTarget]? {
        var result: [DisplayTarget] = []
        for selector in selection {
            let matches = candidates.filter { selector.matches($0.selector) }
            if allowMissing && matches.isEmpty { continue }
            guard matches.count == 1, let target = matches.first,
                  !result.contains(where: { $0.displayID == target.displayID }) else { return nil }
            result.append(target)
        }
        return result.isEmpty ? nil : result
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func systemValue(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return bytes.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    // Driver properties describe a configuration, not a count of independent pipes.
    // Missing or unfamiliar schemas disable caching, never live mode discovery.
    private static func registry(_ service: String, keys: [String]) -> [String]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(service), &iterator)
                == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var rows: [String] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var row: [String: Any] = [:]
            for key in keys {
                guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString,
                                                                 kCFAllocatorDefault, 0)?.takeRetainedValue()
                else { return nil }
                if key == "ConnectionMapping" {
                    guard let mappings = value as? [[String: Any]], !mappings.isEmpty else { return nil }
                    let fields = ["role", "Address", "ProductID", "PipeIDs", "MaxPipes"]
                    row[key] = mappings.map { record in
                        fields.map { String(describing: record[$0] ?? "") }.joined(separator: "/")
                    }.sorted()
                } else {
                    row[key] = value
                }
            }
            guard JSONSerialization.isValidJSONObject(row),
                  let data = try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            else { return nil }
            rows.append(String(decoding: data, as: UTF8.self))
        }
        return rows.isEmpty ? nil : rows.sorted()
    }

    // Exclude Multi's temporary sources so a report survives reactivation.
    static func analysisKey(panels: [DisplayTarget], connections: [CGDirectDisplayID: String],
                            sources: Set<CGDirectDisplayID>) -> String {
        let hardware = [systemValue("hw.model"), systemValue("kern.osversion")].compactMap { $0 }
        let others = (NativeHiDPI.Inventory.current()?.online ?? []).subtracting(sources)
            .subtracting(panels.map(\.displayID)).map { id in
                "\(id)/\(String(describing: DesktopMode.current(id)))"
            }
        let screens = panels.map { "\($0.selector)/\($0.panelSize.dimensions)/\($0.snapshot.refresh?.rounded() ?? 0)/\(connections[$0.displayID] ?? "")/\(CGDisplayRotation($0.displayID))" }
        return key(hardware: hardware, screens: screens + others, selected: ["analysis-v1"])
    }

    static func profile(targets: [DisplayTarget], choices: NativeChoices, tuning: (DisplayTarget) -> DisplayTuning) -> String? {
        guard let model = systemValue("hw.model"), let chip = systemValue("machdep.cpu.brand_string"),
              let build = systemValue("kern.osversion"),
              let frames = registry("IOMobileFramebufferShim", keys: ["DCPIndex", "IOMFBMaxSrcPixels",
                                                                      "MaxDisplayBandwidthLimitKey"]),
              let connections = registry("AppleDisplayConnectionManager", keys: ["ConnectionMapping"]),
              let inventory = NativeHiDPI.Inventory.current(for: targets) else { return nil }
        var screens: [String] = []
        for id in inventory.online {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let name = CFUUIDCreateString(nil, uuid) as String?,
                  let mode = DesktopMode.current(id) else { return nil }
            screens.append("\(name)/\(mode)/\(CGDisplayRotation(id))/\(id == CGMainDisplayID())/\(inventory.active.contains(id))")
        }
        var selected: [String] = []
        for target in targets {
            guard target.unit != nil else { return nil }
            let t = tuning(target)
            let enabled = choices[target.selector]
            let offered = enabled && t.allowsNative && NativeHiDPI.request(target) != nil
            selected.append("\(target.selector)/\(target.panelSize.dimensions)/\(t.scale)/\(t.refreshKey)/\(t.compositeSDR)/\(enabled)/\(offered)")
        }
        return key(hardware: [model, chip, build] + frames + connections, screens: screens, selected: selected)
    }

    static func key(hardware: [String], screens: [String], selected: [String]) -> String {
        digest((["routes-v2", String(TrialConfiguration.policyVersion)] + hardware + screens.sorted() + selected).joined(separator: "\n"))
    }
}

/// Machine-local hints only. No display handles, mode numbers, HDR or window state.
struct RouteCache {
    private struct Entry: Codable {
        let key: String
        let native: [Int]
        let date: Date
    }

    var url = URL.cachesDirectory
        .appendingPathComponent("com.amar.forcehidpi-multi/routes.json")
    var now = Date()

    private var entries: [Entry] {
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return records.filter { (0..<(7 * 86400)).contains(now.timeIntervalSince($0.date)) }
    }

    func lookup(_ key: String, count: Int) -> Set<Int>? {
        guard let entry = entries.first(where: { $0.key == key }),
              entry.native.allSatisfy({ (0..<count).contains($0) }) else { return nil }
        return Set(entry.native)
    }

    func update(_ key: String, native: [Int]?) {
        var records = entries.filter { $0.key != key }
        if let native { records.insert(Entry(key: key, native: native, date: now), at: 0) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(records.prefix(16))).write(to: url, options: .atomic)
        } catch {
            NSLog("ForceHiDPI-Multi: could not update local routing cache: %@", error.localizedDescription)
        }
    }
}

/// A rebuild can succeed and immediately trigger the same recovery again.
/// Remember destinations across successful activations, including A → B → A.
/// Ignore volatile display IDs, mode changes and enumeration order.
struct DisplayRecovery {
    private var attempted = Set<[DisplaySelector: Int]>()
    private(set) var paused = false
    var needsVerification: Bool { !attempted.isEmpty && !paused }

    mutating func claim(_ targets: [DisplayTarget]) -> Bool {
        let group = Dictionary(targets.map { ($0.selector, 1) }, uniquingKeysWith: +)
        paused = !attempted.insert(group).inserted
        return !paused
    }

    mutating func verifiedStable() {
        if !paused { self = DisplayRecovery() }
    }
}

/// A failing mirror can make a dock briefly disappear. Keep a second
/// limit across topology changes and latch it until a deliberate reset.
struct ActivationFailures {
    private var failed: Set<CGDirectDisplayID>?
    private var recent: [ContinuousClock.Instant] = []
    var paused: Bool { recent.count >= 3 }

    mutating func record(success: Bool, online: Set<CGDirectDisplayID>, automatic: Bool = true,
                         now: ContinuousClock.Instant = .now) {
        if success {
            self = ActivationFailures()
            return
        }
        failed = online
        guard automatic, !paused else { return }
        recent.removeAll { $0.duration(to: now) > .seconds(180) }
        recent.append(now)
    }

    mutating func allows(_ online: Set<CGDirectDisplayID>?) -> Bool {
        guard !paused else { return false }
        // An inventory read failure is not evidence of a disconnect.
        guard let online else { return failed == nil }
        if online != failed { failed = nil }
        return failed == nil
    }
}
