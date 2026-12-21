import XCTest
@testable import ForceHiDPI

final class HDRRouteTests: XCTestCase {
    func testOneDelayedRetryAfterFailure() {
        var follower = HDRFollower()
        let start = ContinuousClock.now
        func sample(_ seconds: Int) -> VirtualOutput? {
            follower.next(panelHDR: true, sourceHDR: false, current: .sdr, compositeSDR: false,
                          now: start.advanced(by: .seconds(seconds)))
        }
        XCTAssertNil(sample(0))
        XCTAssertEqual(sample(1), .nativeHDR)
        follower.failed(at: start.advanced(by: .seconds(1)))
        XCTAssertNil(sample(10))
        XCTAssertEqual(sample(11), .nativeHDR)
        follower.failed(at: start.advanced(by: .seconds(11)))
        XCTAssertNil(sample(30))
        XCTAssertNil(sample(60))
    }

    func testOnlyMismatchedSourceChangesOnce() {
        var left = HDRFollower()
        var right = HDRFollower()
        for sample in 1...5 {
            XCTAssertEqual(left.next(panelHDR: false, sourceHDR: true, current: .nativeHDR,
                                     compositeSDR: false), sample == 2 ? .sdr : nil)
            XCTAssertNil(right.next(panelHDR: true, sourceHDR: true, current: .nativeHDR, compositeSDR: false))
        }
    }

    func testTransientAndUnknownSamplesDoNotChangeMode() {
        var follower = HDRFollower()
        for panel in [false, nil, false, true, false] {
            XCTAssertNil(follower.next(panelHDR: panel, sourceHDR: true, current: .nativeHDR, compositeSDR: false))
        }
        XCTAssertNil(follower.next(panelHDR: false, sourceHDR: nil, current: .nativeHDR, compositeSDR: false))
    }

    func testCompositingPreferenceSurvivesRoundTrip() {
        var follower = HDRFollower()
        for hdr in [true, false, true] {
            let old: VirtualOutput = hdr ? .sdrWith16BitCompositing : .nativeHDR
            let new: VirtualOutput = hdr ? .nativeHDR : .sdrWith16BitCompositing
            for sample in 1...2 {
                XCTAssertEqual(follower.next(panelHDR: hdr, sourceHDR: true, current: old,
                                             compositeSDR: true), sample == 2 ? new : nil)
            }
            XCTAssertNil(follower.next(panelHDR: hdr, sourceHDR: true, current: new, compositeSDR: true))
        }
    }

    func testSourceDriftDespiteMatchingCachedMode() {
        var follower = HDRFollower()
        for sample in 1...2 {
            XCTAssertEqual(follower.next(panelHDR: true, sourceHDR: false, current: .nativeHDR,
                                         compositeSDR: false), sample == 2 ? .nativeHDR : nil)
        }
    }
}
