import AppKit
import XCTest
@testable import ForceHiDPI

final class DisplayAnalysisTests: XCTestCase {
    @MainActor
    func testFallbackShowsBothRoutesWithoutChangingThePreference() throws {
        let control = DisplayPreferenceControl(.native, title: "Display", fallback: true)
        let buttons = control.arrangedSubviews.compactMap { $0 as? NSButton }
        let native = try XCTUnwrap(buttons.first { $0.tag == DisplayPreference.native.rawValue })
        let virtual = try XCTUnwrap(buttons.first { $0.tag == DisplayPreference.virtual.rawValue })
        let segments = try XCTUnwrap(control.arrangedSubviews.first { $0 is NSSegmentedControl } as? NSSegmentedControl)
        XCTAssertEqual(control.choice, .native)
        XCTAssertTrue(segments.isHidden)
        XCTAssertEqual(native.bezelColor, NSColor.systemOrange)
        XCTAssertEqual(virtual.bezelColor, NSColor.systemBlue)
        XCTAssertNotNil(native.image)
        XCTAssertNotNil(virtual.image)

        virtual.performClick(nil)
        XCTAssertEqual(control.choice, .virtual)
        XCTAssertFalse(segments.isHidden)
        XCTAssertTrue(native.isHidden)
        segments.selectedSegment = DisplayPreference.native.rawValue
        segments.sendAction(segments.action, to: segments.target)
        XCTAssertEqual(control.choice, .native)
        XCTAssertFalse(virtual.isHidden)
        XCTAssertTrue(segments.isHidden)
    }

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

    @MainActor func testManagerFloatsOnTheActiveSpaceBeforeFirstPresentation() throws {
        _ = NSApplication.shared
        let controller = ManageDisplaysWindow(group: DisplayGroup(rows: [], configuration: "test"))
        let window = try XCTUnwrap(controller.window)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.level, .floating)
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @MainActor func testAnalysisListsConnectedLGAboveSavedUltraFine() throws {
        _ = NSApplication.shared
        func panel(_ product: UInt32, _ name: String, connected: Bool) -> ManagedDisplay {
            ManagedDisplay(selector: DisplaySelector(vendorID: 0x1e6d, productID: product, unit: .serial(1)),
                           name: name, connected: connected, main: false, mode: connected ? "Virtual" : "Offline",
                           detail: "", tuning: DisplayTuning(scale: 2, refresh: 60, compositeSDR: true),
                           use: true, custom: "", native: false)
        }
        let group = DisplayGroup(rows: [panel(0x5cbd, "LG UltraFine", connected: false),
                                        panel(0x7824, "LG HDR 4K", connected: true)], configuration: "test")
        let controller = ManageDisplaysWindow(group: group)
        controller.progress("Testing")
        controller.finished("Done", group: group)
        func findGrid(_ view: NSView) -> NSGridView? {
            if let grid = view as? NSGridView { return grid }
            return view.subviews.compactMap(findGrid).first
        }
        let grid = try XCTUnwrap(findGrid(controller.window!.contentView!))
        func field(_ column: Int, _ row: Int) -> NSTextField? {
            grid.cell(atColumnIndex: column, rowIndex: row).contentView as? NSTextField
        }
        XCTAssertEqual(field(2, 1)?.stringValue, "Virtual")
        XCTAssertEqual(field(1, 1)?.isEnabled, true)
        XCTAssertEqual(field(2, 2)?.stringValue, "Saved · Offline")
        XCTAssertEqual(field(1, 2)?.isEnabled, false)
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

    func testNativeFindingsUseAllVerifiedLayoutsAndRespectEligibility() {
        func findings(_ layouts: [[Int]], eligible: [Int] = [0, 1]) -> [String] {
            let report = DisplayAnalysis(key: "desk", date: Date(), count: 2,
                                         tested: DisplayAnalysis.plans(eligible: eligible).count, verified: layouts)
            return report.nativeFindings(names: ["LG", "Lenovo"], eligible: eligible)
        }
        XCTAssertEqual(findings([[]]), ["Native unavailable in tested layouts — LG, Lenovo"])
        XCTAssertEqual(findings([[0], []]), ["Native unavailable in tested layouts — Lenovo"])
        XCTAssertEqual(findings([[0], [1]]), ["Native only in separate layouts — LG, Lenovo"])
        XCTAssertEqual(findings([[0]], eligible: [0]), ["Native not tested (requires 2× at 60 Hz) — Lenovo"])
        XCTAssertTrue(findings([[0, 1], [1]]).isEmpty)
        XCTAssertTrue(findings([]).isEmpty)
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

extension DisplayAnalysisTests {
    @MainActor func testMatchDisplaySeparatesReportsAndPreservesDetailedRows() throws {
        _ = NSApplication.shared
        func makeGroup(match: Bool) -> DisplayGroup {
            var tuning = DisplayTuning(scale: 2, refresh: 60, compositeSDR: false)
            tuning.matchDisplay = match
            let row = ManagedDisplay(selector: DisplaySelector(vendorID: 1, productID: 2, unit: .serial(7)),
                                     name: "Panel", connected: true, main: true, mode: "Virtual",
                                     detail: "Original physical reading", tuning: tuning,
                                     use: true, custom: "", native: false)
            return DisplayGroup(rows: [row], configuration: "test")
        }
        let group = makeGroup(match: true)
        XCTAssertNotEqual(group.analysisKey, makeGroup(match: false).analysisKey)
        let controller = ManageDisplaysWindow(group: group)
        let content = try XCTUnwrap(controller.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let toggle = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "Show details" })
        toggle.performClick(nil)
        controller.refresh(group)
        XCTAssertTrue(descendants(content).compactMap { $0 as? NSTextField }.contains { $0.stringValue == group.rows[0].detail })
        XCTAssertFalse(controller.window!.isVisible)
    }
}

final class RunningCopyTests: XCTestCase {
    func testLaunchLocationAndFeedAreIndependent() {
        func label(_ folder: String, _ feed: String? = nil) -> String {
            RunningCopy.label(bundle: URL(fileURLWithPath: folder + "/ForceHiDPI-Multi.app"), feed: feed)
        }
        let live = "https://apps.amar.com/forcehidpi-multi/releases/appcast.xml"
        let dev = "https://apps.hq.amar.com/forcehidpi-multi/releases/appcast.xml"
        XCTAssertEqual(label("/project/Development/Alpha"), "Alpha")
        XCTAssertEqual(label("/project/Development/Alpha", live), "Alpha · Live feed")
        XCTAssertEqual(label("/project/Development/UpdaterQA", dev), "Updater QA · Dev feed")
        XCTAssertEqual(label("/project/Development/UpdaterQA", live), "Updater QA · Live feed")
        XCTAssertEqual(label("/Applications", live), "Installed · Live feed")
        XCTAssertEqual(label("/Applications"), "Installed")
        XCTAssertEqual(label("/project/Development"), "Development")
        XCTAssertEqual(label("/Downloads/Alpha", "https://example.org/appcast.xml"), "Local copy · Custom feed")
        XCTAssertEqual(RunningCopy.label(bundle: URL(fileURLWithPath: "/usr/local/bin"), feed: nil), "Standalone")
    }
}

extension DisplayAnalysisTests {
    func testRefreshRestoresBothCoordinatesOnlyForAnIsolatedRateChange() {
        func layout(_ origin: CGPoint, hz: Double, uuid: String = "source", backing: Int = 5120,
                    mirror: CGDirectDisplayID = 7) -> AnalysisBaseline {
            let mode = DesktopMode(width: 2560, height: 1440, pixelsWide: backing, pixelsHigh: 2880, hz: hz)
            let frame = CGRect(origin: origin, size: mode.size)
            let main = DesktopMode(width: 3840, height: 2160, pixelsWide: 7680, pixelsHigh: 4320, hz: 60)
            return AnalysisBaseline(screens: [
                1: .init(uuid: "main", mode: main, bounds: CGRect(origin: .zero, size: main.size),
                         active: true, main: true, mirror: 0),
                2: .init(uuid: "panel", mode: mode, bounds: frame, active: false, main: false, mirror: mirror),
                7: .init(uuid: uuid, mode: mode, bounds: frame, active: true, main: false, mirror: 0)
            ])
        }
        let left = CGPoint(x: -2560, y: 323)
        let right = CGPoint(x: 3840, y: 0)
        let previous = layout(left, hz: 75)
        let moved = layout(right, hz: 60)
        XCTAssertEqual(moved.originBeforeRefresh(of: 7, target: 2, previous: previous), left)
        XCTAssertEqual(previous.originBeforeRefresh(of: 7, target: 2, previous: moved), right)
        for changed in [layout(right, hz: 75), layout(right, hz: 60, uuid: "new"),
                        layout(right, hz: 60, backing: 2560), layout(right, hz: 60, mirror: 0)] {
            XCTAssertNil(changed.originBeforeRefresh(of: 7, target: 2, previous: previous))
        }
    }
}
