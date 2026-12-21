import Foundation

/// Both the app and the standalone executable use the same explicit domain.
/// Read exactly one scope at a time, without inheriting global or argument defaults.
struct Preferences {
    var domain = "com.amar.forcehidpi-multi"
    var legacyDomain = "com.force-hidpi"

    private static let keys = [
        "preferNative", "tryNativeByDisplay", "allDisplaysManagedByOS", "displaySelection", "preserveWindowPositions", "displayTuning", "displayNames",
        "hdrMode", "scaleFactor", "refreshRate", "brightness", "brightnessPanel", "autoManageWithExternal",
        "perfLogging", "triggerApps", "pauseForGames", "offeredDefaults", "brightnessUp", "brightnessDown"
    ]

    // Injectable storage keeps XCTest out of the signed-in user's defaults.
    // Even a successful domain deletion can leave empty ByHost files behind.
    var readDomain: (String, CFString, [String]) -> [String: Any] = { name, host, keys in
        CFPreferencesCopyMultiple(keys as CFArray, name as CFString,
                                  kCFPreferencesCurrentUser, host) as? [String: Any] ?? [:]
    }
    var writeDomain: (String, CFString, [String: Any]) -> Bool = { name, host, values in
        let app = name as CFString
        CFPreferencesSetMultiple(values as CFDictionary, nil, app, kCFPreferencesCurrentUser, host)
        return CFPreferencesSynchronize(app, kCFPreferencesCurrentUser, host)
    }

    private func read(_ name: String, host: CFString) -> [String: Any] {
        readDomain(name, host, Self.keys)
    }

    // This decision belongs only to this user on this Mac. Keep it outside
    // the migrated settings so another Mac cannot approve this one.
    private static let setupKey = "initialDisplaySetup"
    private static let approvalKey = "userApprovedHardware"

    // Keep the permission offer local and independent of preference migration.
    private static let offerKey = "offeredWindowAccess"

    func claimWindowAccessOffer() -> Bool {
        let host = kCFPreferencesCurrentHost
        guard readDomain(domain, host, [Self.offerKey])[Self.offerKey] as? Bool != true else { return false }
        if !writeDomain(domain, host, [Self.offerKey: true]) {
            NSLog("Could not save the Accessibility offer on this Mac")
        }
        return true
    }

    // Keep observed names local to this Mac, separate from user aliases.
    // Display metadata must never suppress migration of older preferences.
    private static let monitorNamesKey = "lastKnownMonitorNames"

    func monitorNames() -> DisplayNames {
        let key = Self.monitorNamesKey
        return DisplayNames(readDomain(domain, kCFPreferencesCurrentHost, [key])[key] as? [String: String] ?? [:])
    }

    func saveMonitorNames(_ names: DisplayNames) -> Bool {
        writeDomain(domain, kCFPreferencesCurrentHost, [Self.monitorNamesKey: names.values]) && monitorNames() == names
    }

    func displaySetup() -> DisplaySetup {
        let local = readDomain(domain, kCFPreferencesCurrentHost, [Self.setupKey, Self.approvalKey])
        let state = local[Self.setupKey] as? String
        if state == DisplaySetup.reverted.rawValue { return .reverted }
        // Saved monitors and routing preferences never imply user approval.
        guard state == DisplaySetup.accepted.rawValue,
              local[Self.approvalKey] as? Bool == true else { return .pending }
        return .accepted
    }

    func saveDisplaySetup(_ setup: DisplaySetup) -> Bool {
        let host = kCFPreferencesCurrentHost
        let approved = setup == .accepted
        let values: [String: Any] = [Self.setupKey: setup.rawValue, Self.approvalKey: approved]
        guard writeDomain(domain, host, values) else { return false }
        let stored = readDomain(domain, host, [Self.setupKey, Self.approvalKey])
        return stored[Self.setupKey] as? String == setup.rawValue && stored[Self.approvalKey] as? Bool == approved
    }

    func load() -> [String: Any] {
        let local = read(domain, host: kCFPreferencesCurrentHost)
        if !local.isEmpty { return local }
        // Import only app-owned keys. Framework preferences can exist before first launch.
        let previous = read(domain, host: kCFPreferencesAnyHost)
        let initial = previous.isEmpty ? read(legacyDomain, host: kCFPreferencesAnyHost) : previous
        if !initial.isEmpty && !save(initial) {
            NSLog("ForceHiDPI-Multi could not migrate settings. Using the previous settings for this session.")
        }
        return initial
    }

    func save(_ values: [String: Any]) -> Bool {
        guard !values.isEmpty, values.keys.allSatisfy(Self.keys.contains),
              PropertyListSerialization.propertyList(values, isValidFor: .binary) else { return false }
        guard writeDomain(domain, kCFPreferencesCurrentHost, values) else { return false }
        let stored = read(domain, host: kCFPreferencesCurrentHost) as NSDictionary
        return values.allSatisfy { key, value in
            (stored[key] as? NSObject)?.isEqual(value) == true
        }
    }
}

/// Names belong to individual physical panels, never to a model or a temporary display ID.
struct DisplayNames: Equatable {
    private(set) var values: [String: String] = [:]

    init(_ saved: [String: String] = [:]) {
        for (key, name) in saved {
            if let selector = DisplaySelector(key) { self[selector] = name }
        }
    }

    subscript(selector: DisplaySelector) -> String? {
        get { values[selector.description] }
        set {
            guard selector.unit != nil else { return }
            let text = (newValue ?? "").components(separatedBy: .controlCharacters)
                .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            values[selector.description] = text.isEmpty ? nil : String(text.prefix(64))
        }
    }

    func offlineLabel(_ selector: DisplaySelector, aliases: DisplayNames) -> String {
        aliases[selector] ?? self[selector] ?? "Saved display"
    }

    mutating func remember(_ name: String, for selector: DisplaySelector) {
        guard !name.isEmpty, !name.hasPrefix("Display 0x") else { return }
        self[selector] = name
    }

    func label(for target: DisplayTarget) -> String {
        self[target.selector] ?? target.name
    }

    func virtualName(for target: DisplayTarget) -> String {
        self[target.selector] ?? "\(target.name) (HiDPI)"
    }
}

/// An existing installation inherits its old routing choice. Launch flags
/// affect this process only and never overwrite the saved per-panel choices.
struct NativeChoices: Equatable {
    var defaultValue = true
    var values: [String: Bool] = [:]
    var launchOverride: Bool?

    subscript(_ selector: DisplaySelector) -> Bool {
        get { launchOverride ?? values[selector.description] ?? defaultValue }
        set { values[selector.description] = newValue }
    }
}

// Older builds saved 1.0 even without input. Only restore a value explicitly
// chosen for this identifiable panel, never for a different first selection.
struct BrightnessSetting {
    var panel: DisplaySelector?
    var level: Float = 1

    // A relative adjustment requires a known starting point on this panel.
    func stepped(for target: DisplaySelector, by delta: Float) -> Float? {
        guard let current = restored(for: target) else { return nil }
        let next = max(0, min(1, current + delta))
        return next == current ? nil : next
    }

    func restored(for target: DisplaySelector) -> Float? {
        target.unit != nil && target == panel ? level : nil
    }
}

extension Preferences {
    // Keep this outside migrated keys. A single value commits the approval
    // and clears the pending marker together, without touching 4K consent.
    private static let trialKey = "displayTrialState"

    enum TrialError: Error {
        case invalidRecord, staleRecord, writeFailed, recoveryUncertain
    }

    func trialState() throws -> TrialState? {
        let key = Self.trialKey
        guard let value = readDomain(domain, kCFPreferencesCurrentHost, [key])[key] else { return nil }
        guard let data = value as? Data, let state = try? PropertyListDecoder().decode(TrialState.self, from: data),
              state.valid else { throw TrialError.invalidRecord }
        return state
    }

    // The display lock serializes writers. Check the prior record as well
    // so a delayed confirmation cannot commit over a newer transaction.
    func saveTrialState(_ next: TrialState, replacing prior: TrialState?,
                        changes: [String: Any] = [:]) throws {
        let defaults: [String: Any] = ["displaySelection": [String](), "allDisplaysManagedByOS": false,
                                      "displayNames": [String: String](), "tryNativeByDisplay": [String: Bool](),
                                      "displayTuning": [String: [String: Any]]()]
        guard changes.keys.allSatisfy(defaults.keys.contains),
              changes.isEmpty || (next.pending == nil && !next.entries.isEmpty &&
                  (prior?.pending != nil || Set(changes.keys) == ["displayTuning"])),
              PropertyListSerialization.propertyList(changes, isValidFor: .binary) else { throw TrialError.invalidRecord }
        let host = kCFPreferencesCurrentHost
        let previous = changes.isEmpty ? [:] : readDomain(domain, host, Array(changes.keys))
        let rollback = defaults.filter { changes[$0.key] != nil }.merging(previous) { _, saved in saved }
        guard next.valid else { throw TrialError.invalidRecord }
        guard try trialState() == prior else { throw TrialError.staleRecord }
        func store(_ state: TrialState, _ settings: [String: Any]) -> Bool {
            guard let data = try? PropertyListEncoder().encode(state) else { return false }
            var values = settings
            values[Self.trialKey] = data
            guard writeDomain(domain, host, values) else { return false }
            let stored = readDomain(domain, host, Array(values.keys))
            return values.allSatisfy { key, value in (stored[key] as? NSObject)?.isEqual(value) == true }
        }
        if store(next, changes) { return }
        // Synchronization can fail after updating the process cache. Restore
        // the pending record on a failed Keep so recovery remains possible.
        if prior != nil || !changes.isEmpty {
            guard store(prior ?? TrialState(), rollback) else { throw TrialError.recoveryUncertain }
        }
        throw TrialError.writeFailed
    }
}
