import Foundation
import XCTest
@testable import ForceHiDPI

final class PanelDiscoveryTests: XCTestCase {
    private let selector = DisplaySelector(vendorID: 0xbeef, productID: 0xfeed, unit: .serial(123456789))
    private let wide = PanelSize(width: 3440, height: 1440)

    private func snapshot(_ native: [PanelSize] = [.uhd4K], preferred: PanelSize? = nil,
                          framebuffer: PanelSize? = nil, fallback: Bool = false, hz: Double? = 60,
                          rotation: Double = 0, mirrored: Bool = false) -> PanelSnapshot {
        PanelSnapshot.capture(native: native, preferred: preferred, framebuffer: framebuffer,
                              fallback4K: fallback, hz: hz, rotation: rotation, mirrored: mirrored)
    }

    private func panel(_ id: UInt32, _ sample: PanelSnapshot) -> PanelObservation {
        PanelObservation(identity: PanelIdentity(id: id, selector: selector), snapshot: sample,
                         mirrored: false, ambiguous: false)
    }

    func testHDRRenegotiationPreservesMonitorAcrossTemporaryLossAndNewQuartzID() {
        let now = ContinuousClock.now
        let before = panel(4, snapshot())
        let after = panel(42, snapshot(hz: 59.94))
        var inventory = MonitorInventory([before])
        XCTAssertFalse(inventory.changed([], lossGrace: 4, now: now))
        XCTAssertFalse(inventory.changed([], lossGrace: 4, now: now.advanced(by: .seconds(3))))
        XCTAssertFalse(inventory.changed([after], lossGrace: 4, now: now.advanced(by: .seconds(4))))
        XCTAssertFalse(inventory.needsCheck)
        XCTAssertFalse(inventory.changed([after], lossGrace: 4, now: now.advanced(by: .seconds(10))))
        // Routing must still see the new Quartz ID.
        XCTAssertNotEqual(ConnectionReading([before]) { _ in true }, ConnectionReading([after]) { _ in true })
    }

    func testStableUUIDSuppressesNoticeButUnidentifiedPanelIsNotAssumedToMatch() {
        func sample(_ id: UInt32, _ unit: DisplaySelector.Unit?) -> PanelObservation {
            let key = DisplaySelector(vendorID: 7, productID: 8, unit: unit)
            return PanelObservation(identity: PanelIdentity(id: id, selector: key),
                                    snapshot: snapshot(), mirrored: false, ambiguous: false)
        }
        let uuid = DisplaySelector.Unit.uuid(UUID())
        var inventory = MonitorInventory([sample(1, uuid), sample(2, nil)])
        XCTAssertFalse(inventory.changed([sample(2, nil), sample(9, uuid)], lossGrace: 4))
        XCTAssertFalse(inventory.needsCheck)
        XCTAssertFalse(inventory.changed([sample(3, nil), sample(9, uuid)], lossGrace: 4))
        XCTAssertTrue(inventory.needsCheck)
    }

    func testMonitorNoticeDistinguishesReplacementEvenWhenQuartzReusesID() {
        let now = ContinuousClock.now
        var inventory = MonitorInventory([panel(1, snapshot())])
        let replacement = PanelObservation(identity: PanelIdentity(id: 1, selector: DisplaySelector(
            vendorID: selector.vendorID, productID: selector.productID, unit: .serial(987))),
            snapshot: snapshot(), mirrored: false, ambiguous: false)
        XCTAssertFalse(inventory.changed([replacement], lossGrace: 4, now: now))
        XCTAssertTrue(inventory.changed([replacement], lossGrace: 4, now: now.advanced(by: .seconds(4))))
        XCTAssertFalse(inventory.changed([replacement], lossGrace: 4, now: now.advanced(by: .seconds(7))))
    }

    func testMonitorNoticeCountsTwinsAndHonorsWakeGrace() {
        let now = ContinuousClock.now
        let one = panel(1, snapshot())
        let two = panel(2, snapshot())
        var inventory = MonitorInventory([one, two])
        XCTAssertFalse(inventory.changed([one], lossGrace: 30, now: now))
        XCTAssertFalse(inventory.changed([one], lossGrace: 30, now: now.advanced(by: .seconds(7))))
        XCTAssertTrue(inventory.needsCheck)
        XCTAssertTrue(inventory.changed([one], lossGrace: 30, now: now.advanced(by: .seconds(30))))
        XCTAssertFalse(inventory.changed([two, one], lossGrace: 30, now: now.advanced(by: .seconds(31))))
        XCTAssertTrue(inventory.changed([one, two], lossGrace: 30, now: now.advanced(by: .seconds(32))))
    }

    func testDriverWinsOverScaledDesktopAndRepeatedTimingsAgree() {
        let detected = snapshot([wide, wide], fallback: true, hz: 144)
        XCTAssertEqual(detected.evidence, .driver(wide))
        XCTAssertEqual(detected.refresh, 144)
        XCTAssertNil(panel(1, detected).target)
        XCTAssertEqual(snapshot([.uhd4K], preferred: .uhd4K, framebuffer: .uhd4K).policy, .fourK)
        XCTAssertEqual(snapshot([.uhd4K], hz: 59.94).refresh, 59.94)
    }

    func testUnflagged4KFallbackDoesNotInventPanelDimensions() {
        let fallback = snapshot([], fallback: true)
        XCTAssertEqual(fallback.policy, .legacy4K)
        XCTAssertEqual(fallback.evidence, .unknown)
        XCTAssertEqual(snapshot([], preferred: .uhd4K).evidence, .edid(.uhd4K))
        XCTAssertNil(panel(1, snapshot([], preferred: .uhd4K)).target)
        XCTAssertEqual(snapshot([], framebuffer: wide, fallback: true).policy, .legacy4K)
        XCTAssertEqual(snapshot([], framebuffer: wide).evidence, .framebuffer(wide))
        XCTAssertNil(snapshot([], hz: 0).refresh)
        XCTAssertNil(snapshot([], hz: .nan).refresh)
    }

    func testConflictingMeasurementsPreserveExistingRoutes() {
        let conflict = PanelSnapshot.Evidence.conflict([wide, .uhd4K])
        for sample in [snapshot([wide, .uhd4K]), snapshot(preferred: wide),
                       snapshot([], preferred: wide, framebuffer: .uhd4K, fallback: true)] {
            XCTAssertEqual(sample.evidence, conflict)
            XCTAssertEqual(panel(1, sample).target?.panelSize, .uhd4K)
            XCTAssertTrue(PanelObservation.report([panel(1, sample)]).contains("Conflicting sizes"))
        }
        XCTAssertNil(panel(1, snapshot([wide], preferred: .uhd4K)).target)
        let portrait = PanelSize(width: 2160, height: 3840)
        XCTAssertEqual(snapshot([portrait, .uhd4K], rotation: 90).policy, .fourK)
        XCTAssertEqual(snapshot([portrait], fallback: true).policy, .macOS)
    }

    func testOwnedMirrorKeepsOriginalSnapshotAndDropsVirtualSource() throws {
        let saved = try XCTUnwrap(panel(1, snapshot(hz: 60)).target)
        let source = PanelIdentity(id: 7, selector: selector)
        let rows = PanelObservation.resolve([source, saved.identity], active: [saved], sources: [7: 1],
                                            mirror: { _ in 7 }, measure: { _, _ in
            XCTFail("Must not sample a mirrored 120 Hz source as a physical panel")
            return self.snapshot([self.wide], hz: 120)
        })
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].mirrored)
        XCTAssertEqual(rows[0].target?.snapshot, saved.snapshot)
    }

    func testExternalMirrorHidesSourceDimensionsAndRate() throws {
        let saved = try XCTUnwrap(panel(1, snapshot()).target)
        let rows = PanelObservation.resolve([saved.identity], active: [saved], sources: [7: 1],
                                            mirror: { _ in 8 }, measure: { _, mirrored in
            self.snapshot([self.wide], framebuffer: .uhd4K, fallback: true, hz: 120, mirrored: mirrored)
        })
        XCTAssertNil(rows[0].target)
        XCTAssertNotNil(PanelObservation.mirrorWarning(rows, selectors: []))
        XCTAssertNotNil(PanelObservation.mirrorWarning(rows, selectors: [selector]))
        XCTAssertNil(PanelObservation.mirrorWarning(rows, selectors: [DisplaySelector(vendorID: 1, productID: 2)]))
        XCTAssertNil(rows[0].snapshot.refresh)
        XCTAssertEqual(rows[0].snapshot.evidence, .framebuffer(.uhd4K))
        XCTAssertEqual(snapshot(mirrored: true).evidence, .unknown)
    }

    func testReenumerationRequiresFreshCompatiblePhysicalTiming() throws {
        let saved = try XCTUnwrap(panel(1, snapshot()).target)
        let next = PanelIdentity(id: 2, selector: selector)
        for rate: Double? in [nil, 0, 60, 144] {
            let rows = PanelObservation.resolve([next], active: [saved], sources: [:], mirror: { _ in nil },
                                                measure: { _, mirrored in self.snapshot(hz: rate, mirrored: mirrored) })
            let target = try XCTUnwrap(rows[0].target)
            XCTAssertEqual(target.canRebind(from: saved), rate == 60)
            XCTAssertFalse(DisplayTarget.sameConfiguration([target], [saved]))
        }
        let rotated = try XCTUnwrap(panel(2, snapshot(rotation: 90)).target)
        XCTAssertFalse(rotated.canRebind(from: saved))
        let changed = try XCTUnwrap(panel(1, snapshot(hz: 144)).target)
        XCTAssertFalse(DisplayTarget.sameConfiguration([changed], [saved]))
        XCTAssertTrue(DisplayTarget.sameConfiguration([saved], [saved]))
    }

    func testRetryAndRebindComparePhysicalTiming() throws {
        let saved = try XCTUnwrap(panel(1, snapshot()).target)
        let unknown = try XCTUnwrap(panel(1, snapshot(hz: 0)).target)
        let returned = try XCTUnwrap(panel(2, snapshot(hz: nil)).target)
        XCTAssertTrue(returned.canRebind(from: unknown))
        XCTAssertFalse(returned.canRebind(from: saved))
        XCTAssertFalse(DisplayTarget.sameConfiguration([unknown], [saved]))
        for rate in [59.94, 60, 61, 120] {
            let current = try XCTUnwrap(panel(1, snapshot(preferred: wide, hz: rate)).target)
            XCTAssertEqual(DisplayTarget.sameConfiguration([current], [saved]), rate < 61)
            XCTAssertEqual(current.canRebind(from: saved), rate < 61)
        }
        let rotated = try XCTUnwrap(panel(1, snapshot(rotation: 90)).target)
        XCTAssertFalse(DisplayTarget.sameConfiguration([rotated], [saved]))
    }

    func testConnectionCheckSeesLateTimingAndWakeButIgnoresOrder() {
        let usb = panel(1, snapshot())
        let hdmi = panel(2, snapshot([wide]))
        let initial = ConnectionReading([usb, hdmi]) { $0 == 1 }
        XCTAssertEqual(initial, ConnectionReading([hdmi, usb]) { $0 == 1 })
        XCTAssertNotEqual(initial, ConnectionReading([usb, hdmi]) { _ in true })
        XCTAssertNotEqual(initial, ConnectionReading([usb, panel(2, snapshot([]))]) { $0 == 1 })
        XCTAssertNotEqual(initial, ConnectionReading([usb]) { _ in true })
    }

    func testTrialCanRecoverRemainingScreensDuringCableSwap() throws {
        let old = try XCTUnwrap(panel(1, snapshot()).selectableTarget)
        let other = PanelObservation(identity: PanelIdentity(id: 2, selector: DisplaySelector(
            vendorID: 1, productID: 2, unit: .serial(8))), snapshot: snapshot(), mirrored: false, ambiguous: false)
        let kept = try XCTUnwrap(other.selectableTarget)
        XCTAssertEqual(PanelObservation.remaining([old, kept], among: [other])?.map(\.displayID), [2])
        XCTAssertNil(PanelObservation.remaining([old], among: [panel(3, snapshot())]))
        XCTAssertNil(PanelObservation.remaining([old], among: [panel(1, snapshot()), panel(2, snapshot())]))
        XCTAssertNil(PanelObservation.remaining([old], among: [panel(1, snapshot([wide]))]))
    }

    func testFullResolutionTrialUsesWidestNativeTimingAtTwoTimes() throws {
        let screen = try XCTUnwrap(panel(1, snapshot([PanelSize(width: 1280, height: 720), wide])).selectableTarget)
        let settings = DisplayTuning(scale: 3, refresh: 60, compositeSDR: false)
        let mode = settings.fullResolution.mode(for: screen)
        XCTAssertEqual(mode.width, 3440)
        XCTAssertEqual(mode.height, 1440)
        XCTAssertEqual(mode.pixelsWide, 6880)
        XCTAssertEqual(mode.pixelsHigh, 2880)
        XCTAssertFalse(settings.fullResolution.compositeSDR)
        XCTAssertEqual(settings.scale, 3)
    }

    func testSharedSelectorAllowsAutomaticButCannotNameOnePanel() throws {
        let ids = [1, 2].map { PanelIdentity(id: UInt32($0), selector: selector) }
        let rows = PanelObservation.resolve(ids, active: [], sources: [:], mirror: { _ in nil },
                                            measure: { _, _ in self.snapshot() })
        let manager = DisplayManager(selectors: [])
        let target = try XCTUnwrap(manager.findTargets(in: rows)?.first)
        XCTAssertEqual(target.displayID, 1)
        let twin = try XCTUnwrap(rows[1].automaticTarget)
        XCTAssertFalse(twin.canRebind(from: target))
        let active = PanelObservation.resolve(ids, active: [target], sources: [7: 1],
                                              mirror: { $0 == 1 ? 7 : nil },
                                              measure: { _, mirrored in self.snapshot(mirrored: mirrored) })
        XCTAssertEqual(active[0].automaticTarget?.identity, ids[0])
        manager.selectors = [selector]
        XCTAssertNil(manager.findTargets(in: active))
        manager.selectors = []
        manager.allDisplaysManagedByOS = true
        XCTAssertNil(manager.findTargets(in: rows))
    }

    func testLostMirrorRequiresNewMeasurementEvenWithSameDisplayID() throws {
        let old = try XCTUnwrap(panel(1, snapshot()).target)
        let rows = PanelObservation.resolve([old.identity], active: [old], sources: [7: 1],
                                            mirror: { _ in nil }, measure: { _, mirrored in
            self.snapshot(hz: 144, mirrored: mirrored)
        })
        let returned = try XCTUnwrap(rows.first?.target)
        XCTAssertEqual(returned.refreshRate, 144)
        XCTAssertFalse(returned.canRebind(from: old))
    }

    func testDuplicateSelectorsAndReusedIDsCannotInheritSnapshot() throws {
        let saved = try XCTUnwrap(panel(1, snapshot()).target)
        let duplicate = PanelIdentity(id: 2, selector: selector)
        let rows = PanelObservation.resolve([saved.identity, duplicate], active: [saved], sources: [:],
                                            mirror: { _ in nil }, measure: { _, _ in self.snapshot() })
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.ambiguous && $0.target == nil })
        let replaced = PanelIdentity(id: 1, selector: DisplaySelector(vendorID: 9, productID: 9))
        let other = PanelObservation.resolve([replaced], active: [saved], sources: [:],
                                             mirror: { _ in nil }, measure: { _, _ in self.snapshot([self.wide]) })
        XCTAssertEqual(other.first?.snapshot.evidence, .driver(wide))
        XCTAssertNil(other.first?.target)
    }

    func testReportContainsOnlyNumberedMeasurements() {
        let uuid = UUID()
        let named = PanelIdentity(id: 87654321, selector: DisplaySelector(vendorID: 9, productID: 8, unit: .uuid(uuid)))
        let raw: [String: Any] = ["NativeFormatHorizontalPixels": 3440, "NativeFormatVerticalPixels": 1440,
                                  "ProductName": "Private Office", "IODisplayLocation": "/private/unique-port"]
        let second = PanelObservation(identity: named, snapshot: snapshot([], framebuffer: PanelSize.framebuffer(raw),
                                                                         hz: 120, mirrored: true),
                                      mirrored: true, ambiguous: false)
        let report = PanelObservation.report([panel(91827364, snapshot()), second])
        XCTAssertEqual(report, """
        Display 1 · unmirrored
        Panel: 3840 × 2160 (driver native)
        Physical timing: 60.00 Hz · 0°
        4K eligible for Native or Virtual

        Display 2 · mirrored
        Panel: 3440 × 1440 (framebuffer)
        Physical timing: unknown · 0°
        Physical timing unavailable while mirrored
        """)
        for secret in [selector.description, "123456789", "87654321", uuid.uuidString, "Private Office", "/private/"] {
            XCTAssertFalse(report.localizedCaseInsensitiveContains(secret))
        }
    }

    func testEDIDRequiresValidPreferredProgressiveBaseTiming() {
        var b = [UInt8](repeating: 0, count: 128)
        b[1...6] = ArraySlice(repeating: 255, count: 6)
        b[18] = 1
        b[19] = 4
        b[54] = 0x02
        b[55] = 0x3a
        b[56] = 0x70
        b[58] = 0xd1
        b[59] = 0xa0
        b[61] = 0x50
        func data() -> Data {
            b[127] = 0 &- b.prefix(127).reduce(UInt8(0), &+)
            return Data(b)
        }
        XCTAssertEqual(PanelSize.preferredTiming(data()), wide)
        XCTAssertNil(PanelSize.preferredTiming(data().prefix(127)))
        var corrupt = data()
        corrupt[30] ^= 1
        XCTAssertNil(PanelSize.preferredTiming(corrupt))
        b[19] = 3
        XCTAssertNil(PanelSize.preferredTiming(data()))
        b[24] = 2
        XCTAssertEqual(PanelSize.preferredTiming(data()), wide)
        b[71] = 0x80
        XCTAssertNil(PanelSize.preferredTiming(data()))
        b[71] = 0
        b[54] = 0
        b[55] = 0
        XCTAssertNil(PanelSize.preferredTiming(data()))
        b[55] = 1
        b[0] = 1
        XCTAssertNil(PanelSize.preferredTiming(data()))
    }
}

extension PanelDiscoveryTests {
    func testPhysicalRatesExcludeSyntheticInterlacedAndOtherResolutions() throws {
        let size = PanelSize(width: 2560, height: 1440)
        func timing(_ hz: Int, virtual: Bool = false, interlaced: Bool = false, width: Int = 2560) -> [String: Any] {
            ["IsVirtual": virtual, "IsInterlaced": interlaced,
             "HorizontalAttributes": ["Active": width],
             "VerticalAttributes": ["Active": 1440, "PreciseSyncRate": UInt32(hz), "SyncRate": UInt32(75 << 16)]]
        }
        let record: [String: Any] = [
            "SupportsVariableRefreshRate": true, "MinimumVariableRefreshRate": UInt32(48 << 16),
            "MaximumVariableRefreshRate": UInt32(75 << 16), "ProductName": "Private monitor",
            "TimingElements": [timing(4913294), timing(3928919), timing(4913294), timing(0),
                               timing(30 << 16, interlaced: true), timing(90 << 16, virtual: true),
                               timing(120 << 16, width: 1920)]]
        let reading = PanelCapabilities.decode(record, size: size)
        XCTAssertEqual(reading.timings, [3928919.0 / 65536, 4913294.0 / 65536])
        XCTAssertEqual(reading.variableRange, PanelCapabilities.RangeHz(48, 75))
        XCTAssertNil(reading.screenRange)
        let report = DisplayAnalysis(key: "test", date: Date(timeIntervalSince1970: 10), count: 1, tested: 1,
                                     verified: [[]], beforeTrials: [reading])
        let data = try JSONEncoder().encode(report)
        XCTAssertEqual(try JSONDecoder().decode(DisplayAnalysis.self, from: data), report)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Private monitor"))
        var legacy = report
        legacy.beforeTrials = nil
        XCTAssertEqual(try JSONDecoder().decode(DisplayAnalysis.self, from: JSONEncoder().encode(legacy)), legacy)
    }

    func testRangeRequiresSupportAndSaneBounds() {
        var record: [String: Any] = ["SupportsVariableRefreshRate": false, "SupportsPQEOTF": true,
                                     "MinimumVariableRefreshRate": UInt32(40 << 16),
                                     "MaximumVariableRefreshRate": UInt32(60 << 16)]
        let lg = PanelCapabilities.decode(record, size: nil)
        XCTAssertNil(lg.variableRange)
        XCTAssertEqual(lg.pq, true)
        XCTAssertNil(lg.hdrEnabled)
        XCTAssertNil(lg.hdrSupported)
        record["SupportsVariableRefreshRate"] = true
        for bad in [0, 60, 70] {
            record["MinimumVariableRefreshRate"] = UInt32(bad << 16)
            XCTAssertNil(PanelCapabilities.decode(record, size: nil).variableRange)
        }
        XCTAssertNil(PanelCapabilities.RangeHz(0, 60))
        XCTAssertNil(PanelCapabilities.RangeHz(60, .infinity))
        XCTAssertNil(PanelCapabilities.decode(nil, size: nil).variable)
    }

    func testListedRatesAreDistinctOneToOneModes() {
        func mode(_ hz: Double, _ scale: Int = 1, width: Int = 3840) -> DesktopMode {
            DesktopMode(width: width, height: 2160, pixelsWide: width * scale, pixelsHigh: 2160 * scale, hz: hz)
        }
        let modes = [mode(75), mode(60), mode(75), mode(50, 2), mode(0), mode(.nan), mode(30, width: 1920)]
        XCTAssertEqual(PanelCapabilities.listedRates(modes, size: .uhd4K), [60, 75])
    }
}
