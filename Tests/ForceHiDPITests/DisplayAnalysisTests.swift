import AppKit
import XCTest
@testable import ForceHiDPI

final class DisplayAnalysisTests: XCTestCase {
    func testLargeSweepHasTimeForEveryPlan() {
        XCTAssertEqual(DisplayAnalysis.timeout(for: 8), .seconds(180))
        XCTAssertGreaterThan(DisplayAnalysis.timeout(for: 48), .seconds(48 * 4))
    }

    func testThreeWayChoiceExcludesSystemDisplaysFromRecommendations() {
        let screen = ManagedDisplay(selector: DisplaySelector(vendorID: 1, productID: 2, unit: .serial(3)),
            name: "Monitor", connected: true, main: true, mode: "", detail: "",
            tuning: DisplayTuning(scale: 2, refresh: 60, compositeSDR: true),
            use: true, custom: "Center", native: true)
        var group = DisplayGroup(rows: [screen], configuration: "desk")
        XCTAssertEqual(group.rows[0].preference, .native)
        let key = group.analysisKey
        group.rows[0].preference = .virtual
        XCTAssertEqual(group.selected, [screen.selector])
        XCTAssertFalse(group.rows[0].native)
        XCTAssertEqual(group.analysisKey, key)
        group.rows[0].preference = .macOS
        XCTAssertTrue(group.selected.isEmpty)
        XCTAssertTrue(group.connectedSelection.isEmpty)
        XCTAssertNotEqual(group.analysisKey, key)
        group.recommend(DisplayAnalysis(key: key, date: Date(), count: 1, tested: 2, verified: [[0]]))
        XCTAssertEqual(group.rows[0].preference, .macOS)
        group.rows[0].preference = .native
        XCTAssertTrue(group.rows[0].native)
        XCTAssertEqual(group.selected, [screen.selector])
        XCTAssertEqual(group.rows[0].custom, "Center")
    }

    func testUnplugDiscardsUnappliedEditsAndTrialKeepsOfflineSelection() {
        let old = DisplaySelector(vendorID: 1, productID: 2, unit: .serial(1))
        let hdmi = DisplaySelector(vendorID: 1, productID: 2, unit: .uuid(UUID()))
        func row(_ selector: DisplaySelector, connected: Bool, use: Bool) -> ManagedDisplay {
            ManagedDisplay(selector: selector, name: "Monitor", connected: connected, main: false,
                           mode: "", detail: "", tuning: DisplayTuning(scale: 2, refresh: 60, compositeSDR: true),
                           use: use, custom: "Saved", native: false)
        }
        var editing = DisplayGroup(rows: [row(old, connected: true, use: true)], configuration: "usb")
        editing.rows[0].preference = .macOS
        editing.rows[0].custom = "Unsaved"
        var changed = DisplayGroup(rows: [row(old, connected: false, use: true)], configuration: "hdmi")
        changed.preserveEdits(from: editing)
        changed.rows[0].preference = .native
        XCTAssertFalse(changed.hasConnectedDisplays)
        XCTAssertEqual(changed.rows[0].preference, .virtual)
        XCTAssertEqual(changed.rows[0].custom, "Saved")
        XCTAssertFalse(changed.includeForTrial(old))
        changed.rows.append(row(hdmi, connected: true, use: false))
        XCTAssertTrue(changed.hasConnectedDisplays)
        XCTAssertTrue(changed.includeForTrial(hdmi))
        XCTAssertEqual(changed.selected, [old, hdmi])
        XCTAssertEqual(changed.connectedSelection.map(\.selector), [hdmi])
    }

    @MainActor func testOfflineControlsStayDisabledThroughRefreshAndAnalysis() async {
        _ = NSApplication.shared
        func group(_ connected: Bool) -> DisplayGroup {
            let row = ManagedDisplay(selector: DisplaySelector(vendorID: 1, productID: 2, unit: .serial(1)),
                name: "Office", connected: connected, main: false, mode: connected ? "Direct" : "Offline",
                detail: "", tuning: DisplayTuning(scale: 2, refresh: 60, compositeSDR: true),
                use: true, custom: "Right", native: true)
            return DisplayGroup(rows: [row], configuration: "test", monitorChanged: true)
        }
        let controller = ManageDisplaysWindow(group: group(true))
        func check(_ enabled: Bool) {
            func descend(_ parent: NSView) -> [NSView] {
                [parent] + parent.subviews.flatMap { descend($0) }
            }
            let views = descend(controller.window!.contentView!)
            XCTAssertEqual(views.compactMap { $0 as? NSSegmentedControl }.first?.isEnabled, enabled)
            XCTAssertEqual(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Right" }?.isEnabled, enabled)
            XCTAssertEqual(views.compactMap { $0 as? NSButton }.first { $0.title == "Apply" }?.isEnabled, enabled)
            XCTAssertFalse(controller.window!.isVisible)
        }
        check(true)
        controller.refresh(group(false))
        check(false)
        controller.progress("Testing")
        controller.finished("Done", group: group(false))
        check(false)
        controller.refresh(group(true))
        check(true)
    }

    func testPlansIncludeEverySubsetForTypicalGroups() {
        for count in 0...5 {
            let eligible = (0..<count).map { $0 * 2 }
            let plans = DisplayAnalysis.plans(eligible: eligible)
            XCTAssertEqual(plans.count, 1 << count)
            XCTAssertEqual(Set(plans).count, plans.count)
            XCTAssertEqual(plans.first, eligible)
            XCTAssertTrue(plans.allSatisfy { Set($0).isSubset(of: eligible) })
        }
        let large = DisplayAnalysis.plans(eligible: Array(0..<9))
        XCTAssertEqual(large.count, 48)
        XCTAssertEqual(large.first?.count, 9)
    }

    func testRankActualLayoutsByCountThenMain() {
        XCTAssertEqual(DisplayAnalysis.ranked([[1,0], [0,1], [], [2], [2,1]], main: 2),
                       [[1,2], [0,1], [2], []])
        XCTAssertTrue(DisplayAnalysis.ranked([], main: nil).isEmpty)
    }

    func testPreviewPreservesNamesAndOfflinePreferences() {
        var rows = [ManagedDisplay]()
        for i in 0..<4 {
            rows.append(ManagedDisplay(selector: DisplaySelector(vendorID: 1, productID: 2, unit: .serial(UInt32(i+1))),
                name: "Monitor", connected: i != 2, main: i == 0, mode: "", detail: "",
                tuning: DisplayTuning(scale: 2, refresh: 60, compositeSDR: true),
                use: i != 1, custom: "Desk", native: true))
        }
        var group = DisplayGroup(rows: rows, configuration: "A")
        let report = DisplayAnalysis(key: group.analysisKey, date: Date(), count: 2, tested: 4, verified: [[1], []])
        group.rows[0].custom = "Center"
        group.recommend(report)
        XCTAssertEqual(group.rows.map(\.native), [false, true, true, true])
        XCTAssertEqual(group.rows[0].custom, "Center")
        group.recommend(report, index: 1)
        XCTAssertFalse(group.rows[3].native)
        group.rows[1].use = true
        XCTAssertNotEqual(group.analysisKey, report.key)
        group.recommend(report)
        XCTAssertFalse(group.rows[3].native)
    }

    @MainActor func testSweepRecordsReadbackAndRestoresFailures() async throws {
        var restores = 0
        let found = try await AnalysisSession.sweep([[0,1], [0], []], cancelled: { false },
            expired: { false }, unchanged: { true }, progress: { _,_ in },
            probe: { $0.count == 2 ? [1] : nil }, restore: { restores += 1 })
        XCTAssertEqual(restores, 3)
        XCTAssertEqual(found, [[1]])
    }

    @MainActor func testStopAndLayoutChangesBlockNextTrial() async {
        for cancel in [true, false] {
            var started = 0
            var restores = 0
            do {
                _ = try await AnalysisSession.sweep([[0], []], cancelled: { cancel && started > 0 },
                    expired: { false }, unchanged: { cancel || restores == 0 }, progress: { _,_ in },
                    probe: { started += 1; return $0 }, restore: { restores += 1 })
                XCTFail("Unexpected completion")
            } catch AnalysisSession.Failure.cancelled { XCTAssertTrue(cancel) }
              catch AnalysisSession.Failure.changed { XCTAssertFalse(cancel) }
              catch { XCTFail("Unexpected error") }
            XCTAssertEqual(started, 1)
            XCTAssertEqual(restores, 1)
        }
    }
}
