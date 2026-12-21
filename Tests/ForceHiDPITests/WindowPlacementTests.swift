import XCTest
@testable import ForceHiDPI

final class WindowPlacementTests: XCTestCase {
    private let small = CGRect(x: 0, y: 0, width: 3360, height: 1890)
    private let large = CGRect(x: 0, y: 0, width: 3840, height: 2160)
    private let size = CGSize(width: 1600, height: 900)

    private func saved(_ x: CGFloat, _ y: CGFloat) -> WindowPlacement.Position {
        .init(physicalKey: "panel", offset: CGPoint(x: x, y: y), size: size, usable: small)
    }

    func testTopLeftTracksScreenFractionRegardlessOfWindowSize() {
        for liveSize in [size, CGSize(width: 2100, height: 1300)] {
            XCTAssertEqual(saved(840, 472.5).restoredOrigin(on: large, visible: large, currentSize: liveSize),
                           CGPoint(x: 960, y: 540))
        }
    }

    func testMailWindowsRoundTripOnLeftDisplay() {
        let left = large.offsetBy(dx: -3840, dy: 0)
        let examples: [(CGSize, CGPoint, CGPoint)] = [
            (CGSize(width: 2762, height: 1648), CGPoint(x: 339, y: 111), CGPoint(x: 387, y: 127)),
            (CGSize(width: 2534, height: 1668), CGPoint(x: 0, y: 222), CGPoint(x: 0, y: 254))
        ]
        for (size, start, expected) in examples {
            var point = start
            for _ in 0..<10 {
                let original = WindowPlacement.Position(physicalKey: "left", offset: point, size: size, usable: small)
                let moved = original.restoredOrigin(on: left, visible: left, currentSize: size)
                let local = CGPoint(x: moved.x - left.minX, y: moved.y - left.minY)
                XCTAssertEqual(local, expected)
                let expanded = WindowPlacement.Position(physicalKey: "left", offset: local, size: size, usable: large)
                point = expanded.restoredOrigin(on: small, visible: small, currentSize: size)
                XCTAssertEqual(point, start)
            }
        }
    }

    func testActivationIgnoresOldMailLayoutWithMenuBar() throws {
        let physical = CGRect(x: 0, y: 31, width: 3360, height: 1859)
        let virtual = CGRect(x: 0, y: 31, width: 3840, height: 2129)
        let examples: [(CGSize, CGPoint, CGPoint, CGPoint)] = [
            (CGSize(width: 2762, height: 1648), CGPoint(x: 339, y: 111),
             CGPoint(x: 611, y: 213), CGPoint(x: 387, y: 123)),
            (CGSize(width: 2534, height: 1668), CGPoint(x: 0, y: 222),
             CGPoint(x: 0, y: 492), CGPoint(x: 0, y: 250))
        ]
        for (size, start, stale, expected) in examples {
            let id = WindowPlacement.WindowID(pid: 10, appLaunchDate: Date(), windowID: 5)
            let live = WindowPlacement.Position(physicalKey: "left", offset: start, size: size, usable: physical)
            let old = WindowPlacement.Position(physicalKey: "left", offset: stale, size: size, usable: virtual)
            let data = try PropertyListEncoder().encode([WindowPlacement.SavedWindow(id: id, position: old,
                                                                                   afterQuit: live)])
            XCTAssertThrowsError(try PropertyListDecoder().decode(WindowPlacement.SavedLayout.self, from: data))
            let result = live.restoredOrigin(on: large, visible: virtual, currentSize: size)
            XCTAssertEqual(result, expected)
            let expanded = WindowPlacement.Position(physicalKey: "left", offset: result, size: size, usable: virtual)
            XCTAssertEqual(expanded.restoredOrigin(on: small, visible: physical, currentSize: size), start)
        }
    }

    func testNewLayoutRestoresOnlyUnmovedWindows() throws {
        let id = WindowPlacement.WindowID(pid: 10, appLaunchDate: Date(timeIntervalSince1970: 500), windowID: 5)
        let before = WindowPlacement.Position(physicalKey: "panel", offset: CGPoint(x: 2200, y: 1200),
                                              size: size, usable: large)
        let baseline = saved(1760, 990)
        let entry = WindowPlacement.SavedWindow(id: id, position: before, afterQuit: baseline)
        let layout = WindowPlacement.SavedLayout(windows: [entry])
        let data = try PropertyListEncoder().encode(layout)
        let loaded = try PropertyListDecoder().decode(WindowPlacement.SavedLayout.self, from: data)
        XCTAssertEqual(loaded.activationPosition(for: id, live: baseline).offset, before.offset)
        let moved = saved(100, 100)
        XCTAssertEqual(loaded.activationPosition(for: id, live: moved).offset, moved.offset)
        let changed = WindowPlacement.Position(physicalKey: "panel", offset: baseline.offset,
                                               size: size, usable: large)
        XCTAssertEqual(loaded.activationPosition(for: id, live: changed).offset, changed.offset)
    }

    func testSmallerDesktopClampsOnlyWhenNeeded() {
        let original = WindowPlacement.Position(physicalKey: "panel", offset: CGPoint(x: 2240, y: 1260),
                                                size: size, usable: large)
        XCTAssertEqual(original.restoredOrigin(on: small, visible: small, currentSize: size),
                       CGPoint(x: 1760, y: 990))
    }

    func testDockMenuAndNegativeDisplayOrigin() {
        let original = WindowPlacement.Position(physicalKey: "left", offset: CGPoint(x: 930, y: 480),
            size: size, usable: CGRect(x: 100, y: 30, width: 3260, height: 1800))
        let screen = large.offsetBy(dx: -3840, dy: -100)
        let visible = CGRect(x: -3840, y: -60, width: 3840, height: 2000)
        XCTAssertEqual(original.restoredOrigin(on: screen, visible: visible, currentSize: size),
                       CGPoint(x: -2862, y: 440))
    }

    func testUseActualSizeAndPinOversizedAxisToStart() {
        let actual = CGSize(width: 4000, height: 1000)
        XCTAssertEqual(saved(880, 495).restoredOrigin(on: large, visible: large, currentSize: actual),
                       CGPoint(x: 0, y: 566))
    }

    func testUnchangedGeometryPreservesExactOffset() {
        let screen = small.offsetBy(dx: 3840, dy: 0)
        XCTAssertEqual(saved(130.5, 90).restoredOrigin(on: screen, visible: screen, currentSize: size),
                       CGPoint(x: 3970.5, y: 90))
    }

    func testLegacySnapshotRetainsOffset() throws {
        struct Legacy: Encodable {
            let physicalKey = "panel"
            let offset = CGPoint(x: 120, y: 90)
            let size = CGSize(width: 1600, height: 900)
        }
        let data = try PropertyListEncoder().encode(Legacy())
        let old = try PropertyListDecoder().decode(WindowPlacement.Position.self, from: data)
        XCTAssertEqual(old.restoredOrigin(on: large, visible: large, currentSize: size), old.offset)
    }

    func testReverseTransitionOnLeftPanel() {
        let left = small.offsetBy(dx: -3360, dy: 0)
        let examples: [(CGSize, CGPoint, CGPoint)] = [
            (CGSize(width: 2762, height: 1648), CGPoint(x: 331, y: 215), CGPoint(x: -3070, y: 188)),
            (CGSize(width: 2534, height: 1668), CGPoint(x: 0, y: 222), CGPoint(x: -3360, y: 194))
        ]
        for (size, offset, expected) in examples {
            let position = WindowPlacement.Position(physicalKey: "left", offset: offset, size: size, usable: large)
            let restored = position.restoredOrigin(on: left, visible: left, currentSize: size)
            XCTAssertEqual(restored, expected)
            XCTAssertTrue(left.contains(CGRect(origin: restored, size: size)))
        }
    }

    func testRejectOffscreenOrWrongPanelAtQuit() {
        let left = small.offsetBy(dx: -3360, dy: 0)
        let panel = WindowPlacement.Desktop(id: 4, physicalKey: "left", frame: left, visibleFrame: left)
        let other = WindowPlacement.Desktop(id: 5, physicalKey: "main", frame: large, visibleFrame: large)
        let position = WindowPlacement.Position(physicalKey: "left", offset: CGPoint(x: 331, y: 215),
                                                size: CGSize(width: 2762, height: 1648), usable: large)
        XCTAssertFalse(position.landed(CGRect(x: -6082, y: 215, width: 2762, height: 1648), on: panel))
        XCTAssertFalse(position.landed(CGRect(x: 331, y: 215, width: 2762, height: 1648), on: other))
        XCTAssertTrue(position.landed(CGRect(x: -3070, y: 188, width: 2762, height: 1648), on: panel))
    }

    func testPhysicalRestoreWaitsForStablePanelsAndRechecksLateMovement() {
        var state = WindowPlacement.PhysicalRestore(retired: [27], expected: ["left"])
        let virtual = WindowPlacement.Desktop(id: 27, physicalKey: "virtual", frame: large, visibleFrame: large)
        let main = WindowPlacement.Desktop(id: 5, physicalKey: "main", frame: large, visibleFrame: large)
        let panel = small.offsetBy(dx: -3360, dy: 0)
        let left = WindowPlacement.Desktop(id: 4, physicalKey: "left", frame: panel, visibleFrame: panel)
        for layout in [[main], [main, left, virtual], [main, left], [main, left], [main], [left, main], [main, left]] {
            XCTAssertFalse(state.poll(desktops: layout) { XCTFail("Premature move"); return true })
        }
        var passes = 0
        for index in 0...4 {
            let done = state.poll(desktops: [left, main]) {
                passes += 1
                return passes != 2  // The window jumped between the first two checks.
            }
            XCTAssertEqual(done, index == 4)
        }
        XCTAssertEqual(passes, 3)
    }
}
