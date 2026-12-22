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
            XCTAssertEqual(saved(840, 472.5).restoredOrigin(visible: large, currentSize: liveSize),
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
                let moved = original.restoredOrigin(visible: left, currentSize: size)
                let local = CGPoint(x: moved.x - left.minX, y: moved.y - left.minY)
                XCTAssertEqual(local, expected)
                let expanded = WindowPlacement.Position(physicalKey: "left", offset: local, size: size, usable: large)
                point = expanded.restoredOrigin(visible: small, currentSize: size)
                XCTAssertEqual(point, start)
            }
        }
    }

    func testLiveMailLayoutWithMenuBar() {
        let physical = CGRect(x: 0, y: 31, width: 3360, height: 1859)
        let virtual = CGRect(x: 0, y: 31, width: 3840, height: 2129)
        let examples: [(CGSize, CGPoint, CGPoint)] = [
            (CGSize(width: 2762, height: 1648), CGPoint(x: 339, y: 111), CGPoint(x: 387, y: 123)),
            (CGSize(width: 2534, height: 1668), CGPoint(x: 0, y: 222), CGPoint(x: 0, y: 250))
        ]
        for (size, start, expected) in examples {
            let live = WindowPlacement.Position(physicalKey: "left", offset: start, size: size, usable: physical)
            let result = live.restoredOrigin(visible: virtual, currentSize: size)
            XCTAssertEqual(result, expected)
            let expanded = WindowPlacement.Position(physicalKey: "left", offset: result, size: size, usable: virtual)
            XCTAssertEqual(expanded.restoredOrigin(visible: physical, currentSize: size), start)
        }
    }

    func testNewCaptureUsesCurrentMonitorAndOffset() {
        let left = small.offsetBy(dx: -3360, dy: 100)
        let panels = [
            WindowPlacement.Desktop(id: 2, physicalKey: "left", frame: left, visibleFrame: left),
            WindowPlacement.Desktop(id: 3, physicalKey: "right", frame: large, visibleFrame: large)
        ]
        let first = CGRect(x: 150, y: 140, width: 900, height: 600)
        let moved = CGRect(x: -3000, y: 300, width: 900, height: 600)
        XCTAssertEqual(WindowPlacement.position(of: first, on: panels)?.physicalKey, "right")
        let latest = WindowPlacement.position(of: moved, on: panels)
        XCTAssertEqual(latest?.physicalKey, "left")
        XCTAssertEqual(latest?.offset, CGPoint(x: 360, y: 200))
        XCTAssertEqual(latest?.destination(for: first, on: panels, wrongPanelOnly: false), moved.origin)
        XCTAssertEqual(latest?.destination(for: first, on: panels, wrongPanelOnly: true), moved.origin)
        XCTAssertNil(latest?.destination(for: moved.offsetBy(dx: 80, dy: 0), on: panels, wrongPanelOnly: true))
    }

    func testMissingOrAmbiguousMonitorNeverRedirectsWindows() {
        let left = small.offsetBy(dx: -3360, dy: 0)
        let a = WindowPlacement.Desktop(id: 2, physicalKey: "panel", frame: left, visibleFrame: left)
        let b = WindowPlacement.Desktop(id: 3, physicalKey: "panel", frame: large, visibleFrame: large)
        let frame = CGRect(origin: .zero, size: size)
        XCTAssertNil(saved(50, 60).destination(for: frame, on: [], wrongPanelOnly: false))
        XCTAssertNil(saved(50, 60).destination(for: frame, on: [a, b], wrongPanelOnly: false))
    }

    func testSmallerDesktopClampsOnlyWhenNeeded() {
        let original = WindowPlacement.Position(physicalKey: "panel", offset: CGPoint(x: 2240, y: 1260),
                                                size: size, usable: large)
        XCTAssertEqual(original.restoredOrigin(visible: small, currentSize: size),
                       CGPoint(x: 1760, y: 990))
    }

    func testDockMenuAndNegativeDisplayOrigin() {
        let original = WindowPlacement.Position(physicalKey: "left", offset: CGPoint(x: 930, y: 480),
            size: size, usable: CGRect(x: 100, y: 30, width: 3260, height: 1800))
        let visible = CGRect(x: -3840, y: -60, width: 3840, height: 2000)
        XCTAssertEqual(original.restoredOrigin(visible: visible, currentSize: size),
                       CGPoint(x: -2862, y: 440))
    }

    func testUseActualSizeAndPinOversizedAxisToStart() {
        let actual = CGSize(width: 4000, height: 1000)
        XCTAssertEqual(saved(880, 495).restoredOrigin(visible: large, currentSize: actual),
                       CGPoint(x: 0, y: 566))
    }

    func testUnchangedGeometryPreservesExactOffset() {
        let screen = small.offsetBy(dx: 3840, dy: 0)
        XCTAssertEqual(saved(130.5, 90).restoredOrigin(visible: screen, currentSize: size),
                       CGPoint(x: 3970.5, y: 90))
    }

    func testReverseTransitionOnLeftPanel() {
        let left = small.offsetBy(dx: -3360, dy: 0)
        let examples: [(CGSize, CGPoint, CGPoint)] = [
            (CGSize(width: 2762, height: 1648), CGPoint(x: 331, y: 215), CGPoint(x: -3070, y: 188)),
            (CGSize(width: 2534, height: 1668), CGPoint(x: 0, y: 222), CGPoint(x: -3360, y: 194))
        ]
        for (size, offset, expected) in examples {
            let position = WindowPlacement.Position(physicalKey: "left", offset: offset, size: size, usable: large)
            let restored = position.restoredOrigin(visible: left, currentSize: size)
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
