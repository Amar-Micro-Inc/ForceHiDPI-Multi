import XCTest
@testable import ForceHiDPI

/// Expected results from the 1.0.15 (18) 4K configuration. These fixtures
/// check the requested surfaces, not whether hardware can allocate them.
final class PanelGeometryTests: XCTestCase {
    private func panel(_ id: UInt32, hz: Double = 60) -> DisplayTarget {
        DisplayTarget(displayID: id, panelSize: .uhd4K, vendorID: 1, productID: 2,
                      refreshRate: hz, unit: .serial(id))
    }

    func testAll4KScaleAndRefreshChoices() {
        let cases: [(Double, Int, Int, Int, Int)] = [
            (2, 3840, 2160, 7680, 4320),
            (2.25, 4320, 2430, 8640, 4860),
            (2.5, 4800, 2700, 9600, 5400),
            (3, 5760, 3240, 11520, 6480),
            (3.5, 6720, 3780, 13440, 7560),
            (4, 7680, 4320, 15360, 8640)
        ]
        XCTAssertEqual(DisplayTuning.scales, cases.map { $0.0 })
        XCTAssertEqual(DisplayTuning.rates, [60, 75, 120])
        for (scale, w, h, pw, ph) in cases {
            for rate in DisplayTuning.rates {
                let tuning = DisplayTuning(scale: scale, refresh: rate, compositeSDR: false)
                XCTAssertEqual(tuning.allowsNative, scale == 2 && rate == 60)
                for panelHz in [60.0, 59.94, 0] {
                    let target = panel(1, hz: panelHz)
                    let expectedHz = panelHz == 59.94 && rate != 75 ? (rate == 60 ? 59.94 : 119.88) : rate
                    let expected = DesktopMode(width: w, height: h, pixelsWide: pw, pixelsHigh: ph, hz: expectedHz)
                    XCTAssertEqual(tuning.mode(for: target), expected)
                    XCTAssertTrue(tuning.matches(expected, target: target))
                    let low = DesktopMode(width: w, height: h, pixelsWide: w, pixelsHigh: h, hz: expectedHz)
                    XCTAssertFalse(tuning.matches(low, target: target))
                }
            }
        }
    }

    func testDirectAndTemporaryModesRequireBothAxesAndMatchingRate() {
        for hz in [59.89, 59.94, 60, 60.06, 60.11, 120] {
            for density in [1, 2] {
                let w = 3840 * density, h = 2160 * density
                for (width, height, pw, ph) in [(3840, 2160, w, h), (3840, 2159, w, h),
                                               (3839, 2160, w, h), (3840, 2160, w - 1, h),
                                               (3840, 2160, w, h - 1), (2160, 3840, h, w)] {
                    let mode = DesktopMode(width: width, height: height, pixelsWide: pw, pixelsHigh: ph, hz: hz)
                    let valid = width == 3840 && height == 2160 && pw == w && ph == h &&
                        [59.94, 60, 60.06].contains(hz)
                    XCTAssertEqual(mode.isStandard(for: .uhd4K), valid && density == 1)
                    XCTAssertEqual(mode.isHiDPI(for: .uhd4K), valid && density == 2)
                }
            }
        }
    }

    func testSyntheticSizesDriveModeMathWithoutChangingEligibility() {
        let sizes = [(1920, 1080), (2560, 1440), (3440, 1440), (3840, 1080),
                     (3840, 1600), (5120, 2160), (5120, 2880), (6016, 3384)]
        for (width, height) in sizes {
            let size = PanelSize(width: width, height: height)
            let target = DisplayTarget(displayID: 10, panelSize: size, vendorID: 1, productID: 2,
                                       refreshRate: 60, unit: .serial(10))
            let tuning = DisplayTuning(scale: 2, refresh: 60, compositeSDR: false)
            let mode = tuning.mode(for: target)
            XCTAssertEqual(mode.size, size.logicalSize)
            XCTAssertTrue(mode.isHiDPI(for: size))
            XCTAssertFalse(mode.isHiDPI(for: .uhd4K))
            XCTAssertFalse(tuning.matches(mode, target: panel(1)))
            let temporary = DesktopMode(width: width, height: height, pixelsWide: width, pixelsHigh: height, hz: 60)
            XCTAssertTrue(temporary.isStandard(for: size))
            XCTAssertFalse(temporary.isStandard(for: .uhd4K))
            XCTAssertFalse(DisplayManager.supports4K(native: [(width, height)], fallback: true))
            let frame = CGRect(x: -1000, y: -700, width: 1000, height: 700)
            XCTAssertEqual(NativeHiDPI.origin(for: frame, size: size.logicalSize), CGPoint(x: -width, y: -height))
        }
    }

    func testPhysicalSizeUsesReportedMillimetersOrProportionalFallback() {
        let measured = CGSize(width: 600, height: 340)
        XCTAssertEqual(PanelSize.uhd4K.millimeters(reported: measured), measured)
        XCTAssertEqual(PanelSize.uhd4K.millimeters(reported: .zero), CGSize(width: 698, height: 392))
        let wide = PanelSize(width: 3840, height: 1600)
        XCTAssertEqual(wide.millimeters(reported: .zero), CGSize(width: 698, height: 290))
    }

    func testTimingOrientationIsNotSilentlySwapped() {
        XCTAssertFalse(DisplayManager.supports4K(native: [(2160, 3840)], fallback: true))
        XCTAssertTrue(DisplayManager.supports4K(native: [(2160, 3840), (3840, 2160)], fallback: false))
        XCTAssertTrue(DisplayManager.supports4K(native: [], fallback: true))
        XCTAssertFalse(DisplayManager.supports4K(native: [], fallback: false))
    }

    func testPlacementKeepsOffsetsFromInsideEdges() {
        let frame = CGRect(x: -3400, y: -1950, width: 3360, height: 1890)
        XCTAssertEqual(NativeHiDPI.origin(for: frame, size: PanelSize.uhd4K.logicalSize), CGPoint(x: -3880, y: -2220))
        let large = DisplayTuning(scale: 3, refresh: 60, compositeSDR: false).mode(for: panel(1))
        XCTAssertEqual(NativeHiDPI.origin(for: frame, size: large.size), CGPoint(x: -5800, y: -3300))
        let crossing = CGRect(x: -50, y: -40, width: 3360, height: 1890)
        XCTAssertEqual(NativeHiDPI.origin(for: crossing, size: PanelSize.uhd4K.logicalSize), crossing.origin)
    }

    func testSavedMixedGroupResolvesByIdentityDespiteNewIDsAndOrder() throws {
        let selected = [panel(3), panel(1), panel(2)].map(\.selector)
        var choices = NativeChoices(defaultValue: false)
        choices[selected[1]] = true
        let connected = [1, 2, 3].map { id in
            DisplayTarget(displayID: UInt32(10 + id), panelSize: .uhd4K, vendorID: 1, productID: 2,
                          refreshRate: 60, unit: .serial(UInt32(id)))
        }
        let restored = try XCTUnwrap(StartupRouting.resolve(selected, among: connected, allowMissing: false))
        XCTAssertEqual(restored.map(\.displayID), [13, 11, 12])
        XCTAssertEqual(restored.map { choices[$0.selector] }, [false, true, false])
        XCTAssertNil(StartupRouting.resolve(selected, among: Array(connected.dropFirst()), allowMissing: false))
    }
}

// Synthetic targets exercise geometry independently of production eligibility.
extension DisplayTarget {
    init(displayID: UInt32, panelSize: PanelSize, vendorID: UInt32, productID: UInt32,
         refreshRate: Double, unit: DisplaySelector.Unit?) {
        let selector = DisplaySelector(vendorID: vendorID, productID: productID, unit: unit)
        let snapshot = PanelSnapshot.capture(native: [panelSize], preferred: nil, framebuffer: nil,
                                             fallback4K: false, hz: refreshRate, rotation: 0, mirrored: false)
        self.init(identity: PanelIdentity(id: displayID, selector: selector), panelSize: panelSize,
                  snapshot: snapshot, sharedSelector: false)
    }
}
