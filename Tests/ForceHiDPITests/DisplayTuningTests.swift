import XCTest
@testable import ForceHiDPI

final class DisplayTuningTests: XCTestCase {
    private let base = DisplayTuning(scale: 2, refresh: 60, compositeSDR: false)
    private let target = DisplayTarget(displayID: 4, panelSize: .uhd4K,
                                       vendorID: 0x1e6d, productID: 0x7750, refreshRate: 59.94, unit: .serial(362270))

    func testSDRChangeDoesNotReconfigureHDR() {
        var changed = base
        changed.compositeSDR = true
        XCTAssertEqual(changed.change(from: base, hdrActive: true), .preferenceOnly)
        XCTAssertEqual(changed.change(from: base, hdrActive: false), .updateMode)
        XCTAssertEqual(base.change(from: base, hdrActive: false), .preferenceOnly)
    }

    func testRefreshCanKeepSourceAndPanelCadence() {
        var changed = base
        changed.refresh = 120
        XCTAssertEqual(changed.change(from: base, hdrActive: true), .updateMode)
        XCTAssertEqual(changed.mode(for: target).hz, 119.88, accuracy: 0.001)
        XCTAssertFalse(changed.matches(base.mode(for: target), target: target))
        XCTAssertTrue(changed.matches(changed.mode(for: target), target: target))
        XCTAssertFalse(changed.allowsNative)
        XCTAssertTrue(base.allowsNative)
    }

    func testScaleReplacesSourceAndPreservesInsideEdge() {
        var changed = base
        changed.scale = 2.5
        XCTAssertEqual(changed.change(from: base, hdrActive: false), .replaceSource)
        let mode = changed.mode(for: target)
        XCTAssertEqual(mode.width, 4800)
        XCTAssertEqual(mode.pixelsHigh, 5400)
        XCTAssertEqual(mode.pixelsWide, 9600)
        let left = CGRect(x: -3840, y: 0, width: 3840, height: 2160)
        XCTAssertEqual(NativeHiDPI.origin(for: left, size: mode.size), CGPoint(x: -4800, y: 0))
        XCTAssertFalse(changed.matches(nil, target: target))
    }

    func testSameModelDifferentSerialKeepsSharedDefaults() throws {
        let other = try XCTUnwrap(DisplaySelector("1e6d:7750:628c1"))
        let custom = DisplayTuning(scale: 2.25, refresh: 120, compositeSDR: true)
        let data = try PropertyListSerialization.data(fromPropertyList: [target.selector.description: custom.plist],
                                                      format: .xml, options: 0)
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil)
            as? [String: [String: Any]])
        let restored = values.compactMapValues(DisplayTuning.init(plist:))
        XCTAssertEqual(restored[target.selector.description], custom)
        XCTAssertEqual(restored[other.description] ?? base, base)
    }

    func testRejectInvalidStoredValues() {
        XCTAssertNil(DisplayTuning(plist: ["scale": 9.0, "refresh": 60.0, "compositeSDR": true]))
        XCTAssertNil(DisplayTuning(plist: ["scale": 2.0, "refresh": 0.0, "compositeSDR": false]))
        XCTAssertNil(DisplayTuning(plist: [:]))
    }
}
