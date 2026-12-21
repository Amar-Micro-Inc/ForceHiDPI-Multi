import Foundation

/// An ordered group of physical panels and the settings requested for each.
/// Display IDs and names can change without invalidating an approval.
struct TrialConfiguration: Codable, Equatable {
    static let policyVersion = 2

    struct Panel: Codable, Equatable {
        let selector: String
        let requiresTrial: Bool
        let width: Int
        let height: Int
        let rotation: Double
        let rateClass: Double?
        let native: Bool
        let tuning: DisplayTuning

        init(_ target: DisplayTarget, native: Bool, tuning: DisplayTuning) {
            selector = target.selector.description
            requiresTrial = target.requiresTrial
            width = target.panelSize.width
            height = target.panelSize.height
            rotation = target.snapshot.rotation
            // 59.94 and 60 are the same physical rate class. Unknown stays nil.
            rateClass = target.snapshot.refresh?.rounded()
            self.native = native
            self.tuning = tuning
        }

        var valid: Bool {
            guard let identity = DisplaySelector(selector), identity.unit != nil,
                  identity.description == selector else { return false }
            return width > 0 && height > 0 && rotation.isFinite &&
                (rateClass.map { $0.isFinite && $0 > 0 && $0 == $0.rounded() } ?? true) &&
                DisplayTuning.scales.contains(tuning.scale) && DisplayTuning.rates.contains(tuning.refresh)
        }
    }

    let policy: Int
    let panels: [Panel]

    init?(_ targets: [DisplayTarget], choices: NativeChoices, tuning: (DisplayTarget) -> DisplayTuning) {
        guard !targets.contains(where: \.sharedSelector) else { return nil }
        policy = Self.policyVersion
        var requested: [Panel] = []
        for target in targets {
            let native = choices[target.selector]
            let settings = tuning(target)
            guard target.snapshot.allowsTrial(size: target.panelSize, tuning: settings) else { return nil }
            requested.append(Panel(target, native: native, tuning: settings))
        }
        panels = requested
        guard valid else { return nil }
    }

    private init(policy: Int, panels: [Panel]) {
        self.policy = policy
        self.panels = panels
    }

    func surviving(among candidates: [DisplayTarget]) -> Self? {
        let remaining = panels.filter {
            Self(policy: policy, panels: [$0]).resolve(among: candidates) != nil
        }
        return remaining.isEmpty ? nil : Self(policy: policy, panels: remaining)
    }

    var valid: Bool {
        !panels.isEmpty && panels.allSatisfy(\.valid) && Set(panels.map(\.selector)).count == panels.count
    }

    var isUHDGroup: Bool {
        panels.allSatisfy { !$0.requiresTrial && $0.width == PanelSize.uhd4K.width && $0.height == PanelSize.uhd4K.height }
    }

    /// Resolve against fresh, independently eligible candidates in saved order.
    func resolve(among candidates: [DisplayTarget]) -> [DisplayTarget]? {
        guard valid, policy == Self.policyVersion,
              let live = StartupRouting.resolve(panels.compactMap { DisplaySelector($0.selector) },
                                                among: candidates, allowMissing: false),
              zip(live, panels).allSatisfy({ target, saved in
                  !target.sharedSelector &&
                      target.snapshot.allowsTrial(size: target.panelSize, tuning: saved.tuning) &&
                      Panel(target, native: saved.native, tuning: saved.tuning) == saved
              }) else { return nil }
        return live
    }
}

/// The draft never goes into preferences. Only the current process can Keep it.
struct DisplayTrial {
    let id = UUID()
    let draft: TrialConfiguration
}

/// Membership is independent of location. Only recovery needs the exact
/// ordered group that was active before the trial.
struct TrialState: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let policy: Int
        let panel: TrialConfiguration.Panel

        // Keep the full panel on disk for older builds. Only membership
        // ignores virtual tuning. Keep and recovery compare exact groups.
        func approves(_ candidate: TrialConfiguration.Panel, policy: Int) -> Bool {
            self.policy == policy && panel.selector == candidate.selector &&
                panel.requiresTrial == candidate.requiresTrial && panel.native == candidate.native &&
                panel.width == candidate.width && panel.height == candidate.height &&
                panel.rotation == candidate.rotation && panel.rateClass == candidate.rateClass
        }
    }

    struct Pending: Codable, Equatable {
        let id: UUID
        let previous: TrialConfiguration?
    }

    enum Recovery: Equatable {
        case none, stayInactive, restore(TrialConfiguration), leaveToMacOS
    }

    private(set) var entries: [Entry] = []
    private(set) var pending: Pending?

    init(legacy: DisplaySetup = .pending, previous: TrialConfiguration? = nil, macOSOnly: Bool = false) {
        if legacy == .accepted, !macOSOnly, let previous, previous.isUHDGroup,
           previous.valid, previous.policy == TrialConfiguration.policyVersion {
            remember(previous)
        }
    }

    // Build 23 stored a single approval and an activity flag. Never import
    // its global pause or interpret an unreadable record as a new install.
    private enum Keys: CodingKey { case entries, pending, approved, paused }
    private struct OldPending: Decodable { let id: UUID; let wasActive: Bool }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        if values.contains(.entries) {
            // Builds 24–26 stored separate entries for tuning changes.
            // Validate before merging so a later variant cannot mask corrupt data.
            let saved = try values.decode([Entry].self, forKey: .entries)
            guard saved.allSatisfy({ $0.panel.valid }) else {
                throw DecodingError.dataCorruptedError(forKey: .entries, in: values,
                                                       debugDescription: "Invalid monitor approval")
            }
            for entry in saved { remember(entry) }
            pending = try values.decodeIfPresent(Pending.self, forKey: .pending)
        } else {
            _ = try values.decode(Bool.self, forKey: .paused)
            let old = try values.decodeIfPresent(TrialConfiguration.self, forKey: .approved)
            if let old {
                guard old.valid else {
                    throw DecodingError.dataCorruptedError(forKey: .approved, in: values,
                                                           debugDescription: "Invalid legacy monitor group")
                }
                remember(old)
            }
            if let record = try values.decodeIfPresent(OldPending.self, forKey: .pending) {
                guard !record.wasActive || old != nil else {
                    throw DecodingError.dataCorruptedError(forKey: .pending, in: values,
                                                           debugDescription: "Missing rollback group")
                }
                pending = Pending(id: record.id, previous: record.wasActive ? old : nil)
            }
        }
    }

    var valid: Bool {
        entries.allSatisfy { $0.panel.valid } && (pending?.previous?.valid ?? true)
    }

    private mutating func remember(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.approves(entry.panel, policy: entry.policy) }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
    }

    mutating func remember(_ group: TrialConfiguration) {
        for panel in group.panels { remember(Entry(policy: group.policy, panel: panel)) }
    }

    func accepts(_ group: TrialConfiguration) -> Bool {
        pending == nil && group.valid && group.policy == TrialConfiguration.policyVersion &&
            group.panels.allSatisfy { panel in
                entries.contains { $0.approves(panel, policy: group.policy) }
            }
    }

    /// An accepted legacy installation may seed a saved UHD monitor once.
    /// Never treat a changed timing or an old policy as a first observation.
    func eligible(_ targets: [DisplayTarget], legacy: Set<DisplaySelector>, choices: NativeChoices,
                  tuning: (DisplayTarget) -> DisplayTuning) -> [DisplayTarget] {
        guard pending == nil else { return [] }
        return targets.filter { target in
            guard let group = TrialConfiguration([target], choices: choices, tuning: tuning) else { return false }
            if accepts(group) { return true }
            return group.isUHDGroup && legacy.contains(target.selector) &&
                !entries.contains { $0.panel.selector == target.selector.description }
        }
    }

    func starting(_ trial: DisplayTrial, active: TrialConfiguration?) -> Self? {
        guard pending == nil, trial.draft.valid, trial.draft.policy == TrialConfiguration.policyVersion,
              active.map(accepts) ?? true else { return nil }
        var next = self
        next.pending = Pending(id: trial.id, previous: active)
        return next
    }

    func keeping(_ trial: DisplayTrial, decision: DisplayConfirmation.Decision,
                 verified: TrialConfiguration?) -> Self? {
        guard case .keep = decision, trial.id == pending?.id, verified == trial.draft else { return nil }
        var next = self
        next.remember(trial.draft)
        next.pending = nil
        return next
    }

    func recovery(among candidates: [DisplayTarget]) -> Recovery {
        guard let pending else { return .none }
        guard let previous = pending.previous else { return .stayInactive }
        guard let remaining = previous.surviving(among: candidates) else { return .leaveToMacOS }
        return .restore(remaining)
    }

    func recovered(id: UUID) -> Self? {
        guard pending?.id == id else { return nil }
        var next = self
        next.pending = nil
        return next
    }
}
