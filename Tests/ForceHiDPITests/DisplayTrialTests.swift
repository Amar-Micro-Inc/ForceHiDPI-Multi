import XCTest
@testable import ForceHiDPI

final class DisplayTrialTests: XCTestCase {
    private let keep = DisplayConfirmation.Decision.keep(windowsRestored: false)
    private let wide = PanelSize(width: 5120, height: 2160)
    private let standard = DisplayTuning(scale: 2, refresh: 60, compositeSDR: true)
    private var stored: [String: Any] = [:]
    private var failWrites = 0
    private var discardWrites = false
    private lazy var prefs = Preferences(readDomain: { [unowned self] name, host, keys in
        XCTAssertEqual(name, "com.amar.forcehidpi-multi")
        XCTAssertTrue(CFEqual(host, kCFPreferencesCurrentHost))
        return self.stored.filter { keys.contains($0.key) }
    }, writeDomain: { [unowned self] name, host, values in
        XCTAssertEqual(name, "com.amar.forcehidpi-multi")
        XCTAssertTrue(CFEqual(host, kCFPreferencesCurrentHost))
        if !self.discardWrites { self.stored.merge(values) { _, new in new } }
        // Model a synchronization failure after the in-process cache changed.
        if self.failWrites > 0 { self.failWrites -= 1; return false }
        return true
    })

    private func panel(_ serial: UInt32, id: UInt32? = nil, size: PanelSize = .uhd4K,
                       hz: Double? = 60, rotation: Double = 0, shared: Bool = false) -> DisplayTarget {
        let selector = DisplaySelector(vendorID: 1, productID: 2, unit: .serial(serial))
        let sample = PanelSnapshot.capture(native: [size], preferred: nil, framebuffer: nil,
                                           fallback4K: false, hz: hz, rotation: rotation, mirrored: false)
        return DisplayTarget(identity: PanelIdentity(id: id ?? serial, selector: selector), panelSize: size,
                             snapshot: sample, sharedSelector: shared)
    }

    private func group(_ targets: [DisplayTarget], native: Bool = false,
                       tuning: DisplayTuning? = nil) throws -> TrialConfiguration {
        try XCTUnwrap(TrialConfiguration(targets, choices: NativeChoices(defaultValue: native)) { _ in
            tuning ?? self.standard
        })
    }

    func testOnlyLocalAcceptedUHDMigrates() throws {
        let old = try group([panel(1)])
        let mixed = try group([panel(1), panel(2, size: wide)])
        stored = ["initialDisplaySetup": "accepted", "displaySelection": [panel(1).selector.description]]
        XCTAssertTrue(TrialState(legacy: prefs.displaySetup(), previous: old, macOSOnly: false).entries.isEmpty)
        XCTAssertTrue(prefs.saveDisplaySetup(.accepted))
        let state = TrialState(legacy: prefs.displaySetup(), previous: old, macOSOnly: false)
        XCTAssertTrue(state.accepts(old))
        XCTAssertTrue(TrialState(legacy: .accepted, previous: mixed, macOSOnly: false).entries.isEmpty)
        for state in [TrialState(legacy: .accepted, previous: old, macOSOnly: true),
                      TrialState(legacy: .reverted, previous: old, macOSOnly: false)] {
            XCTAssertTrue(state.entries.isEmpty)
        }
    }

    func testApprovalTracksPhysicalSettingsRegardlessOfOrder() throws {
        let original = try group([panel(1), panel(2)])
        let state = TrialState(legacy: .accepted, previous: original, macOSOnly: false)
        XCTAssertTrue(state.accepts(try group([panel(1, id: 9, hz: 59.94), panel(2)])))
        for changed in [panel(3), panel(1, size: wide), panel(1, hz: nil),
                        panel(1, hz: 120), panel(1, rotation: 90)] {
            XCTAssertFalse(state.accepts(try group([changed, panel(2)])))
        }
        XCTAssertTrue(state.accepts(try group([panel(2), panel(1)])))
        XCTAssertFalse(state.accepts(try group([panel(1), panel(2)], native: true)))
        for tuning in [DisplayTuning(scale: 3, refresh: 60, compositeSDR: true),
                       DisplayTuning(scale: 2, refresh: 120, compositeSDR: true),
                       DisplayTuning(scale: 2, refresh: 60, compositeSDR: false)] {
            XCTAssertTrue(state.accepts(try group([panel(1), panel(2)], tuning: tuning)))
        }
        for targets in [[], [panel(1, shared: true)], [panel(1), panel(1, id: 2)]] {
            XCTAssertNil(TrialConfiguration(targets, choices: NativeChoices()) { _ in self.standard })
        }
    }

    func testInterruptedTrialRestoresInOrderAndRejectsStaleKeep() throws {
        let old = try group([panel(2), panel(1)])
        let trial = DisplayTrial(draft: try group([panel(3, size: wide)]))
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        XCTAssertNil(state.starting(trial, active: trial.draft))
        let pending = try XCTUnwrap(state.starting(trial, active: old))
        try prefs.saveTrialState(pending, replacing: nil)
        let restored = try XCTUnwrap(prefs.trialState())
        XCTAssertFalse(restored.accepts(trial.draft))
        XCTAssertNil(restored.starting(trial, active: nil))
        XCTAssertNil(restored.keeping(DisplayTrial(draft: trial.draft), decision: keep, verified: trial.draft))
        XCTAssertNil(restored.keeping(trial, decision: keep, verified: old))
        XCTAssertNil(restored.keeping(trial, decision: keep, verified: nil))
        let connected = [panel(1, id: 5), panel(2, id: 9)]
        XCTAssertEqual(restored.recovery(among: connected), .restore(old))
        XCTAssertEqual(old.resolve(among: connected)?.map(\.displayID), [9, 5])
        let recovered = try XCTUnwrap(restored.recovered(id: trial.id))
        XCTAssertEqual(recovered, state)
        XCTAssertNil(recovered.keeping(trial, decision: keep, verified: trial.draft))
    }

    func testMissingAmbiguousOrChangedPanelCannotEraseApprovals() throws {
        let old = try group([panel(1)])
        let trial = DisplayTrial(draft: try group([panel(2, size: wide)]))
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        let pending = try XCTUnwrap(state.starting(trial, active: old))
        for live in [[], [panel(1), panel(1, id: 9)], [panel(1, shared: true)],
                     [panel(1, hz: 144)], [panel(1, size: wide)]] {
            XCTAssertEqual(pending.recovery(among: live), .leaveToMacOS)
        }
        XCTAssertNil(pending.recovered(id: UUID()))
        let failed = try XCTUnwrap(pending.recovered(id: trial.id))
        XCTAssertTrue(failed.accepts(old))
        XCTAssertFalse(failed.accepts(trial.draft))
        XCTAssertNil(failed.pending)
    }

    func testTimeoutAndRevertPreserveInactiveSession() throws {
        let old = try group([panel(1)])
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        let trial = DisplayTrial(draft: try group([panel(2, size: wide)]))
        let pending = try XCTUnwrap(state.starting(trial, active: nil))
        let timer = DisplayConfirmation()
        for keep in [true, false] {
            let decision = DisplayConfirmation.review(restoreWindows: { true }, ask: {
                timer.accepts(keep: keep, ready: true, at: keep ? timer.deadline : .now)
            })
            XCTAssertNil(pending.keeping(trial, decision: decision, verified: trial.draft))
            XCTAssertEqual(pending.recovery(among: [panel(1)]), .stayInactive)
            let next = try XCTUnwrap(pending.recovered(id: trial.id))
            XCTAssertTrue(next.accepts(old))
            XCTAssertFalse(next.accepts(trial.draft))
        }
    }

    func testVerifiedKeepSurvivesRestartWithoutChangingLegacyConsent() throws {
        for consent in [DisplaySetup.pending, .reverted, .accepted] {
            stored = [:]
            XCTAssertTrue(prefs.saveDisplaySetup(consent))
            let trial = DisplayTrial(draft: try group([panel(2, size: wide)]))
            let state = TrialState(legacy: consent, previous: try group([panel(1)]), macOSOnly: false)
            let pending = try XCTUnwrap(state.starting(trial, active: nil))
            try prefs.saveTrialState(pending, replacing: nil)
            let kept = try XCTUnwrap(pending.keeping(trial, decision: keep, verified: trial.draft))
            try prefs.saveTrialState(kept, replacing: pending)
            let loaded = try XCTUnwrap(prefs.trialState())
            XCTAssertEqual(loaded.recovery(among: []), .none)
            XCTAssertTrue(loaded.accepts(trial.draft))
            XCTAssertEqual(prefs.displaySetup(), consent)
            XCTAssertThrowsError(try prefs.saveTrialState(pending, replacing: pending))
            XCTAssertEqual(try prefs.trialState(), kept)
        }
    }

    func testFailedBeginAndKeepRetainRecovery() throws {
        let old = try group([panel(1)])
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        let trial = DisplayTrial(draft: try group([panel(2, size: wide)]))
        let pending = try XCTUnwrap(state.starting(trial, active: old))
        discardWrites = true
        XCTAssertThrowsError(try prefs.saveTrialState(pending, replacing: nil))
        XCTAssertNil(try prefs.trialState())
        discardWrites = false
        try prefs.saveTrialState(pending, replacing: nil)
        let kept = try XCTUnwrap(pending.keeping(trial, decision: keep, verified: trial.draft))
        failWrites = 1
        XCTAssertThrowsError(try prefs.saveTrialState(kept, replacing: pending))
        XCTAssertEqual(try prefs.trialState(), pending)
        XCTAssertEqual(try prefs.trialState()?.recovery(among: [panel(1)]), .restore(old))
        failWrites = 2
        XCTAssertThrowsError(try prefs.saveTrialState(kept, replacing: pending)) {
            XCTAssertEqual($0 as? Preferences.TrialError, .recoveryUncertain)
        }
    }

    func testKeepCommitsTheSelectionWithApprovalAndRollsBackBothOnFailure() throws {
        let old = try group([panel(1)])
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        let trial = DisplayTrial(draft: try group([panel(2, size: wide)]))
        let pending = try XCTUnwrap(state.starting(trial, active: old))
        let kept = try XCTUnwrap(pending.keeping(trial, decision: keep, verified: trial.draft))
        let changes = ["displaySelection": trial.draft.panels.map(\.selector)]
        stored["displaySelection"] = old.panels.map(\.selector)
        try prefs.saveTrialState(pending, replacing: nil)
        XCTAssertThrowsError(try prefs.saveTrialState(kept, replacing: pending, changes: ["userApprovedHardware": true]))
        failWrites = 1
        XCTAssertThrowsError(try prefs.saveTrialState(kept, replacing: pending, changes: changes))
        XCTAssertEqual(try prefs.trialState(), pending)
        XCTAssertEqual(stored["displaySelection"] as? [String], old.panels.map(\.selector))
        try prefs.saveTrialState(kept, replacing: pending, changes: changes)
        XCTAssertEqual(try prefs.trialState(), kept)
        XCTAssertEqual(stored["displaySelection"] as? [String], changes["displaySelection"])
    }

    func testPolicyChangeRequiresNewApproval() throws {
        let old = try group([panel(1)])
        let state = TrialState(legacy: .accepted, previous: old, macOSOnly: false)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json["policy"] = TrialConfiguration.policyVersion + 1
        let other = try JSONDecoder().decode(TrialConfiguration.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(state.accepts(other))
        XCTAssertNil(other.resolve(among: [panel(1)]))
        XCTAssertNil(state.starting(DisplayTrial(draft: other), active: old))
    }

    func testRuntimeSizesAllowExplicitChoicesOnly() throws {
        for (w, h) in [(1920, 1080), (2560, 1440), (3440, 1440), (3840, 1080), (3840, 1600), (5120, 2160), (5120, 2880), (6016, 3384), (2736, 1824)] {
            let size = PanelSize(width: w, height: h)
            let sample = panel(2, size: size, hz: 59.94)
            let row = PanelObservation(identity: sample.identity, snapshot: sample.snapshot,
                                       mirrored: false, ambiguous: false)
            XCTAssertNil(row.automaticTarget)
            XCTAssertNil(row.target)
            let target = try XCTUnwrap(row.selectableTarget)
            XCTAssertEqual(target.snapshot.trialSizes, [size])
            XCTAssertNil(target.snapshot.policy.targetSize)
            let mixed = try group([panel(1), target])
            XCTAssertNotNil(mixed.resolve(among: [target, panel(1)]))
            XCTAssertEqual(standard.mode(for: target).pixelsWide, w * 2)
            XCTAssertEqual(standard.mode(for: target).pixelsHigh, h * 2)
            XCTAssertNoThrow(try group([target], native: true))
            for alternate in [DisplayTuning(scale: 3, refresh: 60, compositeSDR: true),
                          DisplayTuning(scale: 2, refresh: 120, compositeSDR: true)] {
                XCTAssertTrue(target.snapshot.allowsTrial(size: size, tuning: alternate))
            }
        }
        for target in [panel(1, size: wide, hz: nil), panel(1, size: wide, hz: 144),
                       panel(1, size: wide, rotation: 90), panel(1, size: PanelSize(width: 7680, height: 4320))] {
            let size = target.snapshot.rotation == 90 ? PanelSize(width: 2160, height: 5120) : target.panelSize
            XCTAssertEqual(target.snapshot.trialSizes, [size])
            XCTAssertNil(target.snapshot.policy.targetSize)
        }
    }

    func testSupplementalUHDOnlyIsManualEvenAtLegacyDimensions() throws {
        let sample = PanelSnapshot.capture(native: [], preferred: .uhd4K, framebuffer: nil, fallback4K: false,
                                           hz: 60, rotation: 0, mirrored: false)
        let row = PanelObservation(identity: panel(2).identity, snapshot: sample, mirrored: false, ambiguous: false)
        XCTAssertNil(row.automaticTarget)
        let manual = try XCTUnwrap(row.selectableTarget)
        XCTAssertTrue(manual.requiresTrial)
        XCTAssertFalse(try group([manual]).isUHDGroup)
        XCTAssertFalse(manual.canRebind(from: panel(2)))
    }

    func testEstimatedResolutionRequiresManualSelection() throws {
        let guess = PanelSize(width: 3008, height: 1692)
        let sample = PanelSnapshot.capture(native: [], preferred: nil, framebuffer: nil, fallback4K: false,
                                           hz: nil, rotation: 0, mirrored: false, estimate: guess)
        let row = PanelObservation(identity: panel(2).identity, snapshot: sample, mirrored: false, ambiguous: false)
        XCTAssertEqual(sample.evidence, .estimate(guess))
        let manager = DisplayManager(selectors: [])
        XCTAssertNil(manager.findTargets(in: [row]))
        manager.selectors = [row.identity.selector]
        XCTAssertEqual(manager.findTargets(in: [row])?.first?.panelSize, guess)
        XCTAssertTrue(PanelObservation.report([row]).contains("estimated"))
    }

    func testDescriptorBoundsDoNotImposeAGPUCeiling() {
        let scale = DisplayTuning(scale: 4, refresh: 60, compositeSDR: false)
        XCTAssertTrue(scale.canRepresent(.uhd4K))
        XCTAssertTrue(scale.canRepresent(PanelSize(width: 7680, height: 4320)))
        XCTAssertFalse(scale.canRepresent(PanelSize(width: Int.max, height: 2160)))
        XCTAssertFalse(scale.canRepresent(PanelSize(width: 1, height: Int(UInt32.max))))
        XCTAssertFalse(scale.canRepresent(PanelSize(width: 0, height: 2160)))
    }

    func testTrialRequiresIndependentDesktopsAndPreservesOtherScreens() {
        func screen(_ id: Int, _ x: Int, active: Bool = true) -> AnalysisBaseline.Screen {
            let mode = DesktopMode(width: 1920, height: 1080, pixelsWide: 3840, pixelsHigh: 2160, hz: 60)
            return .init(uuid: String(id), mode: mode, bounds: CGRect(x: x, y: 0, width: 1920, height: 1080),
                         active: active, main: id == 1, mirror: 0)
        }
        let initial = AnalysisBaseline(screens: [1: screen(1, 0), 2: screen(2, 1920), 3: screen(3, -1920)])
        var live = initial.screens
        live[2] = screen(2, 1920, active: false)
        live[4] = screen(4, 1920)
        func valid() -> Bool {
            AnalysisBaseline(screens: live).verifies(initial, selected: [1, 2], sources: [4: 2])
        }
        XCTAssertTrue(valid())
        live[4] = screen(4, 100)
        XCTAssertFalse(valid())
        live[4] = screen(4, 1920, active: false)
        XCTAssertFalse(valid())
        live[4] = screen(4, 1920)
        live[3] = screen(3, -1920, active: false)
        XCTAssertFalse(valid())
        live[3] = nil
        XCTAssertFalse(valid())
    }

    func testSmallerEDIDDoesNotVetoWideDriverOrFramebufferTiming() {
        let smaller = PanelSize(width: 1920, height: 1080)
        for native in [[wide], []] {
            let sample = PanelSnapshot.capture(native: native, preferred: smaller, framebuffer: wide,
                                               fallback4K: false, hz: 60, rotation: 0, mirrored: false)
            XCTAssertEqual(sample.trialSizes, [wide])
            XCTAssertEqual(sample.evidence, .conflict([smaller, wide]))
        }
        let mirror = PanelSnapshot.capture(native: [wide], preferred: smaller, framebuffer: wide,
                                           fallback4K: false, hz: 60, rotation: 0, mirrored: true)
        XCTAssertTrue(mirror.trialSizes.isEmpty)
    }

    func testMaineMiniEitherMonitorCanWakeFirstAndJoinAfterRoaming() throws {
        let qhd = PanelSize(width: 2560, height: 1440)
        let maine = [panel(1, size: qhd), panel(2)]
        let office = [panel(3), panel(4)]
        let selection = (maine + office).map(\.selector)
        var choices = NativeChoices(defaultValue: false)
        choices[maine[1].selector] = true
        var state = TrialState()
        for dock in [maine, office] {
            let draft = try XCTUnwrap(TrialConfiguration(dock, choices: choices) { _ in self.standard })
            let trial = DisplayTrial(draft: draft)
            let pending = try XCTUnwrap(state.starting(trial, active: nil))
            state = try XCTUnwrap(pending.keeping(trial, decision: keep, verified: draft))
        }
        try prefs.saveTrialState(state, replacing: nil)
        let loaded = try XCTUnwrap(prefs.trialState())
        func active(_ connected: [DisplayTarget]) -> [UInt32] {
            let selected = StartupRouting.resolve(selection, among: connected, allowMissing: true) ?? []
            return loaded.eligible(selected, legacy: [], choices: choices) { _ in self.standard }.map(\.displayID)
        }
        XCTAssertEqual(active([]), [])
        XCTAssertEqual(active([maine[0]]), [1])
        XCTAssertEqual(active(maine.reversed()), [1, 2])
        XCTAssertEqual(active([maine[1]]), [2])
        XCTAssertEqual(active(office), [3, 4])
        XCTAssertEqual(active([panel(5)] + maine), [1, 2])
        XCTAssertEqual(active([panel(1, id: 11, size: qhd), panel(2, id: 12)]), [11, 12])
        XCTAssertEqual(active([panel(1, size: qhd, hz: 144), maine[1]]), [2])
        XCTAssertEqual(active([panel(1, size: qhd, rotation: 90), maine[1]]), [2])
        XCTAssertEqual(active([panel(1), maine[1]]), [2])
    }

    func testBuild23MigrationKeepsEveryMemberAndRecoveryOrder() throws {
        struct Old: Encodable {
            struct Pending: Encodable { let id: UUID; let wasActive: Bool }
            let approved: TrialConfiguration
            let pending: Pending?
            let paused = true
        }
        let previous = try group([panel(2), panel(1, size: wide)])
        let id = UUID()
        let old = Old(approved: previous, pending: .init(id: id, wasActive: true))
        stored["displayTrialState"] = try PropertyListEncoder().encode(old)
        let pending = try XCTUnwrap(prefs.trialState())
        XCTAssertEqual(pending.pending?.previous, previous)
        XCTAssertEqual(pending.recovery(among: [panel(2)]), .restore(try group([panel(2)])))
        let state = try XCTUnwrap(pending.recovered(id: id))
        try prefs.saveTrialState(state, replacing: pending)
        XCTAssertEqual(try prefs.trialState(), state)
        XCTAssertTrue(state.accepts(try group([panel(1, size: wide)])))
        XCTAssertTrue(state.accepts(try group([panel(2)])))
    }

    func testTuningOnEitherMainePanelPreservesOtherLocationsWithoutAddingVariants() throws {
        let maine = [panel(1, size: PanelSize(width: 2560, height: 1440)), panel(2)]
        let office = try group([panel(3)])
        var state = TrialState()
        state.remember(office)
        state.remember(try group(maine))
        try prefs.saveTrialState(state, replacing: nil)
        let changed = DisplayTuning(scale: 2.5, refresh: 120, compositeSDR: true)
        for target in maine {
            let original = state
            let single = try group([target], tuning: changed)
            state.remember(single)
            state.remember(single)
            try prefs.saveTrialState(state, replacing: original,
                                     changes: ["displayTuning": [target.selector.description: changed.plist]])
            XCTAssertTrue(state.accepts(single))
            XCTAssertTrue(state.accepts(office))
            XCTAssertTrue(state.accepts(try group(maine)))
        }
        XCTAssertEqual(state.entries.count, 3)
        XCTAssertTrue(state.accepts(try group(maine, tuning: changed)))
    }

    func testInactiveDefaultChangePreservesEligibilityAtBothDocks() throws {
        let maine = [panel(1, size: PanelSize(width: 2560, height: 1440)), panel(2)]
        let office = [panel(3)]
        var state = TrialState()
        state.remember(try group(maine))
        state.remember(try group(office))
        try prefs.saveTrialState(state, replacing: nil)
        let saved = try XCTUnwrap(prefs.trialState())
        let changed = DisplayTuning(scale: 2.5, refresh: 120, compositeSDR: false)
        let choices = NativeChoices(defaultValue: false)
        for dock in [maine, office] {
            let eligible = saved.eligible(dock, legacy: [], choices: choices) { _ in changed }
            XCTAssertEqual(eligible.map(\.displayID), dock.map(\.displayID))
        }
        let invalid = DisplayTuning(scale: 99, refresh: 60, compositeSDR: true)
        XCTAssertTrue(saved.eligible(office, legacy: [], choices: choices) { _ in invalid }.isEmpty)
    }

    func testTuningStillMattersForKeepAndRecovery() throws {
        let target = panel(1)
        let old = try group([target])
        let changed = try group([target], tuning: DisplayTuning(scale: 2.5, refresh: 60, compositeSDR: false))
        var state = TrialState()
        state.remember(old)
        let trial = DisplayTrial(draft: old)
        let pending = try XCTUnwrap(state.starting(trial, active: changed))
        XCTAssertNil(pending.keeping(trial, decision: keep, verified: changed))
        XCTAssertEqual(pending.recovery(among: [target]), .restore(changed))
        XCTAssertNotNil(pending.keeping(trial, decision: keep, verified: old))
    }

    func testBuild26TuningVariantsMergeWithoutLosingRouteOrTimingChoices() throws {
        let changed = DisplayTuning(scale: 2.5, refresh: 60, compositeSDR: false)
        let groups = try [group([panel(1)]), group([panel(1)], tuning: changed),
                          group([panel(1)], native: true), group([panel(1, hz: 120)])]
        let entries = groups.map { TrialState.Entry(policy: $0.policy, panel: $0.panels[0]) }
        stored["displayTrialState"] = try PropertyListEncoder().encode(["entries": entries])
        let loaded = try XCTUnwrap(prefs.trialState())
        XCTAssertEqual(loaded.entries.count, 3)
        XCTAssertEqual(loaded.entries.first?.panel.tuning, changed)
        for group in groups { XCTAssertTrue(loaded.accepts(group)) }
        try prefs.saveTrialState(loaded, replacing: loaded)
        XCTAssertEqual(try prefs.trialState(), loaded)
    }

    func testLegacySeedRequiresSavedSelectorAndNeverOverridesChangedTiming() throws {
        var state = TrialState()
        let legacy: Set<DisplaySelector> = [panel(1).selector, panel(2).selector]
        let choices = NativeChoices(defaultValue: false)
        let live = [panel(1), panel(3), panel(2, size: wide)]
        let initial = state.eligible(live, legacy: legacy, choices: choices) { _ in self.standard }
        XCTAssertEqual(initial.map(\.displayID), [1])
        state.remember(try group(initial))
        let next = state.eligible([panel(1, hz: 120), panel(2)], legacy: legacy, choices: choices) { _ in self.standard }
        XCTAssertEqual(next.map(\.displayID), [2])
    }

    func testMaineOnlineSleepingMonitorJoinsWhenReadyWithoutDroppingOwnedMirror() {
        let both = [panel(1, size: PanelSize(width: 2560, height: 1440)), panel(2)]
        let initial = StartupRouting.awakeCandidates(both, active: []) { $0 == 1 }
        XCTAssertEqual(initial.map(\.displayID), [1])
        let joined = StartupRouting.awakeCandidates(both, active: [1]) { $0 == 2 }
        XCTAssertEqual(joined.map(\.displayID), [1, 2])
        XCTAssertTrue(StartupRouting.awakeCandidates(both, active: []) { _ in false }.isEmpty)
    }

    func testDockGraceIgnoresIDChurnButHoldsChangedPhysicalReadings() {
        let old = panel(1, size: wide)
        XCTAssertTrue(panel(1, id: 9, size: wide, hz: 59.94).matchesKeptTiming(old))
        XCTAssertFalse(panel(1, size: wide, hz: nil).matchesKeptTiming(old))
        XCTAssertFalse(panel(1, size: wide, hz: 120).matchesKeptTiming(old))
        XCTAssertFalse(panel(1, size: wide, rotation: 180).matchesKeptTiming(old))
        XCTAssertFalse(panel(1).matchesKeptTiming(old))
    }

    func testFailureToSaveTuningRestoresBothSettingsAndPriorApproval() throws {
        let panel = panel(1, size: wide)
        var state = TrialState()
        state.remember(try group([panel]))
        try prefs.saveTrialState(state, replacing: nil)
        let key = panel.selector.description
        stored["displayTuning"] = [key: standard.plist]
        let next = DisplayTuning(scale: 2.5, refresh: 120, compositeSDR: true)
        var changed = state
        changed.remember(try group([panel], tuning: next))
        failWrites = 1
        XCTAssertThrowsError(try prefs.saveTrialState(changed, replacing: state,
                                                      changes: ["displayTuning": [key: next.plist]]))
        XCTAssertEqual(try prefs.trialState(), state)
        let values = try XCTUnwrap(stored["displayTuning"] as? [String: [String: Any]])
        XCTAssertEqual(DisplayTuning(plist: try XCTUnwrap(values[key])), standard)
    }

    func testRevertingOneProposalPreservesActiveAndOfflineApprovals() throws {
        let current = try group([panel(1)])
        let elsewhere = try group([panel(3, size: wide)])
        var state = TrialState()
        state.remember(current)
        state.remember(elsewhere)
        let trial = DisplayTrial(draft: try group([panel(1), panel(2, size: wide)]))
        let pending = try XCTUnwrap(state.starting(trial, active: current))
        XCTAssertNil(pending.keeping(trial, decision: .revert, verified: trial.draft))
        let reverted = try XCTUnwrap(pending.recovered(id: trial.id))
        XCTAssertTrue(reverted.accepts(current))
        XCTAssertTrue(reverted.accepts(elsewhere))
        XCTAssertFalse(reverted.accepts(trial.draft))
    }

    func testCorruptRecordCannotBeMistakenForFirstLaunch() throws {
        stored["displayTrialState"] = Data([0, 1])
        XCTAssertThrowsError(try prefs.trialState())
    }
}
