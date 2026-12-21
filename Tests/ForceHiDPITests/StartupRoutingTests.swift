import XCTest
@testable import ForceHiDPI

final class StartupRoutingTests: XCTestCase {
    private func panel(_ id: UInt32) -> DisplayTarget {
        DisplayTarget(displayID: id, panelSize: .uhd4K, vendorID: 1, productID: 2,
                      refreshRate: 60, unit: .serial(id))
    }

    func testSuccessfulActivationDoesNotRearmRepeatedHDRRebuilds() {
        var recovery = DisplayRecovery()
        var failures = ActivationFailures()
        let studio = [panel(1), panel(4), panel(5)]
        XCTAssertTrue(recovery.claim(studio))
        XCTAssertTrue(recovery.needsVerification)
        for virtual in stride(from: UInt32(12), through: 22, by: 2) {
            failures.record(success: true, online: [1, 4, 5, virtual, virtual + 1])
            XCTAssertFalse(failures.paused)
            XCTAssertFalse(recovery.claim(studio.reversed()))
            XCTAssertTrue(recovery.paused)
            recovery.verifiedStable() // stale callback must not retry a paused layout
        }
        XCTAssertFalse(recovery.needsVerification)
        recovery = DisplayRecovery() // manual Activate
        XCTAssertTrue(recovery.claim(studio))
    }

    func testRecoveryAllowsRealDisconnectAndLimitsAlternatingGroups() {
        var recovery = DisplayRecovery()
        let pair = [panel(1), panel(4)]
        let all = pair + [panel(5)]
        XCTAssertTrue(recovery.claim(all))
        XCTAssertFalse(recovery.claim(all))
        XCTAssertTrue(recovery.claim(pair))
        XCTAssertFalse(recovery.paused)
        XCTAssertFalse(recovery.claim(all))
        XCTAssertFalse(recovery.claim(pair))
    }

    func testRecoveryUsesPhysicalIdentityUntilVerifiedStable() {
        var recovery = DisplayRecovery()
        let moved = DisplayTarget(displayID: 99, panelSize: .uhd4K, vendorID: 1, productID: 2,
                                  refreshRate: 59.94, unit: .serial(4))
        XCTAssertTrue(recovery.claim([panel(4)]))
        recovery.verifiedStable()
        XCTAssertTrue(recovery.claim([panel(4)]))
        XCTAssertFalse(recovery.claim([moved]))
        XCTAssertTrue(recovery.claim([panel(99)]))
    }

    func testVirtualRetryDropsEvenAnAlreadyNativePanel() {
        let eligible = [panel(1)] // Second display is set to Virtual.
        let plan = StartupRouting.Attempt.plan(eligible: eligible, direct: [1], cached: nil, intent: .automatic)
        XCTAssertEqual(plan, [.native, .virtual])
        XCTAssertEqual(plan.map { $0.nativeTargets(eligible).map(\.displayID) }, [[1], []])
    }

    func testExistingNativePassOnlyWhenItCanProduceAnotherMix() {
        let both = [panel(1), panel(2)]
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: both, direct: [1], cached: [0], intent: .automatic),
                       [.native, .existing, .virtual])
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: both, direct: [], cached: nil, intent: .automatic),
                       [.native, .virtual])
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: [], direct: [1], cached: nil, intent: .automatic),
                       [.virtual])
    }

    func testCachedAllVirtualGoesFirstButCanRecover() {
        let eligible = [panel(1), panel(2)]
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: eligible, direct: [1], cached: [], intent: .automatic),
                       [.virtual, .native, .existing])
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: eligible, direct: [1], cached: [], intent: .analysis),
                       [.native])
    }

    func testManualActivationRetriesNativeImmediatelyAfterCachedVirtualSuccess() {
        let eligible = [panel(1), panel(2)]
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: eligible, direct: [1], cached: [], intent: .manual),
                       [.native, .existing, .virtual])
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: [panel(1)], direct: [1], cached: [], intent: .manual),
                       [.native, .virtual])
        XCTAssertEqual(StartupRouting.Attempt.plan(eligible: [], direct: [1], cached: [], intent: .manual),
                       [.virtual])
    }

    func testRetryWaitsForTeardownAndPreviouslyActiveDisplays() {
        typealias Inventory = NativeHiDPI.Inventory
        let original = Inventory(online: [1, 2], active: [1, 2], direct: [1])
        XCTAssertFalse(Inventory(online: [1, 2, 3], active: [1, 2, 3], direct: [1]).preserves(original))
        XCTAssertFalse(Inventory(online: [1, 2], active: [1], direct: [1]).preserves(original))
        XCTAssertFalse(Inventory(online: [1, 2], active: [1, 2], direct: []).preserves(original))
        XCTAssertTrue(original.preserves(original))
    }

    func testAutomaticSelectionFollowsTheCurrentPanel() {
        let current = panel(2)
        let reconnected = DisplayTarget(displayID: 12, panelSize: .uhd4K, vendorID: 1, productID: 2,
                                        refreshRate: 60, unit: .serial(2))
        XCTAssertNil(StartupRouting.automatic(among: [], current: current))
        XCTAssertEqual(StartupRouting.automatic(among: [panel(1), current], current: nil)?.displayID, 1)
        XCTAssertEqual(StartupRouting.automatic(among: [panel(1), current], current: current)?.displayID, 2)
        XCTAssertEqual(StartupRouting.automatic(among: [panel(1), reconnected], current: current)?.displayID, 12)
        XCTAssertEqual(StartupRouting.automatic(among: [panel(1)], current: current)?.displayID, 1)
    }

    func testSavedGroupCanStartPartiallyAndRejoinInSelectionOrder() {
        let selection = [panel(2).selector, panel(1).selector]
        let partial = StartupRouting.resolve(selection, among: [panel(1)], allowMissing: true)
        XCTAssertEqual(partial?.map(\.displayID), [1])
        let full = StartupRouting.resolve(selection, among: [panel(1), panel(2)], allowMissing: true)
        XCTAssertEqual(full?.map(\.displayID), [2, 1])
        XCTAssertNil(StartupRouting.resolve(selection, among: [panel(1)], allowMissing: false))
        XCTAssertNil(StartupRouting.resolve(selection, among: [panel(3)], allowMissing: true))
    }

    func testNeverGuessOrRepeatAMonitor() {
        let any = DisplaySelector(vendorID: 1, productID: 2)
        XCTAssertNil(StartupRouting.resolve([any], among: [panel(1), panel(2)], allowMissing: true))
        XCTAssertNil(StartupRouting.resolve([any, panel(1).selector], among: [panel(1)], allowMissing: true))
    }

    func testKeyIgnoresEnumerationOrderButRespectsHardwareAndPreferences() {
        func key(_ hardware: String, _ screens: [String], _ selection: [String]) -> String {
            StartupRouting.key(hardware: [hardware], screens: screens, selected: selection)
        }
        let base = key("mini", ["a", "b"], ["a", "b"])
        XCTAssertEqual(base, key("mini", ["b", "a"], ["a", "b"]))
        XCTAssertFalse(base == key("studio", ["a", "b"], ["a", "b"]))
        XCTAssertFalse(base == key("mini", ["a"], ["a", "b"]))
        XCTAssertFalse(base == key("mini", ["a", "b"], ["b", "a"]))
        XCTAssertFalse(base == key("mini", ["a", "b"], ["a", "b120"]))
    }

    func testCacheRoundTripExpiryAndInvalidation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("routes.json")
        var cache = RouteCache(url: file, now: Date(timeIntervalSince1970: 1000))
        XCTAssertNil(cache.lookup("a", count: 2))
        cache.update("a", native: [1])
        cache.update("b", native: [])
        XCTAssertEqual(cache.lookup("a", count: 2), [1])
        XCTAssertNil(cache.lookup("a", count: 1))
        XCTAssertEqual(cache.lookup("b", count: 2), [])
        cache.update("a", native: nil)
        XCTAssertNil(cache.lookup("a", count: 2))
        XCTAssertEqual(cache.lookup("b", count: 2), [])
        cache.now.addTimeInterval(7 * 86400)
        XCTAssertNil(cache.lookup("b", count: 2))
        try Data("broken".utf8).write(to: file)
        XCTAssertNil(cache.lookup("a", count: 2))
    }
}
