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

    func testQHD75HzLiveChangeAndReturnToDefault() {
        var changed = base
        changed.refresh = 75
        XCTAssertEqual(DisplayTuning(plist: changed.plist), changed)
        XCTAssertFalse(changed.allowsNative)
        XCTAssertEqual(changed.change(from: base, hdrActive: false), .updateMode)
        XCTAssertEqual(base.change(from: changed, hdrActive: false), .updateMode)
        for hz in [75.0, 74.97] {
            let panel = DisplayTarget(displayID: 2, panelSize: PanelSize(width: 2560, height: 1440),
                                      vendorID: 0x30ae, productID: 0x66a8, refreshRate: hz, unit: .serial(1))
            let expected = DesktopMode(width: 2560, height: 1440, pixelsWide: 5120, pixelsHigh: 2880, hz: hz)
            XCTAssertEqual(changed.mode(for: panel), expected)
            XCTAssertTrue(changed.matches(expected, target: panel))
            XCTAssertFalse(changed.matches(base.mode(for: panel), target: panel))
            XCTAssertEqual(base.mode(for: panel).hz, 60)
        }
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

extension DisplayTuningTests {
    func testMatchDisplayUsesOnlyTheCurrentPanelReading() throws {
        var automatic = base
        automatic.matchDisplay = true
        XCTAssertFalse(automatic.allowsNative)
        XCTAssertEqual(automatic.change(from: base, hdrActive: true), .updateMode)
        XCTAssertNotEqual(automatic.refreshKey, base.refreshKey)
        XCTAssertEqual(DisplayTuning(plist: automatic.plist), automatic)
        XCTAssertEqual(automatic.mode(for: target).hz, 59.94)
        for rate in [0, Double.nan, Double.infinity, 74.97, 75, 100, 119.88, 144] {
            let panel = DisplayTarget(displayID: 7, panelSize: .uhd4K, vendorID: 1, productID: 2,
                                      refreshRate: rate, unit: .serial(4))
            XCTAssertEqual(automatic.mode(for: panel).hz, rate.isFinite && rate > 0 ? rate : 60)
        }
        let old = try JSONSerialization.data(withJSONObject: base.plist)
        XCTAssertEqual(try JSONDecoder().decode(DisplayTuning.self, from: old), base)
        let data = try PropertyListEncoder().encode(automatic)
        XCTAssertEqual(try PropertyListDecoder().decode(DisplayTuning.self, from: data), automatic)
        var invalid = base.plist
        invalid["matchDisplay"] = "yes"
        XCTAssertNil(DisplayTuning(plist: invalid))
    }
}

extension DisplayTuningTests {
    func testStartingRateAndLiveMirrorAreIndependent() {
        let panel = DisplayTarget(displayID: 2, panelSize: PanelSize(width: 2560, height: 1440),
                                  vendorID: 0x30ae, productID: 0x66a8, refreshRate: 60, unit: .serial(7))
        var fixed = base
        fixed.refresh = 75
        XCTAssertEqual(fixed.trialRates(for: panel), "Starting rate · 60 Hz\nRequested desktop · 75 Hz")
        XCTAssertEqual(fixed.refreshTitle(for: panel, active: true, sourceHz: 75), "Virtual Refresh Rate · 75 Hz")
        XCTAssertEqual(fixed.refreshTitle(for: panel, active: true, sourceHz: nil), "Virtual Refresh Rate")
        XCTAssertEqual(fixed.refreshTitle(for: panel, active: false, sourceHz: nil),
                       "Virtual Refresh Rate · 75 Hz on activation")
        var match = base
        match.matchDisplay = true
        XCTAssertEqual(match.resolvedRate(for: panel), 60)
        XCTAssertEqual(match.refreshTitle(for: panel, active: true, sourceHz: 75), "Virtual Refresh Rate · 75 Hz")
        let reading = PanelCapabilities(variable: true, variableRange: .init(48, 75), mirrored: true,
                                        sourceHz: 75, reportedHz: 75)
        XCTAssertTrue(reading.details.contains("Variable supported · 48–75 Hz"))
        XCTAssertTrue(reading.details.contains("macOS target reading · 75 Hz"))
        XCTAssertFalse(reading.details.contains("Refresh rates differ"))
    }
}

extension DisplayTuningTests {
    func testMirrorOffersOnlyVerifiedRateChoicesAndKeepsHiDPI() {
        let size = PanelSize(width: 2560, height: 1440)
        func display(_ rates: [Double]) -> DisplayTarget {
            var snapshot = PanelSnapshot.capture(native: [size], preferred: nil, framebuffer: nil,
                                                 fallback4K: false, hz: 60, rotation: 0, mirrored: false)
            snapshot.directRates = rates
            return DisplayTarget(identity: target.identity, panelSize: size, snapshot: snapshot, sharedSelector: false)
        }
        let panel = display([60, 75, 75, 120])
        var saved = base
        saved.refresh = 75
        XCTAssertEqual(saved.advertisedRates(for: panel), [75, 60])
        XCTAssertEqual(base.advertisedRates(for: panel), [60, 75])
        XCTAssertEqual(base.advertisedRates(for: display([30, 60])), [60])
        XCTAssertEqual(saved.advertisedRates(for: display([])), [75])
        let next = saved.alternate(for: base.mode(for: panel), target: panel)
        XCTAssertEqual(next, base)
        XCTAssertNil(saved.alternate(for: saved.mode(for: panel), target: panel))
        XCTAssertNil(saved.alternate(for: base.mode(for: panel), target: display([75])))
        let low = DesktopMode(width: 2560, height: 1440, pixelsWide: 2560, pixelsHigh: 1440, hz: 60)
        XCTAssertNil(saved.alternate(for: low, target: panel))
        var high = base
        high.refresh = 120
        XCTAssertEqual(high.advertisedRates(for: panel), [120])
        XCTAssertNil(saved.alternate(for: high.mode(for: panel), target: panel))
    }
}
