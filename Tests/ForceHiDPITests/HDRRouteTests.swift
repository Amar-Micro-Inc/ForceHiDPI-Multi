import XCTest
@testable import ForceHiDPI

final class HDRRouteTests: XCTestCase {

    func testMirrorResetIsRestoredOnlyOnce() {
        var lg = ActivationHDR(enabled: true)
        lg.mirrored(panelHDR: false)
        XCTAssertEqual(lg.takeRestore(panelHDR: false, sourceHDR: true, supported: true), true)
        XCTAssertNil(lg.takeRestore(panelHDR: false, sourceHDR: true, supported: true))
    }

    func testTwoPanelsKeepIndependentSettings() {
        var hdr = ActivationHDR(enabled: true)
        var sdr = ActivationHDR(enabled: false)
        hdr.mirrored(panelHDR: false)
        sdr.mirrored(panelHDR: true)
        XCTAssertEqual(sdr.takeRestore(panelHDR: true, sourceHDR: true, supported: true), false)
        XCTAssertEqual(hdr.takeRestore(panelHDR: false, sourceHDR: true, supported: true), true)
    }

    func testNoRestorationWithoutConfirmedMirrorReset() {
        for initial in [true, false] {
            for sample in [initial, nil] {
                var panel = ActivationHDR(enabled: initial)
                panel.mirrored(panelHDR: sample)
                XCTAssertNil(panel.takeRestore(panelHDR: !initial, sourceHDR: true, supported: true))
            }
            var recovered = ActivationHDR(enabled: initial)
            recovered.mirrored(panelHDR: !initial)
            XCTAssertNil(recovered.takeRestore(panelHDR: initial, sourceHDR: true, supported: true))
        }
    }

    func testUnsafeOrUnavailableReadingsCannotEnableHDR() {
        for (panel, source, supported): (Bool?, Bool?, Bool) in [
            (nil, true, true), (false, nil, true),
            (false, false, true), (false, true, false)
        ] {
            var state = ActivationHDR(enabled: true)
            state.mirrored(panelHDR: false)
            XCTAssertNil(state.takeRestore(panelHDR: panel, sourceHDR: source, supported: supported))
            XCTAssertNil(state.takeRestore(panelHDR: false, sourceHDR: true, supported: true))
        }
    }

    func testMissingSourceReadingCannotDisableHDR() {
        var state = ActivationHDR(enabled: false)
        state.mirrored(panelHDR: true)
        XCTAssertNil(state.takeRestore(panelHDR: true, sourceHDR: nil, supported: true))
    }

    func testPhysicalHDROverridesSDRCompositingAtActivation() {
        for composite in [false, true] {
            let mode = VirtualOutput(panelHDR: true, compositeSDR: composite)
            XCTAssertEqual(mode, .nativeHDR)
            XCTAssertEqual(mode.accepts(sourceHDR: true), true)
            XCTAssertEqual(mode.accepts(sourceHDR: false), false)
            XCTAssertEqual(mode.accepts(sourceHDR: nil), false)
            XCTAssertEqual(VirtualOutput(panelHDR: false, compositeSDR: composite),
                           composite ? .sdrWith16BitCompositing : .sdr)
        }
    }
}
