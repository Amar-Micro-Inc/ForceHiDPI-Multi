import XCTest
@testable import ForceHiDPI

final class NativeHiDPITests: XCTestCase {
    func testRetiringVirtualSourceDoesNotLookLikeFreedNativeCapacity() {
        func other(_ online: Set<UInt32>) -> Set<UInt32> {
            let inventory = NativeHiDPI.Inventory(online: online, active: online, direct: [1])
            return inventory.otherDisplays(excluding: [1, 4, 5]) { id in
                id >= 10 ? VirtualDisplayIdentity.vendorID : 1
            }
        }
        let before = other([1, 4, 5, 6, 11])
        let overlap = other([1, 4, 5, 6, 11, 12, 13])
        let settled = other([1, 4, 5, 6, 12, 13])
        XCTAssertEqual(before, [6])
        XCTAssertEqual(before, overlap)
        XCTAssertEqual(overlap, settled)
        XCTAssertFalse(settled.isSubset(of: other([1, 4, 5, 12, 13])))
    }

    func testNativeTimingOverridesScaled4KMode() {
        XCTAssertTrue(DisplayManager.supports4K(native: [(3840, 2160)], fallback: false))
        XCTAssertFalse(DisplayManager.supports4K(native: [(5120, 2160)], fallback: true))
        XCTAssertFalse(DisplayManager.supports4K(native: [(6016, 3384)], fallback: true))
        XCTAssertTrue(DisplayManager.supports4K(native: [], fallback: true))
        XCTAssertFalse(DisplayManager.supports4K(native: [], fallback: false))
    }

    func testFlappingDockCannotClearBurstLimit() {
        let start = ContinuousClock.now
        var failures = ActivationFailures()
        for second in [0, 30, 90] {
            XCTAssertTrue(failures.allows([1, 2]))
            failures.record(success: false, online: [1, 2], now: start.advanced(by: .seconds(second)))
            XCTAssertEqual(failures.allows([1]), second < 90)
        }
        XCTAssertTrue(failures.paused)
        for _ in 0..<10 {
            XCTAssertFalse(failures.allows([]))
            XCTAssertFalse(failures.allows(nil))
            XCTAssertFalse(failures.allows([1, 3]))
            XCTAssertFalse(failures.allows([1, 2]))
        }
        failures.record(success: true, online: [1, 2])
        XCTAssertTrue(failures.allows([1, 2]))
    }

    func testOldAndManualFailuresDoNotCountTowardBurst() {
        let start = ContinuousClock.now
        var failures = ActivationFailures()
        failures.record(success: false, online: [1], now: start)
        failures.record(success: false, online: [2], now: start.advanced(by: .seconds(100)))
        failures.record(success: false, online: [3], automatic: false, now: start.advanced(by: .seconds(120)))
        XCTAssertFalse(failures.paused)
        failures.record(success: false, online: [4], now: start.advanced(by: .seconds(181)))
        XCTAssertTrue(failures.allows([5]))
        failures.record(success: false, online: [5], now: start.advanced(by: .seconds(182)))
        XCTAssertTrue(failures.paused)
    }

    func testActivationFailureBlocksRepeatedNotificationsUntilTopologyChanges() {
        var failures = ActivationFailures()
        failures.record(success: false, online: [1, 2])
        for _ in 0..<10 { XCTAssertFalse(failures.allows([2, 1])) }
        XCTAssertFalse(failures.allows(nil))
        XCTAssertFalse(failures.allows([1, 2]))
        XCTAssertTrue(failures.allows([]))
        XCTAssertTrue(failures.allows([1, 2]))
        failures.record(success: false, online: [1])
        failures.record(success: true, online: [1])
        XCTAssertTrue(failures.allows([1]))
    }

    func testOptInAndVirtualSettings() {
        XCTAssertFalse(NativeHiDPI.enabled(preferNative: false, scaleFactor: 2, refreshRate: 60))
        XCTAssertTrue(NativeHiDPI.enabled(preferNative: true, scaleFactor: 2, refreshRate: 60))
        XCTAssertFalse(NativeHiDPI.enabled(preferNative: true, scaleFactor: 2.5, refreshRate: 60))
        XCTAssertFalse(NativeHiDPI.enabled(preferNative: true, scaleFactor: 2, refreshRate: 120))
    }

    func testRejectWrongBackingAndRate() {
        func matches(_ width: Int, _ height: Int, _ hz: Double) -> Bool {
            DesktopMode(width: 3840, height: 2160, pixelsWide: width, pixelsHigh: height, hz: hz).isHiDPI(for: .uhd4K)
        }
        XCTAssertTrue(matches(7680, 4320, 60))
        XCTAssertTrue(matches(7680, 4320, 59.94))
        XCTAssertFalse(matches(3840, 2160, 60))
        XCTAssertFalse(matches(7680, 2160, 60))
        XCTAssertFalse(matches(7680, 4320, 30))
        XCTAssertFalse(matches(7680, 4320, 0))
    }

    func testPrivateIndexDoesNotIdentifyAResolution() {
        var words = [UInt32](repeating: 0, count: 54)
        words[0] = 73
        words[2] = 400
        words[3] = 300
        words[47] = 60 << 16
        words[50] = 7680
        words[51] = 4320
        XCTAssertEqual(NativeHiDPI.decode(words, index: 73)?.isHiDPI(for: .uhd4K), false)
        words[2] = 3840
        words[3] = 2160
        XCTAssertEqual(NativeHiDPI.decode(words, index: 73)?.isHiDPI(for: .uhd4K), true)
        XCTAssertNil(NativeHiDPI.decode(words, index: 74))
        XCTAssertNil(NativeHiDPI.decode([], index: 0))
    }

    func testNoFixedCapAndExistingDisplaysAreSkipped() {
        let initial = NativeHiDPI.Inventory(online: [1, 2, 3, 4, 5, 6], active: [1, 2, 3, 4, 5], direct: [2, 5])
        var attempts: [UInt32] = []
        XCTAssertTrue(NativeHiDPI.promote(selected: [1, 2, 3, 4, 6], main: 4, initial: initial) {
            attempts.append($0)
            return .promoted
        })
        XCTAssertEqual(attempts, [4, 1, 3])
    }

    func testUnlistedModesAreRecheckedAfterSuccessButRejectionsAreNot() {
        let initial = NativeHiDPI.Inventory(online: [1, 2, 3], active: [1, 2, 3], direct: [])
        var attempts: [UInt32] = []
        XCTAssertTrue(NativeHiDPI.promote(selected: [1, 2, 3], main: 1, initial: initial) { id in
            attempts.append(id)
            if id == 1 && !attempts.contains(3) { return .unavailable }
            return id == 2 ? .rejected : .promoted
        })
        XCTAssertEqual(attempts, [1, 2, 3, 1])
    }

    func testNoNativeModesAndAbortedLayout() {
        let initial = NativeHiDPI.Inventory(online: [1, 2], active: [1, 2], direct: [])
        var attempts: [UInt32] = []
        XCTAssertTrue(NativeHiDPI.promote(selected: [1, 2], main: 1, initial: initial) {
            attempts.append($0)
            return .unavailable
        })
        XCTAssertEqual(attempts, [1, 2])
        XCTAssertFalse(NativeHiDPI.promote(selected: [1, 2], main: 1, initial: initial) {
            XCTAssertEqual($0, 1)
            return .abort
        })
    }

    func testProtectOtherDisplaysDuringPromotion() {
        let before = NativeHiDPI.Inventory(online: [1, 2, 3], active: [1, 2], direct: [2])
        func preserved(_ online: Set<UInt32>, _ active: Set<UInt32>, _ direct: Set<UInt32>) -> Bool {
            NativeHiDPI.Inventory(online: online, active: active, direct: direct).preserves(before)
        }
        XCTAssertTrue(preserved([1, 2, 3], [1, 2], [1, 2]))
        XCTAssertFalse(preserved([1, 2], [1, 2], [1, 2]))
        XCTAssertFalse(preserved([1, 2, 3], [2], [2]))
        XCTAssertFalse(preserved([1, 2, 3], [1, 2], [1]))
    }

    func testGrowAwayFromCenter() {
        let size = PanelSize.uhd4K.logicalSize
        XCTAssertEqual(NativeHiDPI.origin(for: CGRect(x: -3360, y: 0, width: 3360, height: 1890), size: size),
                       CGPoint(x: -3840, y: 0))
        XCTAssertEqual(NativeHiDPI.origin(for: CGRect(x: 3840, y: 0, width: 3360, height: 1890), size: size),
                       CGPoint(x: 3840, y: 0))
        XCTAssertEqual(NativeHiDPI.origin(for: CGRect(x: 0, y: -1890, width: 3360, height: 1890), size: size),
                       CGPoint(x: 0, y: -2160))
    }

    func testRejectsShiftedBackingFieldsAndRefresh() {
        let live = DesktopMode(width: 3840, height: 2160, pixelsWide: 7680, pixelsHigh: 4320, hz: 60)
        XCTAssertTrue(NativeHiDPI.matchesLiveRecord(live, live))
        for mode in [DesktopMode(width: 3840, height: 2160, pixelsWide: 4320, pixelsHigh: 0, hz: 60),
                     DesktopMode(width: 3840, height: 2160, pixelsWide: 7680, pixelsHigh: 4320, hz: 0)] {
            XCTAssertFalse(NativeHiDPI.matchesLiveRecord(mode, live))
        }
    }

    func testRepairCannotLoopOnRepeatedNotifications() {
        var repair = ResolutionRepair()
        XCTAssertTrue(repair.claim(for: [1, 2, 3]))
        for _ in 0..<10 { XCTAssertFalse(repair.claim(for: [3, 2, 1])) }
        XCTAssertTrue(repair.claim(for: [1, 2]))
    }
}
