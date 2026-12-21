import XCTest
@testable import ForceHiDPI

final class NativeChoicesTests: XCTestCase {
    let inventory = NativeHiDPI.Inventory(online: [1, 2, 3, 4], active: [1, 2, 3, 4], direct: [1, 2, 4])

    func testDefaultAndPerPanelChoices() {
        let left = DisplaySelector(vendorID: 1, productID: 2, unit: .serial(7))
        let right = DisplaySelector(vendorID: 1, productID: 2, unit: .serial(8))
        var choices = NativeChoices()
        XCTAssertTrue(choices[left])
        choices[left] = false
        XCTAssertTrue(choices[right])
        XCTAssertFalse(choices[left])
        choices.launchOverride = true
        XCTAssertTrue(choices[left])
        choices.launchOverride = false
        XCTAssertFalse(choices[right])
        choices.launchOverride = nil
        XCTAssertFalse(choices[left])
        XCTAssertTrue(choices[right])
        var legacy = NativeChoices(defaultValue: false)
        XCTAssertFalse(legacy[left])
        legacy[right] = true
        XCTAssertTrue(legacy[right])
        XCTAssertFalse(legacy[left])
    }

    func testAutomaticTriesMainFirstAndKeepsEveryGrantedMode() {
        for capacity in 1...3 {
            var direct: [UInt32] = []
            let initial = NativeHiDPI.Inventory(online: [1, 2, 3], active: [1, 2, 3], direct: [])
            XCTAssertTrue(NativeHiDPI.promote(selected: [1, 2, 3], main: 2, initial: initial) { id in
                guard direct.count < capacity else { return .unavailable }
                direct.append(id)
                return .promoted
            })
            XCTAssertEqual(direct, Array([2, 1, 3].prefix(capacity)))
        }
    }

    func testAllVirtualOrOnlyCheckedPanelAlreadyNative() {
        for selected: [UInt32] in [[], [1]] {
            XCTAssertTrue(NativeHiDPI.promote(selected: selected, main: 2, initial: inventory,
                                              virtualOnly: [2, 3]) { _ in
                XCTFail("No new direct request expected")
                return .abort
            })
        }
    }

    func testOnlyUncheckedSelectedDisplaysCanYieldCapacity() {
        var donors: [UInt32] = []
        XCTAssertTrue(NativeHiDPI.promote(selected: [1, 3], main: 1, initial: inventory,
                                          virtualOnly: [2], exchange: { id, donor in
            XCTAssertEqual(id, 3)
            donors.append(donor)
            return .promoted
        }) { id in
            XCTAssertEqual(id, 3)
            return .unavailable
        })
        XCTAssertEqual(donors, [2])
        let protected = inventory.releasing(2)
        XCTAssertEqual(protected.direct, [1, 4])
        XCTAssertEqual(protected.active, inventory.active)
        XCTAssertFalse(protected.releasing(4).preserves(protected))
    }

    func testIndependentTransfersAndNoReusingCapacity() {
        let initial = NativeHiDPI.Inventory(online: [1, 2, 3, 4], active: [1, 2, 3, 4], direct: [1, 2])
        var donors: [UInt32] = []
        XCTAssertTrue(NativeHiDPI.promote(selected: [3, 4], main: 1, initial: initial, virtualOnly: [2, 1],
                                          exchange: { _, donor in
            donors.append(donor)
            return .promoted
        }) { _ in .rejected })
        XCTAssertEqual(donors, [2, 1])
    }

    func testStopImmediatelyIfRollbackCannotBeVerified() {
        var attempts: [UInt32] = []
        XCTAssertFalse(NativeHiDPI.promote(selected: [3], main: 1, initial: inventory, virtualOnly: [1, 2],
                                           exchange: { _, donor in
            attempts.append(donor)
            return .abort
        }) { _ in .unavailable })
        XCTAssertEqual(attempts, [2])
    }

    func testTemporaryModeMustPreserveWorkspaceAndRate() {
        func standard(_ width: Int, _ pixels: Int, _ hz: Double) -> Bool {
            DesktopMode(width: width, height: 2160, pixelsWide: pixels, pixelsHigh: 2160, hz: hz).isStandard(for: .uhd4K)
        }
        XCTAssertTrue(standard(3840, 3840, 59.94))
        XCTAssertFalse(standard(3360, 3840, 60))
        XCTAssertFalse(standard(3840, 7680, 60))
        XCTAssertFalse(standard(3840, 3840, 30))
    }
}
